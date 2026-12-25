import Foundation
import Testing

/// What a connected agent gets back, tool by tool. All data is invented.
struct LocalMCPToolTests {
    private let fixture: MCPToolFixture

    init() throws { fixture = try MCPToolFixture() }

    // MARK: Dates and arguments

    @Test("A bare day, fractions, offsets and Unix time all filter", arguments: [
        ("2026-12-02", 2), ("2026-12-02T00:00:00+01:00", 2), ("2026-12-01T23:00:00.000Z", 2),
        ("2026-12-03 09:00", 1), ("2026-12-04", 0),
    ])
    func sinceFilters(since: String, expected: Int) throws {
        // Regression: ISO8601DateFormatter refused all but one spelling, nil meant "no filter", and
        // an agent asking for one day was handed the whole history.
        let result = try fixture.call("search_transcripts", ["since": since])
        #expect(result["total"] as? Int == expected)
    }

    @Test("until includes the whole day, minute or second it names", arguments: [
        ("2026-12-01", 1), ("2026-12-02", 2), ("2026-12-01T23:30", 1), ("2026-12-01T23:29:59", 0),
    ])
    func untilIsInclusive(until: String, expected: Int) throws {
        #expect(try fixture.call("search_transcripts", ["until": until])["total"] as? Int == expected)
    }

    @Test func numbersAreUnixTime() throws {
        let day2 = MCPToolFixture.date("2026-12-02T00:00:00+01:00").timeIntervalSince1970
        #expect(try fixture.call("get_statistics", ["since": day2])["sessions"] as? Int == 3)
    }

