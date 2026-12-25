// DictationText.swift
// Dictari — from the corrected transcript to the text that is delivered.
//
// One function for a dictation and for the retry of a saved recording, so the same audio always
// reads the same. Pure and synchronous: it runs on the stop→inject path.

import Foundation

enum DictationText {
    /// - Parameter transcript: the engine's text after vocabulary correction.
    /// - Parameter sessionLanguage: the language this dictation used ("auto" or a code).
    static func finish(
        _ transcript: String, sessionLanguage: String, spokenLanguages: [String], spokenCommands: Bool
    ) -> String {
        // Before spoken formatting, so "Yeah." becomes "Sì." rather than being formatted as English.
        let repaired = repairingShortUtterance(
            transcript, sessionLanguage: sessionLanguage, spokenLanguages: spokenLanguages
        )
        // The engine's own blanks go first: every line break left after formatting was spoken,
        // and trimming it would drop the only thing "a capo" asked for.
        let trimmed = repaired.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spokenCommands else { return trimmed }
        return SpokenFormatting.apply(trimmed, language: sessionLanguage).trimmingCharacters(in: .whitespaces)
    }

    /// An explicit language says what the short phrase was meant to be: "Thank you." in an app set
    /// to English is English even for someone who does not list it, and in an app set to German it
    /// is "Danke." rather than the first spoken language's word.
    static func repairingShortUtterance(
        _ text: String, sessionLanguage: String, spokenLanguages: [String]
    ) -> String {
        guard !spokenLanguages.contains("en") else { return text }
        let session = SpokenLanguages.baseCode(sessionLanguage)
        if session == "en" { return text }
        let spoken = SpokenLanguages.isAuto(sessionLanguage) ? spokenLanguages : [session]
        return ShortUtteranceFix.apply(text, spoken: spoken)
    }

    /// False for a dictation that is only a spoken line break. It is still delivered, but there is
    /// nothing in it to revise, to list in History or to keep a recording for.
    static func hasWords(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    /// A revision comes back without its outer blanks: puts the spoken line breaks around it again.
    static func restoringLineBreaks(of original: String, around revised: String) -> String {
        guard hasWords(original) else { return original }
        let leading = original.prefix { $0.isWhitespace }.filter(\.isNewline)
        let trailing = original.reversed().prefix { $0.isWhitespace }.filter(\.isNewline)
        return leading + revised + String(trailing)
    }
}

enum SentenceCase {
    /// `text` with its first letter capitalised, unless the first word has its own capitals further
    /// on ("iPhone", "eBay", "macOS"): that casing is deliberate, and "IPhone" is a misspelling.
    static func capitalizingFirst(_ text: String) -> String {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }), text[first].isLowercase,
              !text[first...].dropFirst().prefix(while: { $0.isLetter || $0.isNumber })
                  .contains(where: \.isUppercase) else { return text }
        return text.replacingCharacters(in: first...first, with: text[first].uppercased())
    }
}
