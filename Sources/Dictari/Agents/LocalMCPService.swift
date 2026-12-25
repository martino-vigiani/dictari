import CryptoKit
import Foundation
import os

/// File-backed MCP tool service. It reads immutable snapshots and writes only approval-pending
/// proposal files, so it cannot race the app's in-memory stores into destructive mutations.
///
/// Every answer is one compact JSON text block. Fields without a value are left out and lists are
/// paged, because whatever is returned is paid for in the agent's context and leaves the Mac.
final class LocalMCPService: @unchecked Sendable {
    static let protocolVersion = "2025-11-25"
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let maximumLimit = 100
    static let maximumTextCharacters = 20_000
    /// `search_transcripts` with full text: one page never exceeds this, and one long dictation is
    /// cut so that it cannot use up the page alone.
    static let maximumPageCharacters = 40_000
    static let maximumEntryCharacters = 8_000
    static let maximumMediaHits = 5
    static let maximumProposalBytes = 64 * 1024
    /// How far back `find_misheard_words` looks. The sound comparison grows with the text.
    static let mishearingHistoryLimit = 2_000
    static let scopes = ["history", "statistics", "media", "vocabulary", "proposals"]

    private let root: URL
    private let fixedTimeZone: TimeZone?
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private let grantedScopes = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)

    /// `timeZone` is only for tests: normally each call follows the Mac's current time zone.
    init(root: URL, timeZone: TimeZone? = nil) {
        self.root = root
        fixedTimeZone = timeZone
        encoder.outputFormatting = [.sortedKeys]
    }

    /// The switches as the running app has them. settings.json alone would keep a switched-off
    /// scope open when saving is paused or fails. nil (tests) means the file decides.
    func setGrantedScopes(_ scopes: Set<String>?) {
        grantedScopes.withLock { $0 = scopes }
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = fixedTimeZone ?? .current
        return calendar
    }

    // MARK: - JSON-RPC

    func handle(_ data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return encode(errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
        }
        guard let message = object as? [String: Any] else {
            return encode(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request"))
        }
        let requestID = message["id"] ?? NSNull()
        // The ID is sent back, and "-1e999" parses as an infinite number: writing that raises an
        // Objective-C exception, which ends the app.
        guard JSONSerialization.isValidJSONObject([requestID]) else {
            return encode(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request"))
        }
        guard message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            return encode(errorResponse(id: requestID, code: -32600, message: "Invalid Request"))
        }
        if message["id"] == nil { return nil }
        switch method {
        case "initialize":
            let parameters = message["params"] as? [String: Any]
            let requested = parameters?["protocolVersion"] as? String
            let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.protocolVersion
            return encode(successResponse(id: requestID, result: [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "dictari", "title": "Dictari", "version": Self.version],
                "instructions": MCPToolCatalog.instructions,
            ]))
        case "ping":
            return encode(successResponse(id: requestID, result: [:]))
        case "tools/list":
            return encode(successResponse(id: requestID, result: ["tools": MCPToolCatalog.tools.map(\.definition)]))
        case "tools/call":
            guard let parameters = message["params"] as? [String: Any],
                  let name = parameters["name"] as? String,
                  let arguments = parameters["arguments"] is NSNull? ? [:] : parameters["arguments"] as? [String: Any]
            else {
                return encode(errorResponse(id: requestID, code: -32602, message: "Invalid params"))
            }
            guard let tool = MCPToolCatalog.tool(named: name) else {
                return encode(errorResponse(id: requestID, code: -32602, message: "Unknown tool: \(name)"))
            }
            do {
                let payload = try call(tool, arguments: MCPArguments(arguments, allowed: tool.arguments, calendar: calendar))
                return encode(successResponse(id: requestID, result: toolResult(payload)))
            } catch {
                // File-system errors carry paths and system wording an agent cannot act on.
                let message = (error as? MCPServiceError)?.errorDescription
                    ?? "Dictari could not read its data. Ask the user to open Dictari and try again."
                return encode(successResponse(id: requestID, result: toolResult(["error": message], isError: true)))
            }
        default:
            return encode(errorResponse(id: requestID, code: -32601, message: "Method not found"))
        }
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private func call(_ tool: MCPToolCatalog.Tool, arguments: MCPArguments) throws -> [String: Any] {
        switch tool.name {
        case "get_capabilities": capabilities()
        case "search_transcripts": try searchTranscripts(arguments)
        case "get_transcript": try getTranscript(arguments)
        case "get_statistics": try getStatistics(arguments)
        case "list_media": try listMedia(arguments)
        case "get_media_transcript": try getMediaTranscript(arguments)
        case "find_misheard_words": try findMisheardWords(arguments)
        case "list_vocabulary": try listVocabulary(arguments)
        case "propose_vocabulary_change": try proposeVocabularyChange(arguments)
        case "list_proposals": try listProposals(arguments)
        default: throw MCPServiceError.invalid("Unknown tool: \(tool.name)")
        }
    }

    // MARK: - Permissions

    /// What the switches grant, by scope. Anything missing or unreadable means no.
    private func granted() -> Set<String> {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("settings.json")),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let stored = Self.scopes(enabled: value["mcpEnabled"] as? Bool, history: value["mcpHistoryAccess"] as? Bool,
                                 statistics: value["mcpStatisticsAccess"] as? Bool, media: value["mcpMediaAccess"] as? Bool,
                                 vocabulary: value["mcpVocabularyAccess"] as? Bool, proposals: value["mcpAllowProposals"] as? Bool)
        guard let live = grantedScopes.withLock({ $0 }) else { return stored }
        return stored.intersection(live)
    }

    static func scopes(for settings: SettingsData) -> Set<String> {
        scopes(enabled: settings.mcpEnabled, history: settings.mcpHistoryAccess, statistics: settings.mcpStatisticsAccess,
               media: settings.mcpMediaAccess, vocabulary: settings.mcpVocabularyAccess, proposals: settings.mcpAllowProposals)
    }

    private static func scopes(enabled: Bool?, history: Bool?, statistics: Bool?, media: Bool?,
                               vocabulary: Bool?, proposals: Bool?) -> Set<String> {
        guard enabled == true else { return [] }
        let switches = zip(scopes, [history, statistics, media, vocabulary, proposals])
        return Set(switches.filter { $0.1 == true }.map(\.0))
    }

    private static let switchNames = [
        "history": "Dictation history", "statistics": "Statistics", "media": "Files & meetings",
        "vocabulary": "Vocabulary", "proposals": "Vocabulary proposals",
    ]

    private func require(_ scope: String) throws {
        guard granted().contains(scope) else {
            throw MCPServiceError.permission(
                "Dictari access to \(scope) is disabled. Ask the user to turn on \u{201C}\(Self.switchNames[scope] ?? scope)\u{201D} in Dictari > Settings > AI Agents."
            )
        }
    }

    private func capabilities() -> [String: Any] {
        let granted = granted()
        return [
            "server_version": Self.version,
            "transport": "local-http",
            "endpoint": LocalMCPServer.endpoint.absoluteString,
            "enabled": !granted.isEmpty,
            "scopes": Dictionary(uniqueKeysWithValues: Self.scopes.map { ($0, granted.contains($0)) }),
            "privacy": "Loopback-only server. Returned content becomes visible to the connected AI provider.",
            "limits": ["max_page_size": Self.maximumLimit, "max_text_chars": Self.maximumTextCharacters],
        ]
    }

    // MARK: - Dictations

    private func history(scope: String) throws -> [HistoryEntry] {
        try require(scope)
        let url = root.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try decoder.decode([HistoryEntry].self, from: boundedData(at: url, maximumBytes: 64 * 1024 * 1024))
    }

    private struct HistoryFilter {
        var words: [String] = []
        var app: String?
        var language: String?
        var status = "all"
        var since: Date?
        var before: Date?

        func matches(_ entry: HistoryEntry) -> Bool {
            if let since, entry.date < since { return false }
            if let before, entry.date >= before { return false }
            if status == "success", entry.isFailure { return false }
            if status == "failure", !entry.isFailure { return false }
            // "it" also finds an entry stored as "it-IT".
            if let language, entry.language?.lowercased().split(separator: "-").first.map(String.init) != language { return false }
            if let app, ![entry.appName, entry.appBundleID].contains(where: { $0?.folded.contains(app) == true }) { return false }
            return words.isEmpty || entry.displayText.containsAll(words)
                || (entry.correctedText != nil && entry.text.containsAll(words))
        }
    }

    private func filteredHistory(_ arguments: MCPArguments, scope: String, words: [String] = [],
                                 status: String) throws -> (entries: [HistoryEntry], since: Date?, before: Date?) {
        let (since, before) = try arguments.interval()
        let filter = HistoryFilter(words: words, app: try arguments.text("app")?.folded, language: try arguments.language(),
                                   status: status, since: since, before: before)
        let entries = try history(scope: scope).filter(filter.matches).sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.id.uuidString > rhs.id.uuidString : lhs.date > rhs.date
        }
        return (entries, since, before)
    }

    private func searchTranscripts(_ arguments: MCPArguments) throws -> [String: Any] {
        let words = Self.searchWords(try arguments.text("query"))
        let full = try arguments.choice("text", of: ["snippet", "full"], default: "snippet") == "full"
        let status = try arguments.choice("status", of: ["success", "failure", "all"], default: "success")
        let limit = try arguments.integer("limit", default: 20, in: 1...Self.maximumLimit)
        let snippetCharacters = try arguments.integer("snippet_chars", default: 180, in: 0...500)
        var fields = Set(["date", "app", "language", "word_count", full ? "text" : "snippet"])
        if status != "success" { fields.insert("status") }
        if let requested = try arguments.texts("fields", maximumCount: 20), !requested.isEmpty {
            let unknown = requested.filter { !MCPToolCatalog.historyFields.contains($0) }
            guard unknown.isEmpty else {
                throw MCPServiceError.invalid("fields can contain: \(MCPToolCatalog.historyFields.joined(separator: ", ")).")
            }
            fields = Set(requested)
            if full { fields.insert("text") }
        }
        let boundary = try arguments.cursor().map(Self.decodeCursor)
        let matching = try filteredHistory(arguments, scope: "history", words: words, status: status).entries
        let remaining = boundary.map { edge in
            matching.filter { $0.date < edge.date || ($0.date == edge.date && $0.id.uuidString < edge.id) }
        } ?? matching

        var items: [[String: Any]] = []
        var used = 0
        for entry in remaining.prefix(limit) {
            var item = describe(entry, fields: fields)
            if full {
                let chunk = characterSlice(entry.displayText, offset: 0, limit: Self.maximumEntryCharacters)
                // As with the excerpt: a hit whose text does not have the words looks like an error.
                let original = entry.displayText.containsAll(words) ? nil
                    : characterSlice(entry.text, offset: 0, limit: Self.maximumEntryCharacters)
                let size = chunk.count + (original?.count ?? 0)
                guard items.isEmpty || used + size <= Self.maximumPageCharacters else { break }
                used += size
                item["text"] = chunk.text
                item["original"] = original?.text
                if chunk.hasMore || original?.hasMore == true { item["truncated"] = true }
            } else if fields.contains("snippet") {
                // Agents read what the user reads: the History correction when there is one.
                // When only the original matches, show that, or the hit would look like an error.
                let shown = entry.displayText.containsAll(words) ? entry.displayText : entry.text
                item["snippet"] = snippet(of: shown, around: words, characters: snippetCharacters)
            }
            items.append(item)
        }
        var result: [String: Any] = ["items": items, "total": matching.count]
        if items.count < remaining.count, !items.isEmpty {
            result["next_cursor"] = Self.encodeCursor(remaining[items.count - 1])
        }
        return result
    }

    private func getTranscript(_ arguments: MCPArguments) throws -> [String: Any] {
        let identifier = try arguments.requiredIdentifier("id")
        guard let entry = try history(scope: "history").first(where: { $0.id == identifier }) else {
            throw MCPServiceError.notFound("Transcript not found. It may have been deleted; search again.")
        }
        var result = describe(entry, fields: Set(MCPToolCatalog.historyFields))
        try page(entry.displayText, arguments: arguments, defaultLimit: 4_000, into: &result)
        if entry.displayText != entry.text {
            let original = characterSlice(entry.text, offset: 0, limit: Self.maximumEntryCharacters)
            result["original"] = original.text
            if original.hasMore { result["original_truncated"] = true }
        }
        if entry.uncertainSpans != nil {
            var seen = Set<String>()
            result["uncertain_words"] = UncertainSpanRendering.ranges(in: entry.text, spans: entry.uncertainSpans)
                .map { String(entry.text[$0]) }.filter { seen.insert($0.folded).inserted }
        }
        return result
    }

    private func getStatistics(_ arguments: MCPArguments) throws -> [String: Any] {
        let topCount = try arguments.integer("top_n", default: 5, in: 1...20)
        let days = try arguments.integer("days", default: 30, in: 1...366)
        let (entries, since, before) = try filteredHistory(arguments, scope: "statistics", status: "all")
        let successful = entries.filter { !$0.isFailure }
        let calendar = calendar
        var appWords: [String: Int] = [:]
        var languageWords: [String: Int] = [:]
        var dailyWords: [Date: Int] = [:]
        for entry in successful {
            appWords[entry.appName ?? "Unknown", default: 0] += entry.wordCount
            languageWords[entry.language ?? "unknown", default: 0] += entry.wordCount
            dailyWords[calendar.startOfDay(for: entry.date), default: 0] += entry.wordCount
        }
        let latency = successful.map(\.latencyMs)
        var range: [String: Any] = [:]
        if let start = since ?? entries.last?.date { range["since"] = isoString(start) }
        // The last moment included, as in the argument, not the first one after it.
        if let end = before?.addingTimeInterval(-0.001) ?? entries.first?.date { range["until"] = isoString(end) }
        var result: [String: Any] = [
            "sessions": entries.count,
            "successful_sessions": successful.count,
            "failed_sessions": entries.count - successful.count,
            "words": successful.reduce(0) { $0 + $1.wordCount },
            "speech_seconds": Int(successful.reduce(0) { $0 + $1.durationSeconds }.rounded()),
            "top_apps": ranked(appWords, limit: topCount),
            "languages": ranked(languageWords, limit: topCount),
            "daily_words": dailyWords.sorted { $0.key > $1.key }.prefix(days).map { day, words -> [Any] in
                let parts = calendar.dateComponents([.year, .month, .day], from: day)
                return [String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0), words]
            },
            "time_zone": calendar.timeZone.identifier,
            "range": range,
        ]
        if !latency.isEmpty {
            result["average_latency_ms"] = Int((Double(latency.reduce(0, +)) / Double(latency.count)).rounded())
        }
        return result
    }

    private func describe(_ entry: HistoryEntry, fields: Set<String>) -> [String: Any] {
        var available: [String: Any] = [
            "date": isoString(entry.date),
            "duration_seconds": (entry.durationSeconds * 10).rounded() / 10,
            "word_count": entry.wordCount,
            "latency_ms": entry.latencyMs,
            "status": entry.isFailure ? "failure" : "success",
        ]
        available["app"] = entry.appName
        available["bundle_id"] = entry.appBundleID
        available["language"] = entry.language
        available["tag"] = entry.tag
        var result = available.filter { fields.contains($0.key) }
        result["id"] = entry.id.uuidString
        return result
    }

    // MARK: - Meetings and files

    private func mediaDocument(_ identifier: UUID) -> MediaDocument? {
        let url = root.appendingPathComponent("Transcripts", isDirectory: true)
            .appendingPathComponent(identifier.uuidString, isDirectory: true).appendingPathComponent("document.json")
        guard let data = try? boundedData(at: url, maximumBytes: 16 * 1024 * 1024),
              let document = try? decoder.decode(MediaDocument.self, from: data),
              document.id == identifier else { return nil }
        return document
    }

    private func mediaDocuments() throws -> [MediaDocument] {
        let directory = root.appendingPathComponent("Transcripts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .compactMap { UUID(uuidString: $0.lastPathComponent).flatMap(mediaDocument) }
            .sorted { $0.created == $1.created ? $0.id.uuidString > $1.id.uuidString : $0.created > $1.created }
    }

    private func listMedia(_ arguments: MCPArguments) throws -> [String: Any] {
        try require("media")
        let words = Self.searchWords(try arguments.text("query"))
        let found = try mediaDocuments().compactMap { document -> (document: MediaDocument, hits: [MediaSegment])? in
            guard !words.isEmpty else { return (document, []) }
            let hits = Self.hits(in: document, words: words)
            return hits.isEmpty && !document.title.containsAll(words) ? nil : (document, hits)
        }
        return try listPage(found, id: \.document.id, arguments: arguments, defaultLimit: 20) { document, hits in
            var item: [String: Any] = [
                "id": document.id.uuidString,
                "title": document.title,
                "created": isoString(document.created),
                "language": document.language,
                "status": document.status,
                "duration": Self.position(document.segments.map { $0.start + $0.duration }.max() ?? 0),
                "has_transcript": document.hasTranscript,
            ]
            if !hits.isEmpty {
                item["hit_count"] = hits.count
                item["hits"] = hits.prefix(Self.maximumMediaHits).map { segment in
                    ["at": Self.position(segment.start), "speaker": segment.speakerLabel,
                     "text": snippet(of: segment.text ?? "", around: words, characters: 200)]
                }
            }
            return item
        }
    }

    /// Longest silence between two blocks that still count as one stretch of talk.
    private static let maximumHitGap = 20.0

    /// Blocks where every word is said, alone or together with a following one: recordings are cut
    /// into short chunks, so a phrase often straddles two. In a meeting recorded with the
    /// microphone the rest of the phrase is in the next block of the same source, while the next
    /// one in time is what the other side said.
    static func hits(in document: MediaDocument, words: [String]) -> [MediaSegment] {
        let spoken = document.segments.filter { !($0.text ?? "").isEmpty }.sorted { $0.start < $1.start }
        let texts = spoken.map { ($0.text ?? "").folded }
        func all(_ text: String) -> Bool { words.allSatisfy(text.contains) }
        return spoken.indices.filter { index in
            if all(texts[index]) { return true }
            let end = spoken[index].start + spoken[index].duration + maximumHitGap
            let following = spoken.indices.dropFirst(index + 1).prefix { spoken[$0].start <= end }
            return [following.first, following.first { spoken[$0].source == spoken[index].source }].contains { next in
                guard let next, !all(texts[next]) else { return false }
                return all(texts[index] + " " + texts[next])
            }
        }.map { spoken[$0] }
    }

    private func getMediaTranscript(_ arguments: MCPArguments) throws -> [String: Any] {
        try require("media")
        let identifier = try arguments.requiredIdentifier("id")
        let from = try arguments.offset("from"), to = try arguments.offset("to")
        if let from, let to, from >= to { throw MCPServiceError.invalid("from must be earlier than to.") }
        guard var document = mediaDocument(identifier) else {
            throw MCPServiceError.notFound("Media transcript not found. Get the ID from list_media.")
        }
        document.segments = document.segments.filter { segment in
            segment.start + segment.duration > (from ?? -1) && segment.start < (to ?? .infinity)
        }
        var result: [String: Any] = [
            "id": document.id.uuidString,
            "title": document.title,
            "created": isoString(document.created),
            "language": document.language,
            "status": document.status,
        ]
        try page(document.transcript, arguments: arguments, defaultLimit: 6_000, into: &result)
        return result
    }

    private static func position(_ seconds: Double) -> String {
        let seconds = Int(max(0, seconds.isFinite ? seconds : 0))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    // MARK: - Vocabulary

    private func vocabulary() throws -> [VocabularyTerm] {
        try require("vocabulary")
        let url = root.appendingPathComponent("vocabulary.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try decoder.decode([VocabularyTerm].self, from: boundedData(at: url, maximumBytes: 16 * 1024 * 1024))
    }

    private func listVocabulary(_ arguments: MCPArguments) throws -> [String: Any] {
        let query = try arguments.text("query")?.folded
        let terms = try vocabulary().filter { term in
            guard let query else { return true }
            return ([term.text] + term.alternatives).contains { $0.folded.contains(query) }
        }
        return try listPage(terms, id: \.id, arguments: arguments, defaultLimit: 50) { term in
            var item: [String: Any] = ["id": term.id.uuidString, "text": term.text, "alternatives": term.alternatives]
            if !term.enabled { item["enabled"] = false }
            if !term.dismissed.isEmpty { item["dismissed"] = term.dismissed }
            return item
        }
    }

    private func findMisheardWords(_ arguments: MCPArguments) throws -> [String: Any] {
        let word = try arguments.text("word", maximum: 80)
        if let word, word.filter(\.isLetter).count < 4 {
            throw MCPServiceError.invalid("word must have at least 4 letters: shorter ones sound like too many ordinary words.")
        }
        let minimum = try arguments.integer("min_count", default: 2, in: 1...50)
        let limit = try arguments.integer("limit", default: 25, in: 1...50)
        let terms = try vocabulary()
        let entries = try filteredHistory(arguments, scope: "history", status: "success").entries
            .filter { !$0.text.isEmpty }.prefix(Self.mishearingHistoryLimit)
        let report = MishearingReport.make(entries: Array(entries), terms: terms, word: word, minimumCount: minimum, limit: limit)
        // Seconds have passed: a switch turned off meanwhile still counts.
        try require("vocabulary")
        try require("history")
        return [
            "items": report.items.map { item in
                var row: [String: Any] = ["heard": item.heard, "evidence": item.evidence.rawValue, "count": item.count]
                row["probably"] = item.probably
                if item.uncertain > 0 { row["uncertain"] = item.uncertain }
                row["examples"] = item.examples.map { ["id": $0.id.uuidString, "text": $0.text] }
                return row
            },
            "total": report.total,
            "dictations_scanned": entries.count,
            "with_confidence_data": report.scored,
        ]
    }

    // MARK: - Proposals

    private var proposalFolder: URL { root.appendingPathComponent("Agent Proposals", isDirectory: true) }

    private func storedProposals() throws -> [AgentVocabularyProposal] {
        guard FileManager.default.fileExists(atPath: proposalFolder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: proposalFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(AgentVocabularyProposal.self, from: boundedData(at: $0, maximumBytes: Self.maximumProposalBytes)) }
            // An agent proposes several in the same second; the order must not change between pages.
            .sorted { ($0.created, $0.id.uuidString) > ($1.created, $1.id.uuidString) }
    }

    private func proposeVocabularyChange(_ arguments: MCPArguments) throws -> [String: Any] {
        try require("proposals")
        guard let action = try arguments.text("action"), ["add", "update", "delete"].contains(action) else {
            throw MCPServiceError.invalid("action must be add, update, or delete.")
        }
        guard let word = try arguments.text("word", maximum: 200) else { throw MCPServiceError.invalid("word is required.") }
        guard let reason = try arguments.text("reason") else {
            throw MCPServiceError.invalid("reason is required: one sentence that helps the user decide.")
        }
        let alternatives = try arguments.texts("alternatives", maximumCount: 20) ?? []
        let evidence = try arguments.texts("evidence_transcript_ids", maximumCount: 20) ?? []
        guard evidence.allSatisfy({ UUID(uuidString: $0) != nil }) else {
            throw MCPServiceError.invalid("evidence_transcript_ids must be IDs from search_transcripts or find_misheard_words.")
        }
        _ = try arguments.text("idempotency_key")
        let target = try arguments.identifier("target_term_id")
        if action != "add", target == nil {
            throw MCPServiceError.invalid("target_term_id is required for update and delete. Get it from list_vocabulary.")
        }
        if action == "delete", !alternatives.isEmpty {
            throw MCPServiceError.invalid("delete removes the whole word, with all its alternatives. Removing only some of them is not possible: ask the user to do it in Vocabulary.")
        }
        if action == "update", alternatives.isEmpty {
            throw MCPServiceError.invalid("update adds alternatives: give at least one. It cannot rename a word.")
        }
        try validate(action: action, word: word, alternatives: alternatives, target: target)

        let identity = AgentVocabularyProposal.identity(action: action, word: word, alternatives: alternatives, target: target)
        // An approved change can be proposed again: the user may have removed the word since.
        let stored = try storedProposals()
        if let existing = stored.first(where: { $0.identity == identity && $0.status != "approved" }) {
            let rejected = existing.status == "rejected"
            return ["proposal_id": existing.id.uuidString, "status": existing.status,
                    "message": rejected ? "The user already rejected this change. Do not propose it again."
                        : "This proposal already exists; no duplicate was created."]
        }
        guard stored.filter({ ["pending", "applying"].contains($0.status) }).count < 200 else {
            throw MCPServiceError.invalid("Too many proposals are waiting. Ask the user to review them in Dictari > Settings > AI Agents.")
        }
        let proposal = AgentVocabularyProposal(
            id: UUID(),
            // UTC, whatever the time zone: proposals are ordered by this text.
            created: ISO8601DateFormatter().string(from: Date()),
            status: "pending",
            action: action,
            word: word,
            alternatives: alternatives,
            reason: reason,
            evidenceTranscriptIDs: evidence,
            targetTermID: target
        )
        // A larger file would be skipped by every reader: written, but never listed, never counted
        // towards the limit above and never shown to the user.
        let data = try encoder.encode(proposal)
        guard data.count <= Self.maximumProposalBytes else {
            throw MCPServiceError.invalid("The proposal is too large. Shorten reason and alternatives.")
        }
        try FileManager.default.createDirectory(at: proposalFolder, withIntermediateDirectories: true)
        try data.write(
            to: proposalFolder.appendingPathComponent(proposal.id.uuidString.lowercased()).appendingPathExtension("json"),
            options: .atomic
        )
        return ["proposal_id": proposal.id.uuidString, "status": "pending",
                "message": "Waiting for the user's approval in Dictari > Settings > AI Agents."]
    }

    /// Refuses what the approval page could not apply. The same rules run again there; here they
    /// let the agent correct itself instead of leaving the user a proposal that cannot work.
    private func validate(action: String, word: String, alternatives: [String], target: UUID?) throws {
        // Without the Vocabulary switch, only rules that say nothing about the user's words.
        let terms = granted().contains("vocabulary") ? try vocabulary() : nil
        var subject = VocabularyTerm(text: word)
        if let terms {
            if let target {
                guard let term = terms.first(where: { $0.id == target }) else {
                    throw MCPServiceError.notFound("No vocabulary word has that target_term_id. Get it from list_vocabulary.")
                }
                guard term.text.isSameWord(as: word) else {
                    throw MCPServiceError.invalid("target_term_id belongs to \u{201C}\(term.text)\u{201D}, not to \u{201C}\(word)\u{201D}. Send the matching pair.")
                }
                subject = term
            } else if let term = terms.first(where: { $0.text.isSameWord(as: word) }) {
                throw MCPServiceError.invalid("\u{201C}\(term.text)\u{201D} is already in the vocabulary. Use action update with target_term_id \(term.id.uuidString).")
            }
        }
        guard action != "delete" else { return }
        if action == "add", VocabularySuggestions.key(word).isEmpty {
            throw MCPServiceError.invalid("word has no letters or digits.")
        }
        // The rule reads letters only: without the symbol, C++ is the letter c.
        if action == "add", CorrectionDiff.isCommon(word), !word.contains(where: { "+#".contains($0) }) {
            throw MCPServiceError.invalid("\u{201C}\(word)\u{201D} is a common word. The vocabulary is for names and terms.")
        }
        let refused = alternatives.compactMap { phrase in
            VocabularySuggestions.refusal(of: phrase, for: subject, knownTerms: terms ?? [])
                .map { "\u{201C}\(phrase)\u{201D} \($0.agentExplanation)" }
        }
        guard refused.isEmpty else {
            throw MCPServiceError.invalid("Not proposed. \(refused.joined(separator: "; ")). Remove those and send the rest.")
        }
    }

    private func listProposals(_ arguments: MCPArguments) throws -> [String: Any] {
        try require("proposals")
        let status = try arguments.choice("status", of: ["all", "pending", "approved", "rejected"], default: "all")
        let proposals = try storedProposals().filter { proposal in
            // "applying" is an approval that was interrupted; the user still sees it as waiting.
            status == "all" || proposal.status == status || (status == "pending" && proposal.status == "applying")
        }
        return try listPage(proposals, id: \.id, arguments: arguments, defaultLimit: 20) { proposal in
            var item: [String: Any] = [
                "id": proposal.id.uuidString, "created": proposal.created, "status": proposal.status,
                "action": proposal.action, "word": proposal.word, "reason": proposal.reason,
            ]
            if !proposal.alternatives.isEmpty { item["alternatives"] = proposal.alternatives }
            if !proposal.evidenceTranscriptIDs.isEmpty { item["evidence_transcript_ids"] = proposal.evidenceTranscriptIDs }
            item["target_term_id"] = proposal.targetTermID?.uuidString
            item["decided"] = proposal.decided
            return item
        }
    }

    // MARK: - Paging and text

    private static func encodeCursor(_ entry: HistoryEntry) -> String? {
        let data = try? JSONSerialization.data(withJSONObject: [
            "date": entry.date.timeIntervalSinceReferenceDate, "id": entry.id.uuidString,
        ], options: [.sortedKeys])
        return data?.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private static func decodeCursor(_ raw: String) throws -> (date: Date, id: String) {
        guard let data = Data(base64Encoded: raw + String(repeating: "=", count: (4 - raw.count % 4) % 4)),
              let cursor = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = cursor["date"] as? Double, let identifier = cursor["id"] as? String else {
            throw MCPServiceError.invalid("cursor must be the next_cursor of the previous page. Leave it out to start from the newest.")
        }
        return (Date(timeIntervalSinceReferenceDate: timestamp), identifier)
    }

    /// The cursor names the last item handed out, because a count alone skips or repeats items
    /// when something is added or deleted between two pages. The count is for when that very item
    /// is gone: the one after it has taken its place.
    private func listPage<T>(_ items: [T], id: (T) -> UUID, arguments: MCPArguments, defaultLimit: Int,
                             _ describe: (T) -> [String: Any]) throws -> [String: Any] {
        let limit = try arguments.integer("limit", default: defaultLimit, in: 1...Self.maximumLimit)
        var offset = 0
        if let raw = try arguments.cursor() {
            let parts = raw.split(separator: "_")
            guard parts.count == 2, let count = Int(parts[0]), count > 0, let last = UUID(uuidString: String(parts[1])) else {
                throw MCPServiceError.invalid("cursor must be the next_cursor of the previous page. Leave it out to start from the first.")
            }
            offset = items.firstIndex { id($0) == last }.map { $0 + 1 } ?? min(count - 1, items.count)
        }
        let end = min(items.count, offset + limit)
        var result: [String: Any] = ["items": items[offset..<end].map(describe), "total": items.count]
        if end < items.count { result["next_cursor"] = "\(end)_\(id(items[end - 1]).uuidString)" }
        return result
    }

    private func page(_ text: String, arguments: MCPArguments, defaultLimit: Int, into result: inout [String: Any]) throws {
        let offset = try arguments.integer("offset", default: 0, in: 0...10_000_000)
        let limit = try arguments.integer("max_chars", default: defaultLimit, in: 1...Self.maximumTextCharacters)
        let chunk = characterSlice(text, offset: offset, limit: limit)
        result["text"] = chunk.text
        if chunk.hasMore {
            result["next_offset"] = offset + chunk.count
            result["text_length"] = text.count
        }
    }

    /// The words of a query, folded for comparison, without the punctuation people type around them.
    /// Never empty for a query that says something: no words means every dictation.
    static func searchWords(_ query: String?) -> [String] {
        guard let query else { return [] }
        let words = query.folded.split(whereSeparator: \.isWhitespace).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"'()[]-\u{2013}\u{2014}\u{201C}\u{201D}\u{00AB}\u{00BB}\u{2026}"))
        }.filter { !$0.isEmpty }
        return words.isEmpty ? [query] : words
    }

    private func snippet(of text: String, around words: [String], characters: Int) -> String {
        var start = 0
        // One character for one: a position in `plain` is the same position in `text`.
        let plain = text.withStraightApostrophes
        if let match = words.lazy.compactMap({ plain.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }).first {
            start = max(0, plain.distance(from: plain.startIndex, to: match.lowerBound) - characters / 3)
        }
        let chunk = characterSlice(text, offset: start, limit: characters)
        return (start > 0 ? "…" : "") + chunk.text + (chunk.hasMore ? "…" : "")
    }

    private func characterSlice(_ text: String, offset: Int, limit: Int) -> (text: String, count: Int, hasMore: Bool) {
        guard let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex), start < text.endIndex else {
            return ("", 0, false)
        }
        guard limit > 0 else { return ("", 0, true) }
        let chunk = text[start...].prefix(limit)
        return (String(chunk), chunk.count, chunk.endIndex < text.endIndex)
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = calendar.timeZone
        return formatter.string(from: date)
    }

    private func ranked(_ values: [String: Int], limit: Int) -> [[Any]] {
        values.sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value }
            .prefix(limit).map { [$0.key, $0.value] }
    }

    private func boundedData(at url: URL, maximumBytes: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard (values.fileSize ?? 0) <= maximumBytes else {
            throw MCPServiceError.invalid("\(url.lastPathComponent) exceeds the safety limit.")
        }
        return try Data(contentsOf: url)
    }

    // MARK: - Envelopes

    private func toolResult(_ payload: [String: Any], isError: Bool = false) -> [String: Any] {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        var result: [String: Any] = ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
        if isError { result["isError"] = true }
        return result
    }

    private func successResponse(id: Any, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}".utf8)
    }
}

