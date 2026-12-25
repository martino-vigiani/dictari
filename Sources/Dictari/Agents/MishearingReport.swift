import Foundation

/// Words an agent should look at to improve the vocabulary, gathered from history on the listener
/// queue. Evidence only: nothing here decides that a word is wrong.
struct MishearingReport {
    enum Evidence: String {
        case correctedByUser = "corrected_by_user"
        case soundsLike = "sounds_like"
        case lowConfidence = "low_confidence"
    }

    struct Example {
        let id: UUID
        let text: String
    }

    struct Item {
        let heard: String
        var probably: String?
        let evidence: Evidence
        var count: Int
        /// In how many of them the model itself was unsure.
        var uncertain: Int
        var examples: [Example] = []
    }

    /// The part to show, with examples; `total` counts what was found.
    let items: [Item]
    let total: Int
    /// Dictations that carry confidence data; older ones have none.
    let scored: Int

    private struct Usage {
        var heard: String
        var count = 0
        var uncertain = 0
        var entries: [HistoryEntry] = []
        /// Dictations that contain the word, as positions in the list, scored or not.
        var holders: [Int] = []
    }

    static func make(entries: [HistoryEntry], terms: [VocabularyTerm], word: String?, minimumCount: Int, limit: Int) -> MishearingReport {
        let known = Set(terms.flatMap { [$0.text] + $0.alternatives }.map(VocabularySuggestions.key))
        let wanted = word.map(VocabularySuggestions.key)
        let usage = usage(in: entries)
        var listed = Set<String>()

        // 1. What the user fixed by hand and the vocabulary has not learned.
        var corrections: [String: Item] = [:]
        for entry in entries {
            guard let corrected = entry.correctedText, entry.displayText != entry.text else { continue }
            for change in CorrectionDiff.substitutions(original: entry.text, edited: corrected) {
                let heard = VocabularySuggestions.key(change.heard)
                guard !known.contains(heard), wanted == nil || VocabularySuggestions.key(change.written) == wanted else { continue }
                var item = corrections[heard + "\u{1F}" + change.written]
                    ?? Item(heard: change.heard, probably: change.written, evidence: .correctedByUser, count: 0, uncertain: 0)
                item.count += 1
                if isUncertain(change.heard, in: entry) { item.uncertain += 1 }
                if item.examples.count < 2 { item.examples.append(example(of: change.heard, in: entry)) }
                corrections[heard + "\u{1F}" + change.written] = item
                listed.insert(heard)
            }
        }
        let corrected = corrections.values.sorted { ($0.count, $1.heard) > ($1.count, $0.heard) }

        // 2. Phrases close in sound to a vocabulary word, or to the word asked about.
        var subjects = terms.filter(\.enabled)
        if let word {
            subjects = [terms.first { VocabularySuggestions.key($0.text) == wanted } ?? VocabularyTerm(text: word)]
        }
        // Without a limit here: the closest ones are often heard once, and would push out those
        // that keep coming back.
        let scans = (try? VocabularySuggestions.scan(terms: subjects, in: entries, knownTerms: terms, limit: .max,
                                                     historyLimit: entries.count)) ?? []
        let matches = scans.flatMap { scan in scan.suggestions.map { (scan.term.text, $0) } }
            .filter { $0.1.occurrences >= minimumCount }
            .sorted { ($0.1.score, $0.1.phrase) < ($1.1.score, $1.1.phrase) }
        var alike: [Item] = []
        for (term, suggestion) in matches where listed.insert(VocabularySuggestions.key(suggestion.phrase)).inserted {
            alike.append(Item(heard: suggestion.phrase, probably: term, evidence: .soundsLike, count: suggestion.occurrences, uncertain: 0))
        }

        // 3. Words the model keeps being unsure of and nobody has explained: usually a name it
        //    does not know. One word that is unsure once is noise, so it takes a pattern.
        var unsure: [Item] = []
        if word == nil {
            unsure = usage.words.filter { key, value in
                value.count >= minimumCount && value.uncertain * 2 >= value.count && key.count >= 3
                    && !known.contains(key) && !listed.contains(key)
                    && !CorrectionDiff.isCommon(value.heard) && value.heard.contains(where: \.isLetter)
            }.values.sorted { ($0.uncertain, $1.heard) > ($1.uncertain, $0.heard) }.map { value in
                Item(heard: value.heard, evidence: .lowConfidence, count: value.count, uncertain: value.uncertain,
                     examples: value.entries.map { example(of: value.heard, in: $0) })
            }
        }
        let shown = share(corrected: corrected, alike: alike, unsure: unsure, limit: limit).map { item in
            // Reading the dictations again for each phrase is the slow part: only for what is shown.
            guard item.evidence == .soundsLike else { return item }
            var item = item
            let first = VocabularySuggestions.key(item.heard).prefix { $0 != " " }
            for index in usage.words[String(first)]?.holders ?? [] {
                let entry = entries[index]
                guard range(of: item.heard, in: entry.text) != nil else { continue }
                if item.examples.count < 2 { item.examples.append(example(of: item.heard, in: entry)) }
                if isUncertain(item.heard, in: entry) { item.uncertain += 1 }
            }
            return item
        }
        return MishearingReport(items: shown, total: corrected.count + alike.count + unsure.count, scored: usage.scored)
    }