    @Test("What cannot be understood is refused, never ignored", arguments: [
        ("search_transcripts", #"{"since":"yesterday"}"#, "since"),
        ("search_transcripts", #"{"since":"2026-02-30"}"#, "since"),
        ("search_transcripts", #"{"since":"2026-12-03","until":"2026-12-01"}"#, "earlier"),
        ("search_transcripts", #"{"since":1766620800000}"#, "since"),
        ("search_transcripts", #"{"language":"Italian"}"#, "two-letter"),
        ("search_transcripts", #"{"after":"2026-12-01"}"#, "Unknown argument: after"),
        ("search_transcripts", #"{"limit":true}"#, "limit"),
        ("search_transcripts", #"{"limit":2.5}"#, "limit"),
        ("search_transcripts", #"{"status":"failed"}"#, "status"),
        ("search_transcripts", #"{"cursor":"nonsense"}"#, "cursor"),
        ("search_transcripts", #"{"fields":["everything"]}"#, "fields"),
        ("list_media", #"{"cursor":"nonsense"}"#, "cursor"),
        ("get_statistics", #"{"query":"password"}"#, "Unknown argument: query"),
        ("get_media_transcript", #"{"id":"not-an-id"}"#, "id"),
        ("propose_vocabulary_change", "{\"action\":\"add\",\"word\":\"Foo\",\"reason\":\"x\",\"alternatives\":[\"\(String(repeating: "é", count: 201))\"]}", "200 characters"),
    ])
    func badArguments(tool: String, json: String, mention: String) throws {
        let arguments = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(try fixture.failure(tool, arguments).contains(mention))
    }

    @Test func nullMeansNotGiven() throws {
        #expect(try fixture.call("search_transcripts", ["since": NSNull(), "query": NSNull()])["total"] as? Int == 3)
    }

    @Test func aFilterFilledWithNothingIsNotAFilter() throws {
        // Some clients send every optional argument; an empty list used to strip every field.
        let item = try #require((try fixture.call("search_transcripts", ["fields": [String]()])["items"] as? [[String: Any]])?.first)
        #expect(item["snippet"] != nil && item["date"] != nil)
    }

    @Test("Days are whole when the clocks change", arguments: [("2026-03-29", 23), ("2026-10-25", 25)])
    func daysFollowTheClockChange(day: String, hours: Int) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Rome"))
        let span = try #require(MCPArguments.parse(day, calendar: calendar))
        #expect(span.end.timeIntervalSince(span.start) == Double(hours) * 3_600)
        #expect(calendar.component(.hour, from: span.start) == 0)
    }

    // MARK: Dictations

    @Test func fullTextNeedsOneCall() throws {
        let result = try fixture.call("search_transcripts", ["text": "full", "limit": 2])
        let items = try #require(result["items"] as? [[String: Any]])
        #expect(items.map { $0["text"] as? String } == ["Kubernetes è pronto per la demo", "Chiama Giulia domani mattina"])
        let next = try fixture.call("search_transcripts", ["text": "full", "limit": 2, "cursor": try #require(result["next_cursor"])])
        #expect((next["items"] as? [[String: Any]])?.count == 1)
        #expect(next["next_cursor"] == nil)
    }

    @Test func fullTextPagesStayBounded() throws {
        // 100 long dictations: the page stops at the cap, nothing is skipped and nothing repeats.
        try fixture.write(history: (0..<100).map { index in
            MCPToolFixture.entry(String(repeating: "parola ", count: 300), at: "2026-12-01T10:00:00+01:00", offset: Double(index))
        } + [MCPToolFixture.entry(String(repeating: "x", count: 9_000), at: "2026-12-05T10:00:00+01:00")])
        var seen: [String] = []
        var cursor: Any?
        repeat {
            var arguments: [String: Any] = ["text": "full", "limit": 100]
            arguments["cursor"] = cursor
            let page = try fixture.call("search_transcripts", arguments)
            let items = try #require(page["items"] as? [[String: Any]])
            #expect(items.reduce(0) { $0 + (($1["text"] as? String)?.count ?? 0) } <= LocalMCPService.maximumPageCharacters)
            if seen.isEmpty { #expect(items.first?["truncated"] as? Bool == true) }
            seen += items.compactMap { $0["id"] as? String }
            cursor = page["next_cursor"]
        } while cursor != nil
        #expect(seen.count == 101)
        #expect(Set(seen).count == 101)
    }

    @Test func pagesSurviveNewAndDeletedDictations() throws {
        // Two share a moment with a fraction of a second, which the cursor has to carry exactly.
        let moments = [0.1, 7.123_456_789, 7.123_456_789, 20, 30]
        var history = moments.map { MCPToolFixture.entry("nota", at: "2026-12-01T10:00:00+01:00", offset: $0) }
        try fixture.write(history: history)
        func ids(_ page: [String: Any]) -> [String] { (page["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        let first = try fixture.call("search_transcripts", ["limit": 3])
        var seen = ids(first)
        history.removeAll { $0.id.uuidString == seen.last }
        history.append(MCPToolFixture.entry("nuova", at: "2026-12-02T10:00:00+01:00"))
        try fixture.write(history: history)
        seen += ids(try fixture.call("search_transcripts", ["limit": 3, "cursor": try #require(first["next_cursor"])]))
        #expect(seen.count == 5)
        #expect(Set(seen).count == 5)
    }

    @Test func punctuationDoesNotHideAMatch() throws {
        try fixture.write(history: [
            MCPToolFixture.entry(String(repeating: "parola ", count: 80) + "poi l\u{2019}appuntamento con Giulia", at: "2026-12-01T10:00:00+01:00"),
            MCPToolFixture.entry("e poi c'è Marco", at: "2026-12-02T10:00:00+01:00"),
        ])
        for query in ["l'appuntamento", "l\u{2019}appuntamento", "giulia \u{2013} appuntamento", "Giulia ?"] {
            let result = try fixture.call("search_transcripts", ["query": query])
            #expect(result["total"] as? Int == 1, "\(query)")
            let snippet = (result["items"] as? [[String: Any]])?.first?["snippet"] as? String
            #expect(snippet?.contains("appuntamento") == true, "The excerpt shows the match, not the start: \(query)")
        }
        #expect(try fixture.call("search_transcripts", ["query": "c\u{2019}è"])["total"] as? Int == 1)
        #expect(try fixture.call("search_transcripts", ["query": "\u{2013}"])["total"] as? Int == 0, "Not every dictation")
    }

    @Test func aHitInTheOriginalShowsTheOriginal() throws {
        // text is the correction, where the words asked for are not to be found.
        let hit = try #require((try fixture.call("search_transcripts", ["query": "cooper netes", "text": "full"])["items"] as? [[String: Any]])?.first)
        #expect(hit["text"] as? String == "Kubernetes è pronto per la demo")
        #expect(hit["original"] as? String == "Cooper netes è pronto per la demo")
        let plain = try #require((try fixture.call("search_transcripts", ["query": "kubernetes", "text": "full"])["items"] as? [[String: Any]])?.first)
        #expect(plain["original"] == nil)
    }

    @Test func aCutOriginalSaysSo() throws {
        let entry = MCPToolFixture.entry(String(repeating: "x", count: 9_000), at: "2026-12-05T10:00:00+01:00", correction: "breve")
        try fixture.write(history: [entry])
        #expect(try fixture.call("get_transcript", ["id": entry.id.uuidString])["original_truncated"] as? Bool == true)
        #expect(try fixture.call("get_transcript", ["id": entry.id.uuidString])["next_offset"] == nil)
    }

    @Test func aLongHistoryIsSearchedQuickly() throws {
        try fixture.write(history: (0..<10_000).map { index in
            MCPToolFixture.entry((0..<60).map { "parola\(($0 * 31 + index) % 900)" }.joined(separator: " "), at: "2026-12-01T10:00:00+01:00", offset: Double(index))
        })
        let elapsed = try ContinuousClock().measure { _ = try fixture.call("search_transcripts", ["query": "parola12 parola999"]) }
        print("search_transcripts over 10000 dictations: \(elapsed)")
        #expect(elapsed < .seconds(20))
    }

    @Test("Words match in any order, in the correction or in the original", arguments: [
        ("mattina giulia", 1), ("GIULIA, domani!", 1), ("giulia kubernetes", 0), ("cooper netes", 1), ("kubernetes", 1),
    ])
    func searchMatchesWords(query: String, expected: Int) throws {
        #expect(try fixture.call("search_transcripts", ["query": query])["total"] as? Int == expected)
    }

    @Test func failuresAreLeftOutUnlessAsked() throws {
        #expect(try fixture.call("search_transcripts")["total"] as? Int == 3)
        let failures = try fixture.call("search_transcripts", ["status": "failure"])
        #expect((failures["items"] as? [[String: Any]])?.first?["status"] as? String == "failure")
        #expect(try fixture.call("search_transcripts", ["status": "all"])["total"] as? Int == 4)
    }

    @Test func oneDictationCarriesItsOriginalAndUncertainWords() throws {
        let result = try fixture.call("get_transcript", ["id": MCPToolFixture.corrected.uuidString])
        #expect(result["text"] as? String == "Kubernetes è pronto per la demo")
        #expect(result["original"] as? String == "Cooper netes è pronto per la demo")
        #expect(result["uncertain_words"] as? [String] == ["Cooper netes"])
        #expect(result["next_offset"] == nil)
    }

    @Test func statisticsFollowTheUsersDay() throws {
        // 23:30 in Rome is 22:30 UTC, and 00:10 in Rome is the previous day in UTC.
        try fixture.write(history: [
            MCPToolFixture.entry("uno due", at: "2026-12-02T00:10:00+01:00"),
            MCPToolFixture.entry("tre", at: "2026-12-01T23:30:00+01:00"),
        ])
        let result = try fixture.call("get_statistics")
        let days = try #require(result["daily_words"] as? [[Any]])
        #expect(days.map { $0[0] as? String } == ["2026-12-02", "2026-12-01"])
        #expect(days.map { $0[1] as? Int } == [2, 1])
        #expect(result["time_zone"] as? String == "Europe/Rome")
    }

    @Test func theRangeOfStatisticsReadsLikeUntil() throws {
        // The first moment after the period used to be reported: "until 1 December" came back as
        // 2 December, and sent back as until it would have included it.
        let range = try #require(try fixture.call("get_statistics", ["since": "2026-12-01", "until": "2026-12-01"])["range"] as? [String: Any])
        #expect(range["since"] as? String == "2026-12-01T00:00:00+01:00")
        #expect(range["until"] as? String == "2026-12-01T23:59:59+01:00")
    }

    // MARK: Meetings

    @Test func aPhraseIsFoundAcrossBlocksOfTheSameVoice() throws {
        func block(_ start: Double, _ source: String, _ text: String) -> MediaSegment {
            MediaSegment(start: start, duration: 20, source: source, text: text)
        }
        func hits(_ segments: [MediaSegment], _ words: String...) -> [Double] {
            var document = MediaDocument(title: "Meeting", language: "it")
            document.segments = segments
            return LocalMCPService.hits(in: document, words: words).map(\.start)
        }
        // With the microphone on, the next block in time is what the other side said meanwhile.
        let meeting = [block(0, "App audio", "parliamo del budget"), block(0, "Microphone", "sì certo"),
                       block(20, "App audio", "da chiudere a marzo"), block(20, "Microphone", "va bene")]
        #expect(hits(meeting, "budget", "marzo") == [0])
        #expect(hits(meeting, "budget", "certo") == [0], "Question and answer")
        #expect(hits(meeting, "marzo") == [20], "Counted where it is said, once")
        // Two blocks with an hour of silence between them are not one phrase.
        #expect(hits([block(0, "File", "budget"), block(3_600, "File", "marzo")], "budget", "marzo") == [])
    }

    @Test func listPagesSurviveNewAndDeletedItems() throws {
        var terms = (0..<6).map { VocabularyTerm(text: "Nome\($0)") }
        try fixture.write(vocabulary: terms)
        func words(_ page: [String: Any]) -> [String] { (page["items"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }
        let first = try fixture.call("list_vocabulary", ["limit": 2])
        #expect(words(first) == ["Nome0", "Nome1"])
        // A number of items to skip would now jump over Nome2.
        try fixture.write(vocabulary: Array(terms.dropFirst()))
        let second = try fixture.call("list_vocabulary", ["limit": 2, "cursor": try #require(first["next_cursor"])])
        #expect(words(second) == ["Nome2", "Nome3"])
        // The item the cursor stands on can go away too.
        terms = terms.filter { !["Nome0", "Nome3"].contains($0.text) }
        try fixture.write(vocabulary: terms)
        #expect(words(try fixture.call("list_vocabulary", ["limit": 2, "cursor": try #require(second["next_cursor"])])).contains("Nome4"))
        try fixture.write(vocabulary: [VocabularyTerm(text: "Nuovo")] + terms)
        #expect(words(try fixture.call("list_vocabulary", ["limit": 9, "cursor": try #require(first["next_cursor"])])) == ["Nome2", "Nome4", "Nome5"])
    }

    @Test func meetingsAreSearchedByWhatWasSaid() throws {
        let result = try fixture.call("list_media", ["query": "budget marzo"])
        let items = try #require(result["items"] as? [[String: Any]])
        #expect(items.count == 1)
        #expect(items.first?["hit_count"] as? Int == 1, "A phrase split over two blocks is one hit")
        let hit = try #require((items.first?["hits"] as? [[String: Any]])?.first)
        #expect(hit["at"] as? String == "01:00:20")
        #expect(hit["speaker"] as? String == "Speaker 1")
        #expect(try fixture.call("list_media", ["query": "weekly"])["total"] as? Int == 1, "Titles still match")
        #expect(try fixture.call("list_media", ["query": "vacanze"])["total"] as? Int == 0)
    }

    @Test func aStretchOfAMeetingCanBeRead() throws {
        let result = try fixture.call("get_media_transcript", ["id": MCPToolFixture.meeting.uuidString, "from": "1:00:40", "to": "1:00:50"])
        let text = try #require(result["text"] as? String)
        #expect(text.contains("a marzo"))
        #expect(!text.contains("Buongiorno"))
        #expect(!text.contains("budget"))
        #expect(try fixture.failure("get_media_transcript", ["id": MCPToolFixture.meeting.uuidString, "from": "soon"]).contains("HH:MM:SS"))
    }

    @Test func aHugePositionIsNotACrash() throws {
        // Regression: "9223372036854775807:00:00" overflowed an Int and took the app down.
        let result = try fixture.call("get_media_transcript", ["id": MCPToolFixture.meeting.uuidString, "from": "9223372036854775807:00:00"])
        #expect(result["text"] as? String == "")
    }

    // MARK: Permissions

    @Test func aSwitchTurnedOffInTheAppClosesTheScopeBeforeItIsSaved() throws {
        // settings.json still says yes: saving can be paused or fail.
        fixture.service.setGrantedScopes(["statistics"])
        #expect(try fixture.failure("search_transcripts", [:]).contains("disabled"))
        #expect(try fixture.call("get_statistics")["sessions"] as? Int == 4)
        // And the app alone cannot open what the saved settings deny.
        try fixture.write(settings: ["mcpEnabled": true, "mcpStatisticsAccess": false])
        #expect(try fixture.failure("get_statistics", [:]).contains("disabled"))
    }

    @Test func everyDataToolNeedsItsSwitch() throws {
        try fixture.write(settings: ["mcpEnabled": true])
        let id = UUID().uuidString
        for (tool, arguments) in [
            ("search_transcripts", [:]), ("get_transcript", ["id": id]), ("get_statistics", [:]), ("list_media", [:]),
            ("get_media_transcript", ["id": id]), ("find_misheard_words", [:]), ("list_vocabulary", [:]), ("list_proposals", [:]),
            ("propose_vocabulary_change", ["action": "add", "word": "Foo", "reason": "x"]),
        ] as [(String, [String: Any])] {
            #expect(try fixture.failure(tool, arguments).contains("disabled"), "\(tool)")
        }
    }

    // MARK: Proposals

    @Test func aProposalMustNameTheWordItChanges() throws {
        // Regression: the card showed the agent's word while approval acted on the ID, so a user
        // could approve deleting one word and lose another.
        let terms = try #require(try fixture.call("list_vocabulary")["items"] as? [[String: Any]])
        let id = try #require(terms.first { $0["text"] as? String == "Kubernetes" }?["id"] as? String)
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "delete", "word": "Foo", "reason": "x", "target_term_id": id]).contains("Kubernetes"))
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "delete", "word": "Kubernetes", "reason": "x", "target_term_id": UUID().uuidString]).contains("target_term_id"))
        #expect(try fixture.call("propose_vocabulary_change", ["action": "delete", "word": "kubernetes", "reason": "x", "target_term_id": id])["status"] as? String == "pending")
    }

    @Test func alternativesThatWouldDamageSentencesAreRefusedWithTheReason() throws {
        let message = try fixture.failure("propose_vocabulary_change", [
            "action": "add", "word": "Dovrebbe", "alternatives": ["dove", "Kubernetes", "dovrebe"], "reason": "x",
        ])
        #expect(message.contains("dove") && message.contains("common word"))
        #expect(message.contains("already belongs to Kubernetes"))
        #expect(!message.contains("dovrebe\u{201D}"))
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "add", "word": "Kubernetes", "reason": "x"]).contains("already in the vocabulary"))
    }

    @Test func namesMadeOfSymbolsAreTheirOwnWords() throws {
        // Comparing letters only, C# was "already in the vocabulary" as C++, and both were "a common word".
        let term = VocabularyTerm(text: "C++")
        try fixture.write(vocabulary: [term])
        #expect(try fixture.call("propose_vocabulary_change", ["action": "add", "word": "C#", "alternatives": ["si sharp"], "reason": "x"])["status"] as? String == "pending")
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "delete", "word": "C#", "reason": "x", "target_term_id": term.id.uuidString]).contains("C++"))
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "add", "word": "c++", "reason": "x"]).contains("already in the vocabulary"))
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "add", "word": "dove", "reason": "x"]).contains("common word"))
        #expect(try fixture.failure("propose_vocabulary_change", ["action": "add", "word": "\u{2026}!", "reason": "x"]).contains("letters"))
    }

    @Test func deletingAWordIsNotMistakenForRemovingAnAlternative() throws {
        // The alternatives were ignored and the whole word went up for deletion.
        let term = VocabularyTerm(text: "Kubernetes", alternatives: ["cooper netes"])
        try fixture.write(vocabulary: [term])
        #expect(try fixture.failure("propose_vocabulary_change", [
            "action": "delete", "word": "Kubernetes", "alternatives": ["cooper netes"], "reason": "x", "target_term_id": term.id.uuidString,
        ]).contains("whole word"))
    }

    @Test func withoutTheVocabularySwitchAnswersDoNotRevealIt() throws {
        try fixture.write(settings: ["mcpEnabled": true, "mcpAllowProposals": true])
        #expect(try fixture.call("propose_vocabulary_change", ["action": "add", "word": "Kubernetes", "reason": "x"])["status"] as? String == "pending")
        let other = try fixture.call("propose_vocabulary_change", ["action": "delete", "word": "Foo", "reason": "x", "target_term_id": UUID().uuidString])
        #expect(other["status"] as? String == "pending", "The app checks it again before the user can approve")
    }

    @Test func theSameChangeIsStoredOnceAndARejectionLasts() throws {
        let first = try fixture.call("propose_vocabulary_change", ["action": "add", "word": "Grafana", "alternatives": ["graffana", "grafanna"], "reason": "a"])
        let again = try fixture.call("propose_vocabulary_change", ["action": "add", "word": "grafana", "alternatives": ["grafanna", "Graffana"], "reason": "b", "idempotency_key": "k"])
        #expect(first["proposal_id"] as? String == again["proposal_id"] as? String)
        // Regression: a reused key used to swallow a different proposal.
        let other = try fixture.call("propose_vocabulary_change", ["action": "add", "word": "Zelda", "reason": "c", "idempotency_key": "k"])
        #expect(other["status"] as? String == "pending")
        #expect(other["proposal_id"] as? String != first["proposal_id"] as? String)

        try fixture.decide(try #require(first["proposal_id"] as? String), "rejected")
        let retried = try fixture.call("propose_vocabulary_change", ["action": "add", "word": "Grafana", "alternatives": ["graffana", "grafanna"], "reason": "please"])
        #expect(retried["status"] as? String == "rejected")
        #expect(try fixture.call("list_proposals", ["status": "pending"])["total"] as? Int == 1)
    }

    @Test @MainActor func aPendingProposalIsFoundAmongManyDecidedOnes() throws {
        // Regression: only the first 500 files, in directory order, were ever read.
        for index in 0..<600 { try fixture.store(word: "Decided\(index)", status: "rejected") }
        try fixture.store(word: "Waiting", status: "pending")
        #expect(try fixture.call("list_proposals", ["status": "pending"])["total"] as? Int == 1)
        let store = AgentProposalStore(root: fixture.root.appendingPathComponent("Agent Proposals", isDirectory: true))
        #expect(store.pending.map(\.word) == ["Waiting"])
    }

    // MARK: Misheard words

    @Test func misheardWordsComeWithEvidence() throws {
        var history = (0..<3).map { MCPToolFixture.entry("Ho parlato con Zorbax ieri", at: "2026-12-0\($0 + 1)T10:00:00+01:00", uncertain: "Zorbax") }
        history += (0..<2).map { MCPToolFixture.entry("Il cluster Kubernettes è lento", at: "2026-12-1\($0)T10:00:00+01:00", uncertain: nil) }
        history.append(MCPToolFixture.entry("Scrivi a Zorbini", at: "2026-12-20T10:00:00+01:00", correction: "Scrivi a Zorbinni"))
        try fixture.write(history: history)
        let result = try fixture.call("find_misheard_words")
        let items = try #require(result["items"] as? [[String: Any]])
        #expect(items.map { $0["evidence"] as? String } == ["corrected_by_user", "sounds_like", "low_confidence"])
        #expect(items.map { $0["heard"] as? String } == ["Zorbini", "Kubernettes", "Zorbax"])
        #expect(items[1]["probably"] as? String == "Kubernetes")
        #expect(items[2]["probably"] == nil)
        #expect(items[2]["uncertain"] as? Int == 3)
        #expect((items[2]["examples"] as? [[String: Any]])?.count == 2)
        #expect(result["dictations_scanned"] as? Int == 6)
        // Asked about one name that the vocabulary does not have yet.
        let one = try fixture.call("find_misheard_words", ["word": "Zorbacs", "min_count": 1])
        #expect((one["items"] as? [[String: Any]])?.first?["heard"] as? String == "Zorbax")
    }

    @Test func misheardWordsStayQuickOnALongHistory() throws {
        let words = ["allora", "il", "progetto", "Zorbax", "riunione", "cliente", "domani", "Kubernettes", "sistema", "e", "poi", "fattura"]
        try fixture.write(history: (0..<2_000).map { index in
            MCPToolFixture.entry((0..<60).map { words[($0 * 7 + index) % words.count] + ($0 % 5 == 0 ? "\(index % 97)" : "") }.joined(separator: " "),
                                 at: "2026-12-01T10:00:00+01:00", offset: Double(index), uncertain: nil)
        })
        let elapsed = try ContinuousClock().measure { _ = try fixture.call("find_misheard_words") }
        #expect(elapsed < .seconds(20), "The listener answers one request at a time")
        print("find_misheard_words over 2000 dictations: \(elapsed)")
    }

    @Test func examplesShowTheWordAndHowOftenItWasUnsure() throws {
        // "Zorbini" inside "Zorbinino" is another word: an example of it is evidence of nothing.
        var history = [MCPToolFixture.entry("Senti Zorbinino domani", at: "2026-12-20T10:00:00+01:00")]
        history += (0..<2).map { MCPToolFixture.entry("Chiama Kuber netis adesso", at: "2026-12-0\($0 + 1)T10:00:00+01:00", uncertain: "Kuber netis") }
        history += [MCPToolFixture.entry("Kuber netista e basta", at: "2026-12-10T10:00:00+01:00"),
                    MCPToolFixture.entry("Scrivi a Zorbini", at: "2026-12-05T10:00:00+01:00", uncertain: "Zorbini", correction: "Scrivi a Zorbinni")]
        try fixture.write(history: history)
        let items = try #require(try fixture.call("find_misheard_words")["items"] as? [[String: Any]])
        let corrected = try #require(items.first { $0["heard"] as? String == "Zorbini" })
        #expect(corrected["uncertain"] as? Int == 1)
        let split = try #require(items.first { $0["heard"] as? String == "Kuber netis" })
        #expect(split["count"] as? Int == 2)
        #expect(split["uncertain"] as? Int == 2)
        #expect((split["examples"] as? [[String: Any]])?.allSatisfy { $0["text"] as? String == "Chiama Kuber netis adesso" } == true)
        #expect(MishearingReport.excerpt(of: "Zorbini", in: String(repeating: "Zorbinino ", count: 30) + "Zorbini").hasSuffix("Zorbini"))
    }

    @Test func noKindOfEvidenceCrowdsOutTheOthers() {
        func items(_ kind: MishearingReport.Evidence, _ count: Int) -> [MishearingReport.Item] {
            (0..<count).map { MishearingReport.Item(heard: "\(kind.rawValue)\($0)", evidence: kind, count: 1, uncertain: 0) }
        }
        func kinds(_ corrected: Int, _ alike: Int, _ unsure: Int, limit: Int) -> [Int] {
            let chosen = MishearingReport.share(corrected: items(.correctedByUser, corrected), alike: items(.soundsLike, alike),
                                                unsure: items(.lowConfidence, unsure), limit: limit)
            return [.correctedByUser, .soundsLike, .lowConfidence].map { kind in chosen.count { $0.evidence == kind } }
        }
        #expect(kinds(3, 100, 100, limit: 25) == [3, 11, 11])
        #expect(kinds(0, 100, 2, limit: 25) == [0, 23, 2])
        #expect(kinds(0, 2, 100, limit: 25) == [0, 2, 23])
        #expect(kinds(40, 10, 10, limit: 25) == [25, 0, 0])
        #expect(kinds(1, 2, 3, limit: 25) == [1, 2, 3])
    }

    // MARK: Hostile input

    @Test("A malformed message is answered, not fatal", arguments: [
        // The only way to an infinite number in JSON; echoing it raised an exception Swift cannot catch.
        #"{"jsonrpc":"2.0","id":-1e999,"method":"ping"}"#,
        #"{"jsonrpc":"2.0","id":-1e999}"#,
        #"{"jsonrpc":"2.0","id":[[-1e999]],"method":"ping"}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"limit":-1e999}}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_transcripts","arguments":{"query":"\ud800"}}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_transcripts","arguments":[1]}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":{"a":1}}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_media","arguments":{"cursor":-1e999}}}"#,
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_statistics","arguments":{"since":-1e999}}}"#,
    ])
    func malformedMessages(json: String) throws {
        let response = try #require(fixture.service.handle(Data(json.utf8)))
        let object = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
        #expect(object["error"] != nil || (object["result"] as? [String: Any])?["isError"] as? Bool == true)
    }

    @Test func deepNestingIsAParseError() throws {
        let response = try #require(fixture.service.handle(Data(String(repeating: "[", count: 500_000).utf8)))
        #expect(String(decoding: response, as: UTF8.self).contains("-32700"))
    }

    // MARK: What the agent is told

    @Test func instructionsFitWhatClientsRead() throws {
        #expect(MCPToolCatalog.instructions.count <= 512)
        #expect(!MCPToolCatalog.instructions.contains("\n"))
        let result = try fixture.request("initialize", ["protocolVersion": "2025-11-25"])["result"] as? [String: Any]
        #expect(result?["instructions"] as? String == MCPToolCatalog.instructions)
        for name in MCPToolCatalog.instructions.matches(of: /[a-z]+_[a-z_]+/).map({ String($0.output) }) {
            #expect(MCPToolCatalog.tool(named: name) != nil, "\(name) is not a tool")
        }
    }

    @Test func everyArgumentIsDeclaredAndDescribed() throws {
        for tool in MCPToolCatalog.tools {
            let schema = try #require(tool.definition["inputSchema"] as? [String: Any])
            #expect(schema["additionalProperties"] as? Bool == false)
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            for (name, property) in properties {
                #expect((property["description"] as? String)?.isEmpty == false, "\(tool.name).\(name)")
            }
            #expect(Set(tool.required).isSubset(of: properties.keys))
        }
    }

    @Test func anUnknownToolIsAProtocolError() throws {
        let error = try #require(try fixture.request("tools/call", ["name": "drop_everything"])["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32602)
    }

    @Test func aNewerProtocolGetsAnEmptyRefusal() throws {
        // Clients that speak the stateless 2026-07-28 revision fall back to `initialize` only when
        // the answer is a 400 without a body. Keep it empty until that revision is supported whole.
        let request = MCPHTTPRequest(method: "POST", path: "/mcp", headers: [
            "host": "127.0.0.1:54876", "content-type": "application/json", "authorization": "Bearer t",
            "mcp-protocol-version": "2026-07-28",
        ], body: Data(#"{"jsonrpc":"2.0","id":1,"method":"server/discover"}"#.utf8))
        let response = LocalMCPHTTP.route(request, service: fixture.service, port: 54_876, token: "t")
        #expect(response.status == 400)
        #expect(response.body.isEmpty)
    }
}

private final class MCPToolFixture {
    static let corrected = UUID(uuidString: "00000000-0000-0000-0000-0000000000C0")!
    static let meeting = UUID(uuidString: "00000000-0000-0000-0000-0000000000E0")!
    let root: URL
    let service: LocalMCPService

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictari-mcp-tools-" + UUID().uuidString, isDirectory: true)
        service = LocalMCPService(root: root, timeZone: TimeZone(identifier: "Europe/Rome")!)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try write(settings: ["mcpEnabled": true, "mcpHistoryAccess": true, "mcpStatisticsAccess": true,
                             "mcpMediaAccess": true, "mcpVocabularyAccess": true, "mcpAllowProposals": true])
        var corrected = Self.entry("Cooper netes è pronto per la demo", at: "2026-12-03T09:00:00+01:00", uncertain: "Cooper netes",
                                   correction: "Kubernetes è pronto per la demo")
        corrected.id = Self.corrected
        try write(history: [
            corrected,
            Self.entry("Chiama Giulia domani mattina", at: "2026-12-02T08:00:00+01:00"),
            Self.entry("Buonanotte", at: "2026-12-01T23:30:00+01:00"),
            Self.entry("", at: "2026-12-02T12:00:00+01:00", tag: "no speech"),
        ])
        try JSONEncoder().encode([VocabularyTerm(text: "Kubernetes", alternatives: [])])
            .write(to: root.appendingPathComponent("vocabulary.json"))
        func segment(_ start: Double, _ text: String) -> MediaSegment {
            var value = MediaSegment(start: start, duration: 20, source: "App audio", text: text)
            value.speakerIndices = [0]
            return value
        }
        var document = MediaDocument(id: Self.meeting, title: "Weekly", language: "it")
        document.status = "Completed"
        document.segments = [segment(0, "Buongiorno a tutti"), segment(3_620, "parliamo del budget"), segment(3_640, "da chiudere a marzo")]
        let folder = root.appendingPathComponent("Transcripts/\(Self.meeting.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(document).write(to: folder.appendingPathComponent("document.json"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    static func entry(_ text: String, at iso: String, offset: Double = 0, tag: String? = nil,
                      uncertain: String?? = .none, correction: String? = nil) -> HistoryEntry {
        var entry = HistoryEntry(date: date(iso).addingTimeInterval(offset), text: text, durationSeconds: 3,
                                 wordCount: text.split(separator: " ").count, latencyMs: 200, appName: "Notes", language: "it", tag: tag)
        entry.correctedText = correction
        if case let .some(word) = uncertain {
            entry.uncertainSpans = word.map { word in
                let range = NSRange(text.range(of: word)!, in: text)
                return [UncertainSpan(location: range.location, length: range.length, confidence: 0.3)]
            } ?? []
        }
        return entry
    }

    func write(history: [HistoryEntry]) throws {
        try JSONEncoder().encode(history).write(to: root.appendingPathComponent("history.json"), options: .atomic)
    }

    func write(vocabulary: [VocabularyTerm]) throws {
        try JSONEncoder().encode(vocabulary).write(to: root.appendingPathComponent("vocabulary.json"), options: .atomic)
    }

    func write(settings: [String: Bool]) throws {
        try JSONEncoder().encode(settings).write(to: root.appendingPathComponent("settings.json"), options: .atomic)
    }

    func store(word: String, status: String) throws {
        let folder = root.appendingPathComponent("Agent Proposals", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let proposal = AgentVocabularyProposal(id: UUID(), created: "2026-12-01T10:00:00Z", status: status, action: "add",
                                               word: word, alternatives: [], reason: "", evidenceTranscriptIDs: [])
        try JSONEncoder().encode(proposal).write(to: folder.appendingPathComponent(proposal.id.uuidString.lowercased() + ".json"))
    }

    func decide(_ id: String, _ status: String) throws {
        let url = root.appendingPathComponent("Agent Proposals/\(id.lowercased()).json")
        var proposal = try JSONDecoder().decode(AgentVocabularyProposal.self, from: Data(contentsOf: url))
        proposal.status = status
        try JSONEncoder().encode(proposal).write(to: url)
    }

    func request(_ method: String, _ parameters: [String: Any]) throws -> [String: Any] {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": parameters]
        let response = try #require(service.handle(JSONSerialization.data(withJSONObject: message)))
        return try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
    }

    private func result(_ tool: String, _ arguments: [String: Any]) throws -> (payload: [String: Any], failed: Bool) {
        let result = try #require(try request("tools/call", ["name": tool, "arguments": arguments])["result"] as? [String: Any])
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        return (try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]), result["isError"] as? Bool == true)
    }

    func call(_ tool: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        let (payload, failed) = try result(tool, arguments)
        #expect(!failed, "\(tool): \(payload)")
        return payload
    }

    func failure(_ tool: String, _ arguments: [String: Any]) throws -> String {
        let (payload, failed) = try result(tool, arguments)
        #expect(failed, "\(tool) accepted \(arguments)")
        return payload["error"] as? String ?? ""
    }
}
