// PhoneticSimilarity.swift
// Dictari — "does this saved phrase *sound* like a vocabulary term?", for history suggestions.
//
// The speech model does not misspell a name, it mishears it: "Dictari" comes back as
// "dettari", "Deepseek" as "Dipsick", "Sense Calibrator" as "Asense calibrator". Letter edit
// distance sees three or four unrelated letters there; a listener hears one small slip. This
// layer reads a folded spelling as sounds (the `.extended` rules of the shared `SoundClasses`
// table) and compares two sound sequences with an edit distance in which related sounds are
// cheap to swap and vowels are cheap to change.
//
// Scope, deliberately narrow: only `VocabularySuggestions` uses this, when the user asks
// Vocabulary for suggestions (a utility task off the main actor). It never runs on the
// dictation path and never rewrites text — the scan only *proposes* spellings that really
// occur in history, and the user approves each one. The dictation-time loose pass keeps its
// stricter `.base` classes and one-edit rule, because there a false positive silently
// rewrites a correct word; here it costs one "Dismiss".

import Foundation

enum PhoneticSimilarity {

    /// Normalised distance at or below which two sequences "sound alike" for the scan.
    /// Calibrated on real mishearings from Dictari history (`PhoneticVocabularyScanTests`,
    /// which prints every score): the loosest true one, "savagene" for "Subagent", scores
    /// 0.254; the closest ordinary-word traps score 0.29 ("martedì" / Martino), 0.32 ("code" /
    /// Codex) and 0.33 ("the code" / Claude Code). Short phrases get a stricter bar on top
    /// (`VocabularySuggestions.soundThreshold`).
    static let acceptThreshold = 0.28

    /// Stricter bar used when the first sound differs ("Asense" / "Sense", "Science" /
    /// "Sense"). Names are heard most reliably at their onset, so a different onset needs
    /// the rest of the phrase to be nearly identical.
    static let differentOnsetThreshold = 0.15

    // MARK: - Encoding

    /// Sound sequence of a folded (lowercase, accent-free) phrase. Spaces and hyphens are not
    /// sounds, so "sub agent" and "subagent" encode alike. Runs of the same sound collapse,
    /// because doubling is spelling ("dettari" / "detari"), not sound.
    static func encode(_ normalized: String) -> [Character] {
        let compact = String(normalized.filter { !$0.isWhitespace && $0 != "-" })
        var out: [Character] = []
        for symbol in SoundClasses.sounds(compact, rules: .extended) where out.last != symbol {
            out.append(symbol)
        }
        return out
    }

    // MARK: - Distance

    /// An encoded word ready to be compared: every sound as its row in the cost table.
    ///
    /// A history scan makes millions of comparisons. With the costs in a dictionary keyed by pairs
    /// of characters it took tens of seconds on a large history; table lookups on
    /// small integers give the same numbers.
    struct Sounds: Equatable, Sendable {
        /// The symbol itself, so that two sounds outside the table are equal only to themselves.
        fileprivate let symbols: [UInt32]
        fileprivate let rows: [UInt8]
        let weight: Double

        init(_ sounds: [Character]) {
            symbols = sounds.map(CostTable.symbol)
            rows = symbols.map(CostTable.row)
            weight = rows.reduce(0) { $0 + CostTable.shared.indel[Int($1)] } / 0.8
        }

        init(encoding normalized: String) { self.init(PhoneticSimilarity.encode(normalized)) }
    }