    /// Corrections first; the other two kinds share the rest, and one leaves the other what it does
    /// not use. A long vocabulary finds more sound-alikes than any page holds, and there is no
    /// next page: in plain order the names nobody has explained would never be seen.
    static func share(corrected: [Item], alike: [Item], unsure: [Item], limit: Int) -> [Item] {
        let first = corrected.prefix(limit)
        let room = limit - first.count
        let last = unsure.prefix(max(room / 2, room - alike.count))
        return Array(first) + alike.prefix(room - last.count) + last
    }

    /// As a word of its own: "Tari" inside "Dictari" is not an example of anything.
    static func range(of phrase: String, in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        TranscriptConfidence.findWord(phrase[...], in: text, from: start ?? text.startIndex, options: [.caseInsensitive, .diacriticInsensitive])
    }

    /// Whether the model was unsure of the phrase, or of a part of it, in this dictation.
    private static func isUncertain(_ phrase: String, in entry: HistoryEntry) -> Bool {
        guard entry.uncertainSpans?.isEmpty == false else { return false }
        let doubts = UncertainSpanRendering.ranges(in: entry.text, spans: entry.uncertainSpans)
        var cursor = entry.text.startIndex
        while let found = range(of: phrase, in: entry.text, from: cursor) {
            if doubts.contains(where: { $0.overlaps(found) }) { return true }
            cursor = found.upperBound
        }
        return false
    }

    /// How often each word occurs, and how often it was uncertain, over the scored dictations only:
    /// counting the others would make every word look confident.
    private static func usage(in entries: [HistoryEntry]) -> (words: [String: Usage], scored: Int) {
        var words: [String: Usage] = [:]
        var scored = 0
        for (index, entry) in entries.enumerated() {
            let isScored = entry.uncertainSpans != nil
            if isScored { scored += 1 }
            let ranges = UncertainSpanRendering.ranges(in: entry.text, spans: entry.uncertainSpans)
            var next = 0
            for token in entry.text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
                while next < ranges.count, ranges[next].upperBound <= token.startIndex { next += 1 }
                let isUncertain = next < ranges.count && ranges[next].lowerBound < token.endIndex
                let key = VocabularySuggestions.key(String(token))
                var value = words[key] ?? Usage(heard: String(token))
                if value.holders.last != index { value.holders.append(index) }
                if isScored { value.count += 1 }
                if isUncertain {
                    value.uncertain += 1
                    if value.entries.count < 2, value.entries.last?.id != entry.id { value.entries.append(entry) }
                }
                words[key] = value
            }
        }
        return (words, scored)
    }

    /// About 130 characters with the phrase in the middle.
    private static func example(of phrase: String, in entry: HistoryEntry) -> Example {
        Example(id: entry.id, text: excerpt(of: phrase, in: entry.text))
    }

    static func excerpt(of phrase: String, in text: String, margin: Int = 60) -> String {
        guard let match = range(of: phrase, in: text) else {
            return text.count > margin * 2 ? text.prefix(margin * 2) + "…" : text
        }
        let lower = text.index(match.lowerBound, offsetBy: -margin, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(match.upperBound, offsetBy: margin, limitedBy: text.endIndex) ?? text.endIndex
        return (lower == text.startIndex ? "" : "…") + text[lower..<upper] + (upper == text.endIndex ? "" : "…")
    }
}