extension AgentVocabularyProposal {
    /// Two proposals with the same identity ask for the same change, whatever the agent wrote as
    /// reason or evidence.
    var identity: String { Self.identity(action: action, word: word, alternatives: alternatives, target: targetTermID) }

    static func identity(action: String, word: String, alternatives: [String], target: UUID?) -> String {
        let variants = Set(alternatives.map(\.folded)).sorted()
        return ([action, target?.uuidString ?? "", word.folded] + (action == "delete" ? [] : variants)).joined(separator: "\u{1F}")
    }
}

private extension String {
    var folded: String {
        withStraightApostrophes.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).lowercased()
    }

    /// The engine writes l'app, the macOS keyboard l\u{2019}app in a correction, and an agent either.
    var withStraightApostrophes: String {
        // Every dictation passes here on each search; hardly any has a character in this range.
        guard utf8.contains(0xE2) else { return self }
        return String(map { $0 == "\u{2019}" || $0 == "\u{2018}" ? "'" : $0 })
    }

    /// The comparison `VocabularyStore.add` merges by. `VocabularySuggestions.key` drops symbols,
    /// so it would take C# for C++.
    func isSameWord(as other: String) -> Bool {
        compare(other, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    func containsAll(_ words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        let text = folded
        return words.allSatisfy(text.contains)
    }
}