    /// Weighted edit distance between two sound sequences.
    ///
    /// Costs, and why:
    /// - vowel inserted/deleted 0.4, vowel swapped 0.3: unstressed vowels are what the model
    ///   gets wrong most ("dictare", "sabagent") and what carries least identity;
    /// - consonant inserted/deleted 0.8: a missing consonant is a real slip ("di Tari"), but
    ///   one a listener still recovers from;
    /// - consonant swapped within a sound family (`pairCost`) 0.25–0.5, otherwise 1.0;
    /// - vowel ↔ consonant 1.0, except the glides i/j and u/v.
    static func distance(_ a: Sounds, _ b: Sounds, limit: Double = .infinity) -> Double {
        if a.symbols == b.symbols { return 0 }
        let table = CostTable.shared
        let count = b.symbols.count
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: 2 * (count + 1)) { cells in
            var previous = 0, current = count + 1
            cells[0] = 0
            for j in 0..<count { cells[j + 1] = cells[j] + table.indel[Int(b.rows[j])] }
            for i in a.symbols.indices {
                let symbol = a.symbols[i], row = Int(a.rows[i])
                let removal = table.indel[row]
                cells[current] = cells[previous] + removal
                var best = cells[current]
                for j in 0..<count {
                    let other = Int(b.rows[j])
                    let swapped = symbol == b.symbols[j] ? 0 : table.substitution[row * CostTable.size + other]
                    let cost = min(cells[previous + j + 1] + removal,
                                   cells[current + j] + table.indel[other],
                                   cells[previous + j] + swapped)
                    cells[current + j + 1] = cost
                    best = min(best, cost)
                }
                // Costs only grow from one row to the next, so the answer is already too far.
                if best > limit { return .infinity }
                swap(&previous, &current)
            }
            return cells[previous + count]
        }
    }

    static func distance(_ a: [Character], _ b: [Character]) -> Double { distance(Sounds(a), Sounds(b)) }

    /// Distance divided by the heavier side's weight: 0 is identical, about 0.1 is "vowel
    /// noise", about 0.25 is "one consonant slip plus vowel noise", above 0.4 is another word.
    /// Above `limit` the exact value does not matter to the caller and is reported as infinity.
    static func normalizedDistance(_ a: Sounds, _ b: Sounds, limit: Double = .infinity) -> Double {
        let denominator = max(a.weight, b.weight)
        guard denominator > 0 else { return a == b ? 0 : 1 }
        // The hair of slack keeps rounding from turning "exactly at the limit" into "beyond it".
        return distance(a, b, limit: limit * denominator + 1e-9) / denominator
    }

    static func normalizedDistance(_ a: [Character], _ b: [Character]) -> Double {
        normalizedDistance(Sounds(a), Sounds(b))
    }

    /// Whether two onsets are the same sound or the same family (`k`/`g`, `s`/`ʃ`), which the
    /// scan treats as "same first sound". Vowel onsets all count as one.
    static func sameOnset(_ a: Sounds, _ b: Sounds) -> Bool {
        guard let x = a.symbols.first, let y = b.symbols.first else { return false }
        if x == y { return true }
        return CostTable.shared.substitution[Int(a.rows[0]) * CostTable.size + Int(b.rows[0])] <= 0.35
    }

    // MARK: - Cost table

    /// Sound families: voicing pairs, sibilants, nasals, liquids, and the letters the three
    /// languages read differently (soft c as s or tʃ, soft g as g or dʒ, th as t, d or f).
    /// Kept here, not in `SoundClasses`, because only the scan grades similarity; the
    /// corrector's loose pass matches classes exactly.
    private struct CostTable: Sendable {
        private static let vowels = "aeiou"
        /// Every sound that has a cost of its own; row 0 stands for all the others.
        private static let known: [Character] = Array("aeioujpbtdkgfvszçʤʃθmnɲlʎr")
        static let size = known.count + 1
        static let shared = CostTable()

        let indel: [Double]
        let substitution: [Double]

        private static let rowOfSymbol: [UInt32: UInt8] = Dictionary(
            uniqueKeysWithValues: known.enumerated().map { (symbol($1), UInt8($0 + 1)) })

        static func symbol(_ sound: Character) -> UInt32 {
            // Precomposed, so that "ç" is one scalar however it was written. The rare character
            // that still needs several gets a value outside Unicode.
            let scalars = String(sound).precomposedStringWithCanonicalMapping.unicodeScalars
            if scalars.count == 1, let only = scalars.first { return only.value }
            return scalars.reduce(UInt32(0x811C_9DC5)) { ($0 ^ $1.value) &* 0x0100_0193 } | 0x8000_0000
        }

        static func row(_ symbol: UInt32) -> UInt8 { rowOfSymbol[symbol] ?? 0 }

        private init() {
            var indel = [Double](repeating: 0.8, count: Self.size)
            var substitution = [Double](repeating: 1, count: Self.size * Self.size)
            func set(_ a: Character, _ b: Character, _ cost: Double) {
                let x = Int(Self.row(Self.symbol(a))), y = Int(Self.row(Self.symbol(b)))
                substitution[x * Self.size + y] = cost
                substitution[y * Self.size + x] = cost
            }
            for (a, b, cost) in Self.pairs { set(a, b, cost) }
            for a in Self.vowels {
                indel[Int(Self.row(Self.symbol(a)))] = 0.4
                for b in Self.vowels { set(a, b, 0.3) }
            }
            indel[Int(Self.row(Self.symbol("j")))] = 0.5
            self.indel = indel
            self.substitution = substitution
        }

        private static let pairs: [(Character, Character, Double)] = [
            // voicing
            ("p", "b", 0.3), ("t", "d", 0.3), ("k", "g", 0.35), ("f", "v", 0.3), ("s", "z", 0.3),
            ("ç", "ʤ", 0.3),
            // sibilants and affricates
            ("s", "ʃ", 0.3), ("s", "ç", 0.35), ("ʃ", "ç", 0.3), ("z", "ç", 0.4), ("z", "ʃ", 0.4),
            ("z", "ʤ", 0.4), ("ʃ", "ʤ", 0.45),
            // soft/hard readings of c and g
            ("k", "ç", 0.5), ("g", "ʤ", 0.5), ("j", "ʤ", 0.4),
            // th
            ("θ", "t", 0.25), ("θ", "d", 0.3), ("θ", "f", 0.4), ("θ", "s", 0.4),
            // labials: b/v merge in fast Italian and Spanish-accented speech ("savagene")
            ("b", "v", 0.35), ("p", "f", 0.5), ("v", "u", 0.5),
            // nasals and liquids
            ("m", "n", 0.35), ("n", "ɲ", 0.3), ("l", "ʎ", 0.3), ("ʎ", "j", 0.4), ("l", "r", 0.5),
            // glide
            ("j", "i", 0.3),
        ]
    }
}
