import Foundation
import Observation

extension AppPaths {
    static let agentProposals = support.appendingPathComponent("Agent Proposals", isDirectory: true)
}

struct AgentVocabularyProposal: Codable, Identifiable, Sendable {
    let id: UUID
    let created: String
    var status: String
    let action: String
    let word: String
    let alternatives: [String]
    let reason: String
    let evidenceTranscriptIDs: [String]
    let targetTermID: UUID?
    let idempotencyKey: UUID?
    var decided: String?

    init(id: UUID, created: String, status: String, action: String, word: String,
         alternatives: [String], reason: String, evidenceTranscriptIDs: [String],
         targetTermID: UUID? = nil, idempotencyKey: UUID? = nil, decided: String? = nil) {
        self.id = id
        self.created = created
        self.status = status
        self.action = action
        self.word = word
        self.alternatives = alternatives
        self.reason = reason
        self.evidenceTranscriptIDs = evidenceTranscriptIDs
        self.targetTermID = targetTermID
        self.idempotencyKey = idempotencyKey
        self.decided = decided
    }
}

/// What approving a proposal would really do to the vocabulary as it is now.
///
/// The page shows this and `approve` applies this, so the two cannot differ. The proposal's own
/// `word` is only the agent's claim: for a change to an existing entry the target ID decides, and
/// a wrong or manipulated agent could pair a harmless word with the ID of another one.
struct AgentProposalReview {
    /// The entry that would change or go away; for "add", the entry the word would merge into.
    let term: VocabularyTerm?
    let additions: [String]
    /// Alternatives that are left out because they would damage correct sentences or are there
    /// already, with the reason.
    let refused: [(phrase: String, issue: VocabularySuggestions.PhraseIssue)]
    /// False when the entry is gone or an update has nothing left to add.
    let canApprove: Bool
    /// The change is in the vocabulary already: an approval that was interrupted before it was recorded.
    let isApplied: Bool

    init(_ proposal: AgentVocabularyProposal, terms: [VocabularyTerm]) {
        let existing: VocabularyTerm? = if proposal.action == "add" {
            terms.first { $0.text.compare(proposal.word, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        } else {
            terms.first { $0.id == proposal.targetTermID }
        }
        term = existing
        // On a proposal nobody has approved yet, a missing entry means it cannot be applied.
        let isInterrupted = proposal.status == "applying"
        guard proposal.action != "delete" else {
            (additions, refused, canApprove, isApplied) = ([], [], existing != nil, isInterrupted && existing == nil && proposal.targetTermID != nil)
            return
        }
        let subject = existing ?? VocabularyTerm(text: proposal.word)
        var additions: [String] = []
        var refused: [(phrase: String, issue: VocabularySuggestions.PhraseIssue)] = []
        var known = 0
        var seen: Set<String> = []
        for phrase in proposal.alternatives where seen.insert(VocabularySuggestions.key(phrase)).inserted {
            switch VocabularySuggestions.refusal(of: phrase, for: subject, knownTerms: terms) {
            case nil: additions.append(phrase)
            case let issue?:
                if issue == .alreadyListed { known += 1 }
                refused.append((phrase, issue))
            }
        }
        self.additions = additions
        self.refused = refused
        canApprove = proposal.action == "add" || (existing != nil && !additions.isEmpty)
        isApplied = isInterrupted && existing != nil && additions.isEmpty && (known > 0 || proposal.action == "add")
    }
}

@MainActor
@Observable
final class AgentProposalStore {
    private(set) var proposals: [AgentVocabularyProposal] = []
    private(set) var error: String?
    private let root: URL

    init(root: URL = AppPaths.agentProposals) {
        self.root = root
        refresh()
    }

    var pending: [AgentVocabularyProposal] {
        proposals.filter { $0.status == "pending" || $0.status == "applying" }
            .sorted { ($0.created, $0.id.uuidString) > ($1.created, $1.id.uuidString) }
    }

    func refresh() {
        do {
            guard FileManager.default.fileExists(atPath: root.path) else {
                proposals = []
                error = nil
                return
            }
            proposals = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey]
            )
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard url.deletingPathExtension().lastPathComponent.first != "." else { return nil }
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= 64 * 1024 else { return nil }
                return try? JSONDecoder().decode(AgentVocabularyProposal.self, from: Data(contentsOf: url))
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func approve(_ proposal: AgentVocabularyProposal, vocabulary: VocabularyStore) async {
        do {
            let review = AgentProposalReview(proposal, terms: vocabulary.terms)
            if proposal.status == "applying", review.isApplied {
                try decide(proposal, status: "approved")
                return
            }
            guard ["add", "update", "delete"].contains(proposal.action) else { throw ProposalError.invalidAction }
            if proposal.action != "add", review.term == nil { throw ProposalError.termNotFound }
            guard review.canApprove else { return }
            try decide(proposal, status: "applying")
            switch (proposal.action, review.term) {
            case ("add", _):
                vocabulary.add(VocabularyTerm(text: proposal.word, alternatives: review.additions))
            case ("update", var term?):
                term.alternatives += review.additions
                vocabulary.update(term)
            case (_, let term?):
                vocabulary.delete(term)
            default:
                throw ProposalError.termNotFound
            }
            try await vocabulary.flushPendingSaves()
            try decide(proposal, status: "approved")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func reject(_ proposal: AgentVocabularyProposal) {
        do { try decide(proposal, status: "rejected") }
        catch { self.error = error.localizedDescription }
    }

    private func decide(_ proposal: AgentVocabularyProposal, status: String) throws {
        var updated = proposal
        updated.status = status
        updated.decided = ISO8601DateFormatter().string(from: Date())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(updated).write(
            // Python's UUID text is lowercase. Reuse that canonical filename so approval
            // replaces the pending record instead of leaving a duplicate pending copy behind.
            to: root.appendingPathComponent(proposal.id.uuidString.lowercased()).appendingPathExtension("json"),
            options: .atomic
        )
        refresh()
    }
}

private enum ProposalError: LocalizedError {
    case invalidAction, termNotFound
    var errorDescription: String? {
        switch self {
        // Shown in the app when the user applies a proposal (not sent over MCP).
        case .invalidAction:
            String(localized: "This proposal uses an unsupported action.", comment: "Error applying an AI agent's vocabulary proposal")
        case .termNotFound:
            String(localized: "The vocabulary entry no longer exists. Refresh the proposal in your agent.",
                   comment: "Error applying an AI agent's vocabulary proposal")
        }
    }
}
