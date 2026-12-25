// VocabularyDraft.swift
// Dictari — what the user is typing in an open vocabulary row, before it is saved.

import Foundation

/// A row saves by itself when it closes, so it must know what the *user* changed: the term may
/// also have changed underneath (an import, a correction learned from History, an approved
/// proposal), and writing back stale text fields would undo that.
struct VocabularyDraft: Equatable {
    var text = ""
    /// Comma-separated, as shown in the "Heard as" field.
    var alternatives = ""
    private var savedText = ""
    private var savedAlternatives = ""

    init() {}

    init(_ term: VocabularyTerm) {
        text = term.text
        alternatives = term.alternatives.joined(separator: ", ")
        savedText = text
        savedAlternatives = alternatives
    }

    var hasChanges: Bool { text != savedText || alternatives != savedAlternatives }

    /// `term` with the user's edits. Spellings added to it since the row was opened stay.
    func applied(to term: VocabularyTerm) -> VocabularyTerm {
        var next = term
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != savedText, !word.isEmpty { next.text = word }
        if alternatives != savedAlternatives {
            let typed = Self.list(alternatives)
            let known = Set((typed + Self.list(savedAlternatives)).map(VocabularyCorrector.normalize))
            next.alternatives = typed
                + term.alternatives.filter { !known.contains(VocabularyCorrector.normalize($0)) }
        }
        return next
    }

    private static func list(_ field: String) -> [String] {
        field.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
