import Foundation
import NaturalLanguage

/// Deterministic spoken punctuation and formatting commands ("virgola", "a capo", "new
/// paragraph", "Klammer auf", …) plus removal of standalone hesitation fillers.
///
/// Pure and synchronous on purpose: it runs on the stop→inject path, so it must stay far
/// below the latency budget (a single linear pass over a token array, no regex, no model).
///
/// Design choices worth knowing before changing it:
/// - Text that is not part of a command or filler is copied through verbatim, token by token,
///   so the function never rewrites spacing, casing or punctuation it was not asked to touch.
/// - Commands that are also ordinary nouns ("punto", "virgola", "due punti", "period", "colon",
///   "Punkt", "Komma") only fire when they stand alone between pauses (punctuation, newline,
///   start of text, another command) or close the dictation. "il punto è che" and "the period
///   of time" stay prose.
/// - Any command preceded by an article/determiner ("il punto", "a comma", "der Punkt",
///   "i due punti") is treated as prose: a spoken command is never introduced by an article.
/// - An adjective can sit between the two ("un buon punto", "the Victorian period"). "Article
///   plus any word" would swallow the commonest command of all ("ho parlato con il cliente
///   punto"), so the adjectives are listed per command, and count only right after an article or
///   at the start of a sentence: "il mese prossimo punto" still ends the sentence.
/// - Some of those words also end a sentence of their own ("ecco cosa abbiamo", "la seconda"):
///   see `loneWords` and `replies`.
/// - The ASR model often surrounds a spoken command with its own pause punctuation
///   ("Ciao, virgola, come stai"); that punctuation is dropped so the command wins and no
///   ",," or ". ." appears. Punctuation emitted by an earlier command is never stripped.
/// - "auto" is the setting most people use, so it must not mean "no punctuation commands".
///   The transcript's own language is recognised on-device (`NLLanguageRecognizer`, well
///   under a millisecond, and only when the text contains a possible command) and that
///   language's full rules apply. Only when the text is too short or mixed to tell does it
///   fall back to the commands that are safe in every language: multi-word phrases and a few
///   words that exist in no other supported language ("acapo", "newline").
/// - Words of a phrase may be joined by a hyphen as well as a space: the model writes
///   "a-capo" and "point-virgule" as often as "a capo".
enum SpokenFormatting {
    static func apply(_ text: String, language: String) -> String {
        guard !text.isEmpty else { return text }
        let tokens = tokenize(text)
        var rules = Rules.for(language)
        if Rules.isAuto(language) {
            // Pay for language recognition only when some language could have a command here.
            guard hasTrigger(tokens, Rules.everything) else { return text }
            if let detected = detectedLanguage(of: text) { rules = Rules.for(detected) }
        }
        // Fast path: nothing that could trigger a rewrite → return the input untouched.
        guard hasTrigger(tokens, rules) else { return text }
        var renderer = Renderer(tokens: tokens, rules: rules)
        return renderer.run()
    }

    private static func hasTrigger(_ tokens: [Token], _ rules: Rules) -> Bool {
        tokens.contains { token in
            token.kind == .word
                && (rules.byFirstWord[token.key] != nil || fillers.contains(token.text.lowercased()))
        }
    }

    /// The transcript's language among the ones that have commands, or nil when the text does
    /// not say clearly enough (a few words, or a real mix) — then only the safe subset applies.
    static func detectedLanguage(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [
            .italian, .english, .german, .spanish, .french, .portuguese, .russian, .ukrainian,
        ]
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.7 else { return nil }
        return language.rawValue
    }

    // MARK: - Tokens

    fileprivate enum Kind: Equatable { case word, space, punct }

    fileprivate struct Token {
        let kind: Kind
        let text: String
        /// Case- and diacritic-folded text for words; raw text otherwise.
        let key: String
        let hasNewline: Bool
    }

    fileprivate static func fold(_ s: String) -> String {
        // The model writes both apostrophes ("d'interrogation" / "d’interrogation").
        s.replacingOccurrences(of: "’", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(text.count / 3)
        var current = ""
        var currentKind: Kind?

        func flush() {
            guard let kind = currentKind, !current.isEmpty else { return }
            tokens.append(Token(
                kind: kind,
                text: current,
                key: kind == .word ? fold(current) : current,
                hasNewline: kind == .space && current.contains(where: \.isNewline)
            ))
            current = ""
            currentKind = nil
        }

        for ch in text {
            let kind: Kind
            if ch.isWhitespace {
                kind = .space
            } else if ch.isLetter || ch.isNumber {
                kind = .word
            } else if (ch == "'" || ch == "’") && currentKind == .word {
                // Apostrophes stay inside words ("l'altro", "don't"), but not as leading quotes.
                kind = .word
            } else {
                kind = .punct
            }
            if kind == .punct {
                flush()
                let s = String(ch)
                tokens.append(Token(kind: .punct, text: s, key: s, hasNewline: false))
                continue
            }
            if kind != currentKind { flush(); currentKind = kind }
            current.append(ch)
        }
        flush()
        return tokens
    }

    // MARK: - Commands

    fileprivate enum Action: Sendable {
        case newline(Int)
        case mark(Character, terminal: Bool)
        case open(Character)
        case close(Character)
        /// German "Anführungszeichen": opens if no command-opened quote is pending, else closes.
        case toggleQuote
    }

    fileprivate enum Lang: Sendable { case it, en, de, es, fr, pt, ru, uk }

    fileprivate struct Command: Sendable {
        let words: [String]
        let actions: [Action]
        let ambiguous: Bool
        /// Safe to apply when the language is unknown: a single word that is a command in its
        /// language and means nothing in the others ("acapo", "newline").
        let autoSafe: Bool
        /// "3 virgola 5" is a decimal read aloud, not a comma: prose between two numbers.
        let notBetweenNumbers: Bool
        let lang: Lang
        /// Preceding words that turn the phrase into prose (beyond the language determiners).
        let blockedAfter: Set<String>
        /// Two-word endings of a sentence that lift `blockedAfter`: "come va | a capo".
        let allowedAfter: Set<String>
        /// Adjectives that turn the phrase into prose when a word of `leads` comes before them.
        let modifiers: Set<String>
        let leads: Set<String>
        /// Words of the two lists above that also end a sentence of their own. After them a mark is
        /// spoken when a line break follows it ("ecco cosa abbiamo due punti a capo"), and a line
        /// break is, unless one of `complements` follows ("la tua nuova riga di codice").
        let loneWords: Set<String>
        let complements: Set<String>
        /// Adjectives that are a whole answer: "Vero punto" ends it, "Prossimo punto" is a heading.
        let replies: Set<String>
        /// Following words that turn the phrase into prose ("a capo del progetto").
        let blockedBefore: Set<String>
        /// "À la ligne 42" names a line instead of starting one.
        let namesALine: Bool
    }

    /// Spelled-out digits, folded, so "zero virgola cinque" and "Null Komma fünf" stay decimals.
    fileprivate static let digitWords: Set<String> = Set([
        "zero", "uno", "due", "tre", "quattro", "cinque", "sei", "sette", "otto", "nove", "dieci",
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "null", "eins", "zwei", "drei", "vier", "fünf", "sechs", "sieben", "acht", "neun", "zehn",
        "cero", "dos", "tres", "cuatro", "cinco", "seis", "siete", "ocho", "nueve", "diez",
        "zéro", "un", "deux", "trois", "quatre", "cinq", "six", "sept", "huit", "neuf", "dix",
        "um", "dois", "três", "quatro", "cinco", "sete", "oito", "dez",
        "ноль", "один", "два", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять", "десять",
        "нуль", "чотири", "п'ять", "шість", "сім", "вісім", "дев'ять",
    ].map(fold))

    /// Eleven to a hundred, per language: "once" is eleven in Spanish and an everyday word in
    /// English. Thousands are left out ("grazie mille virgola due cose"). Italian, German and
    /// Spanish write 21–99 as one word, so those are spelled out as whole words: "venti" is also
    /// the start of "ventilatore".
    fileprivate static let largeNumberWords: [Lang: Set<String>] = {
        var words: [Lang: [String]] = [
            .it: ["undici", "dodici", "tredici", "quattordici", "quindici", "sedici", "diciassette",
                  "diciotto", "diciannove", "cento"],
            .en: ["eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                  "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
                  "eighty", "ninety", "hundred"],
            .de: ["elf", "zwölf", "dreizehn", "vierzehn", "fünfzehn", "sechzehn", "siebzehn",
                  "achtzehn", "neunzehn", "hundert"],
            .es: ["once", "doce", "trece", "catorce", "quince", "dieciséis", "diecisiete", "dieciocho",
                  "diecinueve", "veinte", "treinta", "cuarenta", "cincuenta", "sesenta", "setenta",
                  "ochenta", "noventa", "cien", "ciento"],
            .fr: ["onze", "douze", "treize", "quatorze", "quinze", "seize", "vingt", "vingts", "trente",
                  "quarante", "cinquante", "soixante", "cent"],
            .pt: ["onze", "doze", "treze", "catorze", "quinze", "dezesseis", "dezasseis", "dezessete",
                  "dezassete", "dezoito", "dezenove", "dezanove", "vinte", "trinta", "quarenta",
                  "cinquenta", "sessenta", "setenta", "oitenta", "noventa", "cem", "cento"],
            .ru: ["одиннадцать", "двенадцать", "тринадцать", "четырнадцать", "пятнадцать",
                  "шестнадцать", "семнадцать", "восемнадцать", "девятнадцать", "двадцать", "тридцать",
                  "сорок", "пятьдесят", "шестьдесят", "семьдесят", "восемьдесят", "девяносто", "сто"],
            .uk: ["одинадцять", "дванадцять", "тринадцять", "чотирнадцять", "п'ятнадцять",
                  "шістнадцять", "сімнадцять", "вісімнадцять", "дев'ятнадцять", "двадцять", "тридцять",
                  "сорок", "п'ятдесят", "шістдесят", "сімдесят", "вісімдесят", "дев'яносто", "сто"],
        ]
        for tens in ["venti", "trenta", "quaranta", "cinquanta", "sessanta", "settanta", "ottanta", "novanta"] {
            words[.it, default: []] += ["", "due", "tre", "quattro", "cinque", "sei", "sette", "nove"].map { tens + $0 }
                + ["uno", "otto"].map { tens.dropLast() + $0 }
        }
        for tens in ["zwanzig", "dreißig", "vierzig", "fünfzig", "sechzig", "siebzig", "achtzig", "neunzig"] {
            words[.de, default: []] += [tens]
                + ["ein", "zwei", "drei", "vier", "fünf", "sechs", "sieben", "acht", "neun"].map { $0 + "und" + tens }
        }
        words[.es, default: []] += ["uno", "dos", "trés", "cuatro", "cinco", "séis", "siete", "ocho", "nueve"]
            .map { "veinti" + $0 }
        return words.mapValues { Set($0.map(fold)) }
    }()

    /// Numbers that are also a verb or an article: "siamo in venti virgola sei pronto". After
    /// eleven and up they count as decimals only where the amount ends.
    fileprivate static let numberHomographs: Set<String> = ["sei", "un", "uno", "um", "one"]
    fileprivate static let amountWords: Set<String> = ["euro", "euros", "per", "percento", "por", "pour"]

    /// The ordinals that are also a length of time: "wait a second comma", "tra un secondo punto".
    fileprivate static let seconds: [Lang: String] = [.it: "secondo", .en: "second", .es: "segundo", .pt: "segundo"]
    fileprivate static let indefiniteArticles: Set<String> = ["a", "un", "um", "num"]

    fileprivate static let pause: Set<Character> = [",", ".", ";", ":", "?", "!", "…"]
    fileprivate static let fillers: Set<String> = ["ehm", "ehmm", "uhm", "umm", "äh", "ähm"]

    private static let determiners: [Lang: Set<String>] = [
        .it: [
            "il", "lo", "la", "i", "gli", "le", "un", "uno", "una", "del", "dello", "della", "dei",
            "degli", "delle", "al", "allo", "alla", "ai", "agli", "alle", "nel", "nello", "nella",
            "nei", "negli", "nelle", "sul", "sullo", "sulla", "sui", "sugli", "sulle", "col",
            "dal", "dallo", "dalla", "dagli", "dalle",
            "questo", "questa", "questi", "queste", "quel", "quello", "quella", "quei", "quegli",
            "quelle", "ogni", "che", "quale", "quali", "qualche", "nessun", "nessuno",
            "buon", "mio", "tuo", "suo", "nostro", "vostro", "loro", "stesso",
        ],
        .en: [
            "the", "a", "an", "this", "that", "these", "those", "each", "every", "any", "no",
            "my", "your", "his", "her", "its", "our", "their", "same", "of", "whole",
        ],
        .de: [
            "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer",
            "eines", "kein", "keine", "keinen", "keinem", "dieser", "diese", "diesen", "diesem",
            "jeder", "jeden", "jedem", "welcher", "welchen", "zum", "am", "im", "vom", "beim",
        ],
        .es: [
            "el", "la", "los", "las", "un", "una", "unos", "unas", "del", "al", "este", "esta",
            "estos", "estas", "ese", "esa", "esos", "esas", "aquel", "aquella", "cada", "mi",
            "tu", "su", "nuestro", "nuestra", "vuestro", "que", "cual", "ningun", "ninguna", "en",
        ],
        .fr: [
            "le", "la", "les", "l", "un", "une", "des", "du", "au", "aux", "ce", "cet", "cette",
            "ces", "mon", "ma", "ton", "ta", "son", "sa", "notre", "votre", "leur", "chaque",
            "quel", "quelle", "aucun", "aucune", "premier", "dernier",
        ],
        .pt: [
            "o", "a", "à", "os", "as", "um", "uma", "uns", "umas", "do", "da", "dos", "das", "no",
            "na", "nos", "nas", "ao", "aos", "este", "esta", "esse", "essa", "aquele", "aquela",
            "cada", "meu", "minha", "seu", "sua", "nosso", "nossa", "que", "qual", "nenhum",
        ],
        // Russian and Ukrainian have no articles; the demonstratives cover "эта точка".
        .ru: ["эта", "эту", "этой", "та", "ту", "каждая", "каждую", "одна", "одну", "эти", "та"],
        .uk: ["ця", "цю", "цієї", "та", "ту", "кожна", "кожну", "одна", "одну", "ці"],
    ]

    private static func cmd(
        _ phrase: String, _ lang: Lang, _ actions: [Action], ambiguous: Bool = false,
        autoSafe: Bool = false, notBetweenNumbers: Bool = false,
        blockedAfter: Set<String> = [], allowedAfter: Set<String> = [],
        modifiers: Set<String> = [], leads: Set<String>? = nil, extraLeads: Set<String> = [],
        loneWords: Set<String> = [], complements: Set<String> = [], replies: Set<String> = [],
        blockedBefore: Set<String> = [], namesALine: Bool = false, articles: Bool = true
    ) -> Command {
        let determiners = determiners[lang] ?? []
        return Command(
            words: phrase.split(separator: " ").map { fold(String($0)) },
            actions: actions, ambiguous: ambiguous, autoSafe: autoSafe,
            notBetweenNumbers: notBetweenNumbers, lang: lang,
            // One-letter words keep their accent: "è" and "e", "à" and "a" are different words.
            blockedAfter: Set(blockedAfter.map { $0.count == 1 ? $0 : fold($0) })
                .union(articles ? determiners : []),
            allowedAfter: Set(allowedAfter.map(fold)),
            modifiers: Set(modifiers.map(fold)),
            // Read only next to `modifiers`: most commands have none, and folding every article for
            // each of them would be paid inside the first dictation.
            leads: modifiers.isEmpty ? [] : Set((leads ?? determiners.union(extraLeads)).map(fold)),
            loneWords: Set(loneWords.map(fold)),
            complements: Set(complements.map(fold)),
            replies: Set(replies.map(fold)),
            blockedBefore: Set(blockedBefore.map(fold)),
            namesALine: namesALine
        )
    }

    private static let italian: [Command] = {
        let di: Set<String> = ["di", "del", "dell", "dello", "della", "dei", "degli", "delle"]
        // "Chi è a capo?", "il testo va a capo da solo", "vai sempre a capo". "Come va" and
        // "se ti va" end a sentence of their own, so the command after them stays one.
        let capo: Set<String> = ["è", "va"]
        let comeVa: Set<String> = ["come va", "ti va", "vi va", "gli va", "le va", "ci va"]
        let vai: Set<String> = ["vai", "va", "vado", "vada", "vanno", "andare", "andate", "andiamo", "è"]
        // Feminine: "la nostra nuova linea", but "a casa mia nuova riga" is the command.
        let femminili: Set<String> = [
            "mia", "tua", "sua", "nostra", "vostra", "stessa", "prima", "seconda", "terza", "ultima",
            "altra", "intera", "bella",
        ]
        let avere: Set<String> = ["ho", "hai", "ha", "abbiamo", "avete", "hanno"]
        let elisi: Set<String> = ["l", "un", "all", "dall", "dell", "nell", "sull", "quell"]
        return [
            // "a capo" opens with a preposition, so an article before it ("uno a capo") says nothing.
            cmd("a capo", .it, [.newline(1)], blockedAfter: capo, allowedAfter: comeVa,
                modifiers: ["sempre"], leads: vai, blockedBefore: di, articles: false),
            // The model also writes it as one word ("acapo", "accapo", "Accapo").
            cmd("acapo", .it, [.newline(1)], autoSafe: true, blockedAfter: capo, allowedAfter: comeVa,
                modifiers: ["sempre"], leads: vai, blockedBefore: di, articles: false),
            cmd("accapo", .it, [.newline(1)], autoSafe: true, blockedAfter: capo, allowedAfter: comeVa,
                modifiers: ["sempre"], leads: vai, blockedBefore: di, articles: false),
            cmd("vai a capo", .it, [.newline(1)], articles: false),
            cmd("vai acapo", .it, [.newline(1)], articles: false),
            cmd("vai accapo", .it, [.newline(1)], articles: false),
            cmd("nuova riga", .it, [.newline(1)], modifiers: femminili, extraLeads: elisi,
                loneWords: femminili, complements: di),
            // A product line needs no "di": "la nostra nuova linea esce domani".
            cmd("nuova linea", .it, [.newline(1)], modifiers: [
                "mia", "tua", "sua", "nostra", "vostra", "intera", "bella",
            ], extraLeads: elisi, blockedBefore: di),
            cmd("punto a capo", .it, [.mark(".", terminal: true), .newline(1)]),
            cmd("punto acapo", .it, [.mark(".", terminal: true), .newline(1)]),
            cmd("punto accapo", .it, [.mark(".", terminal: true), .newline(1)]),
            cmd("punto e a capo", .it, [.mark(".", terminal: true), .newline(1)]),
            cmd("nuovo paragrafo", .it, [.newline(2)]),
            cmd("nuovo capoverso", .it, [.newline(2)]),
            // Not ambiguous: a comma is almost never a noun in dictation, the article rule catches
            // "la virgola", and the model seldom brackets the command with pauses for us.
            cmd("virgola", .it, [.mark(",", terminal: false)], notBetweenNumbers: true),
            cmd("punto e virgola", .it, [.mark(";", terminal: false)]),
            // "ho due punti da discutere" is everyday prose: treat the phrase like a lone noun.
            cmd("due punti", .it, [.mark(":", terminal: false)], ambiguous: true, blockedAfter: avere.union([
                "a", "con", "da", "di", "fra", "in", "per", "su", "tra", "altri", "primi", "ultimi",
                "prossimi", "solo", "soli", "mancano", "restano", "vale",
            ]), loneWords: avere),
            cmd("punto interrogativo", .it, [.mark("?", terminal: true)]),
            cmd("punto esclamativo", .it, [.mark("!", terminal: true)]),
            // "Messo a punto", "alle 8 in punto", "e punto", "punto per punto".
            cmd("punto", .it, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: [
                "a", "in", "e", "per", "bel", "gran", "qualsiasi", "qualunque",
            ], modifiers: [
                "altro", "primo", "secondo", "terzo", "quarto", "quinto", "prossimo", "ultimo",
                "ottimo", "nuovo", "solo", "unico", "mezzo", "miglior", "singolo", "vero", "grande",
                "medesimo", "ennesimo", "importante", "preciso", "certo",
            ], leads: elisi.union([
                // Without "uno", "quello" and the like, which no Italian puts before "punto":
                // "comprane uno nuovo punto" is the command.
                "il", "del", "al", "nel", "sul", "dal", "col", "questo", "quel", "ogni", "che", "quale",
                "qualche", "nessun", "buon", "mio", "tuo", "suo", "nostro", "vostro", "loro", "stesso",
            ]), replies: ["vero", "certo", "ottimo", "grande", "importante", "preciso"]),
            cmd("apri parentesi", .it, [.open("(")]),
            cmd("aperta parentesi", .it, [.open("(")]),
            cmd("chiudi parentesi", .it, [.close(")")]),
            cmd("chiusa parentesi", .it, [.close(")")]),
            cmd("apri virgolette", .it, [.open("\"")]),
            cmd("aperte virgolette", .it, [.open("\"")]),
            cmd("chiudi virgolette", .it, [.close("\"")]),
            cmd("chiuse virgolette", .it, [.close("\"")]),
        ]
    }()

    /// "Second comma we test it", "Extra comma we have a demo".
    private static let englishOpeners: Set<String> = ["extra", "second", "single"]

    private static let english: [Command] = [
        cmd("new line", .en, [.newline(1)], blockedAfter: ["another", "brand"], blockedBefore: ["of"]),
        cmd("newline", .en, [.newline(1)], autoSafe: true, blockedAfter: ["another", "trailing"],
            modifiers: ["extra", "final", "leading", "missing", "single"], blockedBefore: ["of"]),
        cmd("next line", .en, [.newline(1)], blockedBefore: ["of"]),
        cmd("new paragraph", .en, [.newline(2)], blockedAfter: ["another", "brand"]),
        // "A missing comma" is prose, "tell me what's missing comma" is the command.
        cmd("comma", .en, [.mark(",", terminal: false)], notBetweenNumbers: true,
            blockedAfter: ["another", "trailing"], modifiers: [
                "extra", "leading", "missing", "oxford", "second", "serial", "single", "stray",
            ], replies: englishOpeners, blockedBefore: ["delimited", "separated", "splice", "splices"]),
        cmd("semicolon", .en, [.mark(";", terminal: false)], blockedAfter: ["another", "trailing"],
            modifiers: ["extra", "leading", "missing", "second", "single", "stray"], replies: englishOpeners,
            blockedBefore: ["delimited", "separated"]),
        cmd("semi colon", .en, [.mark(";", terminal: false)], blockedAfter: ["another", "trailing"],
            modifiers: ["extra", "leading", "missing", "second", "single", "stray"], replies: englishOpeners),
        cmd("colon", .en, [.mark(":", terminal: false)], ambiguous: true, blockedAfter: ["another", "trailing"],
            modifiers: [
                "extra", "leading", "missing", "second", "single", "stray", "ascending", "descending",
                "sigmoid", "transverse",
            ], replies: englishOpeners),
        cmd("question mark", .en, [.mark("?", terminal: true)]),
        cmd("exclamation mark", .en, [.mark("!", terminal: true)]),
        cmd("exclamation point", .en, [.mark("!", terminal: true)]),
        cmd("full stop", .en, [.mark(".", terminal: true)]),
        // "period" closes plenty of ordinary sentences ("a long period"): block common modifiers.
        cmd("period", .en, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: [
            "long", "short", "trial", "grace", "time", "waiting", "transition", "cooling",
            "notice", "reporting", "billing", "study", "rest", "initial", "final", "given",
            "certain", "extended", "limited", "holiday", "historical", "early", "late", "another",
        ], modifiers: [
            "first", "second", "third", "last", "next", "previous", "current", "entire", "brief",
            "difficult", "busy", "quiet", "specific", "particular", "single", "classical", "colonial",
            "edwardian", "medieval", "modern", "postwar", "renaissance", "romantic", "victorian",
            "accounting", "fiscal", "incubation", "probation", "probationary", "recovery", "retention",
            "school", "warranty",
        ], replies: ["first", "second", "third", "last", "next", "busy", "quiet", "difficult"]),
        cmd("open parenthesis", .en, [.open("(")]),
        cmd("close parenthesis", .en, [.close(")")]),
        cmd("open quote", .en, [.open("\"")]),
        cmd("open quotes", .en, [.open("\"")]),
        cmd("close quote", .en, [.close("\"")]),
        cmd("close quotes", .en, [.close("\"")]),
        cmd("end quote", .en, [.close("\"")]),
    ]

    /// Bare "sein" and "ihr" are missing on purpose, here and under "punkt": they end ordinary
    /// sentences ("das muss so sein").
    private static let germanFeminine: Set<String> = [
        "meine", "meiner", "deine", "deiner", "seine", "seiner", "ihre", "ihrer", "unsere", "unserer",
        "eure", "eurer", "jede",
    ]

    private static let german: [Command] = [
        cmd("neue zeile", .de, [.newline(1)], blockedAfter: germanFeminine, modifiers: ["erste", "ganz", "völlig"]),
        cmd("nächste zeile", .de, [.newline(1)], blockedAfter: germanFeminine),
        cmd("neuer absatz", .de, [.newline(2)], blockedAfter: ["mein", "dein", "unser", "euer"], modifiers: ["ganz"]),
        cmd("komma", .de, [.mark(",", terminal: false)], notBetweenNumbers: true),
        cmd("semikolon", .de, [.mark(";", terminal: false)]),
        cmd("doppelpunkt", .de, [.mark(":", terminal: false)]),
        cmd("fragezeichen", .de, [.mark("?", terminal: true)]),
        cmd("ausrufezeichen", .de, [.mark("!", terminal: true)]),
        // Masculine articles only: "der letzte Punkt" is the noun, "das ist die letzte Punkt" ends
        // a sentence.
        cmd("punkt", .de, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: [
            "mein", "meinen", "meinem", "dein", "deinen", "deinem", "seinen", "seinem", "ihren",
            "ihrem", "unser", "unseren", "unserem", "euer", "euren", "eurem",
        ], modifiers: [
            "guter", "guten", "nächster", "nächste", "nächsten", "letzter", "letzte", "letzten",
            "erster", "erste", "ersten", "zweiter", "zweite", "zweiten", "dritter", "dritte", "dritten",
            "anderer", "andere", "anderen", "weiterer", "weiteren", "neuer", "neue", "neuen",
            "großer", "großen", "wichtiger", "wichtige", "wichtigen", "wichtigster", "wichtigste",
            "wichtigsten", "einziger", "einzige", "einzigen", "wunder", "wunde", "wunden",
            "springende", "springenden", "entscheidende", "entscheidenden",
        ], leads: [
            "der", "den", "dem", "des", "ein", "einen", "einem", "eines", "kein", "keinen", "keinem",
            "dieser", "diesen", "diesem", "jeder", "jeden", "jedem", "welcher", "welchen", "zum", "am",
            "im", "vom", "beim", "mein", "meinen", "meinem", "dein", "deinen", "deinem", "unser",
            "unseren", "unserem",
        ], loneWords: [
            // "Das Meeting ist am ersten Punkt neue Zeile".
            "nächste", "nächsten", "letzte", "letzten", "erste", "ersten", "zweite", "zweiten",
            "dritte", "dritten", "andere", "anderen", "neue", "neuen", "wichtigste", "wichtigsten",
            "einzige", "einzigen",
        ]),
        cmd("klammer auf", .de, [.open("(")]),
        cmd("klammer zu", .de, [.close(")")]),
        cmd("anführungszeichen", .de, [.toggleQuote]),
        cmd("anführungszeichen unten", .de, [.open("\"")]),
        cmd("anführungszeichen auf", .de, [.open("\"")]),
        cmd("anführungszeichen oben", .de, [.close("\"")]),
        cmd("anführungszeichen zu", .de, [.close("\"")]),
    ]

    private static let spanish: [Command] = [
        cmd("nueva linea", .es, [.newline(1)], blockedAfter: ["otra", "vuestra"], modifiers: ["misma", "primera"],
            loneWords: ["otra", "misma", "primera"], complements: ["de", "del"]),
        cmd("salto de linea", .es, [.newline(1)]),
        cmd("nuevo parrafo", .es, [.newline(2)]),
        cmd("punto y aparte", .es, [.mark(".", terminal: true), .newline(1)]),
        cmd("punto y seguido", .es, [.mark(".", terminal: true)]),
        cmd("punto y coma", .es, [.mark(";", terminal: false)]),
        cmd("coma", .es, [.mark(",", terminal: false)], ambiguous: true),
        cmd("dos puntos", .es, [.mark(":", terminal: false)], ambiguous: true, blockedAfter: [
            "a", "con", "de", "entre", "por", "otros", "primeros", "proximos", "ultimos", "solo",
            "tengo", "tiene", "tenemos", "hay", "faltan", "quedan",
        ], loneWords: ["tengo", "tiene", "tenemos", "hay"]),
        cmd("signo de interrogacion", .es, [.mark("?", terminal: true)]),
        cmd("signo de exclamacion", .es, [.mark("!", terminal: true)]),
        cmd("punto final", .es, [.mark(".", terminal: true)]),
        // "Está a punto", "un buen punto"; "hasta cierto punto" but "es cierto punto".
        cmd("punto", .es, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: [
            "a", "de", "buen", "gran", "otro", "primer", "tercer",
        ], modifiers: [
            "cierto", "cuarto", "mejor", "mismo", "nuevo", "proximo", "quinto", "segundo", "siguiente",
            "ultimo", "unico",
        ], leads: [
            // Masculine only, here and below: "está" and "esta" fold to the same word.
            "el", "un", "del", "al", "este", "ese", "aquel", "cada", "mi", "tu", "su", "nuestro",
            "vuestro", "ningun", "en", "hasta",
        ], replies: ["cierto", "mejor"]),
        cmd("abrir parentesis", .es, [.open("(")]),
        cmd("abre parentesis", .es, [.open("(")]),
        cmd("cerrar parentesis", .es, [.close(")")]),
        cmd("cierra parentesis", .es, [.close(")")]),
        cmd("abrir comillas", .es, [.open("\"")]),
        cmd("abre comillas", .es, [.open("\"")]),
        cmd("cerrar comillas", .es, [.close("\"")]),
        cmd("cierra comillas", .es, [.close("\"")]),
    ]

    private static let french: [Command] = [
        cmd("a la ligne", .fr, [.newline(1)], blockedAfter: ["pêche"], namesALine: true, articles: false),
        cmd("retour a la ligne", .fr, [.newline(1)]),
        cmd("nouvelle ligne", .fr, [.newline(1)], blockedAfter: ["toute"],
            modifiers: ["autre", "belle", "première"], loneWords: ["autre", "belle", "première"],
            complements: ["de", "des", "du", "d"]),
        cmd("nouveau paragraphe", .fr, [.newline(2)]),
        cmd("point a la ligne", .fr, [.mark(".", terminal: true), .newline(1)]),
        cmd("virgule", .fr, [.mark(",", terminal: false)], notBetweenNumbers: true),
        cmd("point virgule", .fr, [.mark(";", terminal: false)]),
        cmd("deux points", .fr, [.mark(":", terminal: false)], ambiguous: true, blockedAfter: [
            "à", "a", "avec", "de", "en", "entre", "par", "pour", "sur", "autres", "derniers",
            "premiers", "prochains", "j'ai", "avons", "ont", "reste", "manque",
        ], loneWords: ["j'ai", "avons", "ont", "reste", "manque"]),
        cmd("point d'interrogation", .fr, [.mark("?", terminal: true)]),
        cmd("point d'exclamation", .fr, [.mark("!", terminal: true)]),
        cmd("point final", .fr, [.mark(".", terminal: true)]),
        // "Un bon point" is the noun, "c'est bon point" the command; "cuit à point" but "il en a point".
        cmd("point", .fr, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: ["à"], modifiers: [
            "autre", "beau", "bon", "certain", "deuxième", "excellent", "grand", "gros", "mauvais",
            "meilleur", "même", "nouveau", "petit", "prochain", "quatrième", "second", "seul",
            "troisième", "unique", "vrai",
        ], leads: [
            "le", "l", "un", "du", "au", "ce", "mon", "ton", "son", "notre", "votre", "leur", "chaque",
            "aucun", "quel",
        ], replies: ["certain", "excellent", "vrai"]),
        cmd("ouvrir la parenthese", .fr, [.open("(")]),
        cmd("ouvrez la parenthese", .fr, [.open("(")]),
        cmd("ouvrir parenthese", .fr, [.open("(")]),
        cmd("fermer la parenthese", .fr, [.close(")")]),
        cmd("fermez la parenthese", .fr, [.close(")")]),
        cmd("fermer parenthese", .fr, [.close(")")]),
        cmd("ouvrir les guillemets", .fr, [.open("\"")]),
        cmd("ouvrez les guillemets", .fr, [.open("\"")]),
        cmd("fermer les guillemets", .fr, [.close("\"")]),
        cmd("fermez les guillemets", .fr, [.close("\"")]),
    ]

    private static let portuguese: [Command] = [
        cmd("nova linha", .pt, [.newline(1)], blockedAfter: ["numa", "outra", "pela"], modifiers: ["mesma", "primeira"],
            loneWords: ["outra", "mesma", "primeira"], complements: ["de", "do", "da", "dos", "das"]),
        cmd("proxima linha", .pt, [.newline(1)], blockedAfter: ["pela"]),
        cmd("novo paragrafo", .pt, [.newline(2)]),
        cmd("ponto e virgula", .pt, [.mark(";", terminal: false)]),
        cmd("virgula", .pt, [.mark(",", terminal: false)], notBetweenNumbers: true),
        cmd("dois pontos", .pt, [.mark(":", terminal: false)], ambiguous: true, blockedAfter: [
            "com", "de", "em", "entre", "por", "outros", "primeiros", "proximos", "ultimos", "so",
            "tenho", "tem", "temos", "ha", "faltam", "restam",
        ], loneWords: ["tenho", "tem", "temos", "ha"]),
        cmd("ponto de interrogacao", .pt, [.mark("?", terminal: true)]),
        cmd("ponto de exclamacao", .pt, [.mark("!", terminal: true)]),
        cmd("ponto final", .pt, [.mark(".", terminal: true)]),
        // "Às oito em ponto", "um bom ponto"; "está bom ponto" and "está certo ponto" are
        // commands. No "de" among the leads: "de novo" is "again".
        cmd("ponto", .pt, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: ["em"], modifiers: [
            "bom", "certo", "excelente", "grande", "melhor", "mesmo", "novo", "outro", "otimo",
            "primeiro", "proximo", "quarto", "segundo", "terceiro", "ultimo", "unico",
        ], leads: [
            "o", "um", "do", "no", "ao", "este", "esse", "aquele", "cada", "meu", "seu", "nosso",
            "nenhum", "ate", "em", "num", "para", "pelo",
        ], replies: ["certo", "excelente", "grande", "melhor", "otimo"]),
        cmd("abre parenteses", .pt, [.open("(")]),
        cmd("abrir parenteses", .pt, [.open("(")]),
        cmd("fecha parenteses", .pt, [.close(")")]),
        cmd("fechar parenteses", .pt, [.close(")")]),
        cmd("abre aspas", .pt, [.open("\"")]),
        cmd("abrir aspas", .pt, [.open("\"")]),
        cmd("fecha aspas", .pt, [.close("\"")]),
        cmd("fechar aspas", .pt, [.close("\"")]),
    ]

    private static let russian: [Command] = [
        // A possessive also closes a sentence ("победа наша"): it belongs to the noun only after "это"
        // and the like, or when it opens the sentence.
        cmd("новая строка", .ru, [.newline(1)], modifiers: ["моя", "твоя", "наша", "ваша"],
            extraLeads: ["это", "вот", "где", "еще"]),
        cmd("с новой строки", .ru, [.newline(1)]),
        cmd("новый абзац", .ru, [.newline(2)], blockedAfter: ["мой", "твой", "наш", "ваш", "этот"]),
        cmd("запятая", .ru, [.mark(",", terminal: false)], notBetweenNumbers: true),
        cmd("точка с запятой", .ru, [.mark(";", terminal: false)]),
        cmd("двоеточие", .ru, [.mark(":", terminal: false)], ambiguous: true),
        cmd("вопросительный знак", .ru, [.mark("?", terminal: true)]),
        cmd("восклицательный знак", .ru, [.mark("!", terminal: true)]),
        cmd("точка", .ru, [.mark(".", terminal: true)], ambiguous: true, blockedAfter: ["отправная"], modifiers: [
            "важная", "вторая", "главная", "другая", "конечная", "новая", "первая", "последняя",
            "следующая", "слабая", "моя", "твоя", "наша", "ваша",
        ], extraLeads: ["это", "вот", "где", "еще", "моя", "твоя", "наша", "ваша"]),
        cmd("открыть скобку", .ru, [.open("(")]),
        cmd("закрыть скобку", .ru, [.close(")")]),
        cmd("открыть кавычки", .ru, [.open("\"")]),
        cmd("закрыть кавычки", .ru, [.close("\"")]),
    ]

    private static let ukrainian: [Command] = [
        cmd("новий рядок", .uk, [.newline(1)], blockedAfter: ["мій", "твій", "наш", "ваш", "цей"]),
        cmd("з нового рядка", .uk, [.newline(1)]),
        cmd("новий абзац", .uk, [.newline(2)], blockedAfter: ["мій", "твій", "наш", "ваш", "цей"]),
        cmd("кома", .uk, [.mark(",", terminal: false)], notBetweenNumbers: true),
        cmd("крапка з комою", .uk, [.mark(";", terminal: false)]),
        cmd("двокрапка", .uk, [.mark(":", terminal: false)], ambiguous: true),
        cmd("знак питання", .uk, [.mark("?", terminal: true)]),
        cmd("знак оклику", .uk, [.mark("!", terminal: true)]),
        cmd("крапка", .uk, [.mark(".", terminal: true)], ambiguous: true, modifiers: [
            "друга", "нова", "остання", "перша", "моя", "твоя", "наша", "ваша",
        ], extraLeads: ["це", "ось", "де", "ще", "моя", "твоя", "наша", "ваша"]),
        cmd("відкрити дужку", .uk, [.open("(")]),
        cmd("закрити дужку", .uk, [.close(")")]),
        cmd("відкрити лапки", .uk, [.open("\"")]),
        cmd("закрити лапки", .uk, [.close("\"")]),
    ]

    private static let allLanguages = italian + english + german + spanish + french
        + portuguese + russian + ukrainian

    fileprivate struct Rules: Sendable {
        /// Candidates per folded first word, longest phrase first.
        let byFirstWord: [String: [Command]]

        init(_ commands: [Command]) {
            var map: [String: [Command]] = [:]
            for command in commands { map[command.words[0], default: []].append(command) }
            byFirstWord = map.mapValues { $0.sorted { $0.words.count > $1.words.count } }
        }

        /// The auto-safe words ("acapo", "newline") belong to every language's rules: they
        /// mean nothing else anywhere, and a short dictation may be recognised as the wrong
        /// language ("Ok acapo" reads as Portuguese).
        private static let safe = allLanguages.filter(\.autoSafe)
        private static func with(_ commands: [Command]) -> Rules {
            Rules(commands + safe.filter { candidate in !commands.contains { $0.words == candidate.words } })
        }

        static let it = with(italian)
        static let en = with(english)
        static let de = with(german)
        static let es = with(spanish)
        static let fr = with(french)
        static let pt = with(portuguese)
        static let ru = with(russian)
        static let uk = with(ukrainian)
        /// Language unknown: multi-word phrases that are not ordinary nouns, plus the few
        /// single words that are commands in no-one's prose.
        static let auto = Rules(allLanguages.filter {
            $0.autoSafe || ($0.words.count > 1 && !$0.ambiguous)
        })
        /// Every command of every language: only to decide whether recognition is worth running.
        static let everything = Rules(allLanguages)
        static let none = Rules([])

        static func code(_ language: String) -> String {
            language.lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        }

        static func isAuto(_ language: String) -> Bool {
            let c = code(language)
            return c == "auto" || c.isEmpty
        }

        static func `for`(_ language: String) -> Rules {
            switch code(language) {
            case "it": return it
            case "en": return en
            case "de": return de
            case "es": return es
            case "fr": return fr
            case "pt": return pt
            case "ru": return ru
            case "uk": return uk
            case "auto", "": return auto
            default: return none
            }
        }
    }

    // MARK: - Rendering

    private struct Renderer {
        let tokens: [Token]
        let rules: Rules
        var out: [Character] = []
        /// Characters up to this count were produced by a command and must never be stripped.
        var protectedCount = 0
        /// Separator owed before the next word (a space after ",", nothing after "(" / "\n").
        var pending: String?
        var capitalizeNext = false
        var quoteDepth = 0
        var lastCommandEnd = -1

        init(tokens: [Token], rules: Rules) {
            self.tokens = tokens
            self.rules = rules
            out.reserveCapacity(tokens.reduce(0) { $0 + $1.text.count })
        }

        mutating func run() -> String {
            var i = 0
            while i < tokens.count {
                let token = tokens[i]
                if token.kind == .word {
                    switch match(at: i, allowAmbiguous: true) {
                    case .command(let command, let end):
                        var last: Action = .newline(0)
                        for action in command.actions { last = perform(action) }
                        lastCommandEnd = end
                        i = skip(after: end + 1, following: last)
                        continue
                    case .prose(let end):
                        // A command phrase used as prose ("togli il punto e virgola") is copied
                        // verbatim as a whole, so its tail ("virgola") cannot fire on its own.
                        for k in i...end {
                            if tokens[k].kind == .word { emitWord(tokens[k].text) } else { emitOther(tokens[k]) }
                        }
                        i = end + 1
                        continue
                    case nil:
                        break
                    }
                    if SpokenFormatting.fillers.contains(token.text.lowercased()) {
                        i = removeFiller(at: i)
                        continue
                    }
                    emitWord(token.text)
                } else {
                    emitOther(token)
                }
                i += 1
            }
            return String(out)
        }

        // MARK: Matching

        enum Match {
            case command(Command, end: Int)
            case prose(end: Int)
        }

        /// Candidates are tried longest first. When the longest phrase that literally matches
        /// is ruled out by its context, the whole span is prose: no shorter command inside it
        /// gets a second chance.
        func match(at i: Int, allowAmbiguous: Bool) -> Match? {
            guard let candidates = rules.byFirstWord[tokens[i].key] else { return nil }
            for command in candidates {
                if command.ambiguous && !allowAmbiguous { continue }
                guard let end = matchWords(command.words, from: i) else { continue }
                // "comma-separated", "Komma-getrennt": one word with a hyphen, never a command.
                if command.words.count == 1, isHyphenated(i) { continue }
                let blockedBefore = isIntroducedAsProse(command, at: i, end: end)
                let blockedAfter = isFollowed(by: command.blockedBefore, after: end)
                    || (command.namesALine && isLineNumber(command, start: i, end: end))
                if blockedBefore || blockedAfter {
                    if command.words.count > 1 { return .prose(end: end) }
                    continue
                }
                if command.notBetweenNumbers, isDecimal(command.lang, start: i, end: end) {
                    return .prose(end: end)
                }
                if command.ambiguous && !isStandalone(start: i, end: end) { continue }
                return .command(command, end: end)
            }
            return nil
        }

        func matchWords(_ words: [String], from start: Int) -> Int? {
            var k = start
            for (index, word) in words.enumerated() {
                if index > 0 {
                    // A space or a hyphen between the words: "a capo" and "a-capo" alike.
                    guard k + 2 < tokens.count,
                          (tokens[k + 1].kind == .space && !tokens[k + 1].hasNewline)
                            || tokens[k + 1].text == "-",
                          tokens[k + 2].kind == .word else { return nil }
                    k += 2
                }
                guard tokens[k].key == word else { return nil }
            }
            return k
        }

        func isHyphenated(_ i: Int) -> Bool {
            (i + 2 < tokens.count && tokens[i + 1].text == "-" && tokens[i + 2].kind == .word)
                || (i >= 2 && tokens[i - 1].text == "-" && tokens[i - 2].kind == .word)
        }

        func isFollowed(by words: Set<String>, after end: Int) -> Bool {
            guard !words.isEmpty, let next = nextWord(after: end) else { return false }
            return words.contains(next) || words.contains { next.hasPrefix($0 + "'") }
        }

        func isIntroducedAsProse(_ command: Command, at i: Int, end: Int) -> Bool {
            guard isNoun(command, at: i) else { return false }
            guard !command.loneWords.isEmpty, let key = previousWord(before: i),
                  command.loneWords.contains(key)
                    || key.split(separator: "'").last.map({ command.loneWords.contains(String($0)) }) == true
            else { return true }
            return command.complements.isEmpty
                ? !isFollowedByLineBreak(end) : isFollowed(by: command.complements, after: end)
        }

        func isFollowedByLineBreak(_ end: Int) -> Bool {
            guard let next = nextWordIndex(after: end),
                  case .command(let command, _) = match(at: next, allowAmbiguous: false) else { return false }
            return command.actions.contains { if case .newline = $0 { true } else { false } }
        }

        /// Whether the words before the phrase make it a noun: an article or another word of
        /// `blockedAfter` right before it, or a listed adjective with its own article.
        func isNoun(_ command: Command, at i: Int) -> Bool {
            guard var p = previousWordIndex(before: i) else { return false }
            let key = tokens[p].key
            // "Così è punto" is the command, "e punto" is not: see `cmd` for one-letter words.
            if command.blockedAfter.contains(key.count == 1 ? tokens[p].text.lowercased() : key) {
                guard !command.allowedAfter.isEmpty, let q = previousWordIndex(before: p) else { return true }
                return !command.allowedAfter.contains(tokens[q].key + " " + key)
            }
            guard !command.modifiers.isEmpty else { return false }
            // "l'ultimo": the elided article and its adjective are one token.
            if let apostrophe = key.lastIndex(of: "'") {
                return command.modifiers.contains(String(key[key.index(after: apostrophe)...]))
                    && command.leads.contains(String(key[..<apostrophe]))
            }
            guard command.modifiers.contains(key) else { return false }
            // "Wait a second", "at the last second": the time, not the ordinal.
            if key == SpokenFormatting.seconds[command.lang], let before = previousWord(before: p),
               SpokenFormatting.indefiniteArticles.contains(before) || command.modifiers.contains(before) {
                return false
            }
            while let q = previousWordIndex(before: p) {
                if command.leads.contains(tokens[q].key) { return true }
                guard command.modifiers.contains(tokens[q].key) else { return false }
                p = q
            }
            return !command.replies.contains(key)
        }

        /// "à la ligne 42" points at a line; "à la ligne 3 pommes" starts one.
        func isLineNumber(_ command: Command, start: Int, end: Int) -> Bool {
            guard let number = nextWordIndex(after: end), isNumber(tokens[number].key, .fr),
                  tokens[number].key != "un", !isListItem(command, number: number) else { return false }
            // "L'erreur à la ligne 42 quand je lance": an error is always at a line.
            if let before = previousWord(before: start),
               ["bug", "bugs", "erreur", "erreurs"].contains(where: before.hasSuffix) { return true }
            guard let next = nextWord(after: number) else { return true }
            return [
                "a", "avec", "dans", "de", "des", "du", "elle", "est", "et", "il", "mais", "ou", "pour",
                "puis", "que", "qui", "sur",
            ].contains(next)
        }

        /// "À la ligne 1 du pain à la ligne 2 des pommes": lines that count up from the first are the
        /// items of a list. The "1" is not asked for, since it may have no command before it.
        func isListItem(_ command: Command, number: Int) -> Bool {
            guard let item = itemNumber(number) else { return false }
            let numbers = Set(tokens.indices.compactMap { k in
                tokens[k].key != command.words[0] ? nil
                    : matchWords(command.words, from: k).flatMap(nextWordIndex(after:)).flatMap(itemNumber)
            })
            return numbers.count > 1 && (2...max(2, item)).allSatisfy(numbers.contains)
        }

        func itemNumber(_ i: Int) -> Int? {
            Int(tokens[i].key) ?? ["deux", "trois", "quatre", "cinq", "six", "sept", "huit", "neuf", "dix"]
                .firstIndex(of: tokens[i].key).map { $0 + 2 }
        }

        func isDecimal(_ lang: Lang, start: Int, end: Int) -> Bool {
            guard let left = previousWordIndex(before: start), let right = nextWordIndex(after: end),
                  isNumber(tokens[left].key, lang), isNumber(tokens[right].key, lang) else { return false }
            let before = tokens[left].key
            if before.allSatisfy(\.isNumber) || SpokenFormatting.digitWords.contains(before) { return true }
            // "il venti per cento virgola due in più": that hundred closes a percentage.
            if before.hasPrefix("cent"), let word = previousWord(before: left), ["per", "por", "pour"].contains(word) {
                return false
            }
            guard SpokenFormatting.numberHomographs.contains(tokens[right].key) else { return true }
            return nextWord(after: right).map(SpokenFormatting.amountWords.contains) ?? true
        }

        func isNumber(_ word: String, _ lang: Lang) -> Bool {
            let large = SpokenFormatting.largeNumberWords[lang] ?? []
            if word.allSatisfy(\.isNumber) || SpokenFormatting.digitWords.contains(word)
                || large.contains(word) { return true }
            // "duecentocinquanta", "zweihundertfünfzig".
            guard lang == .it || lang == .de,
                  let hundred = word.range(of: lang == .it ? "cento" : "hundert") else { return false }
            return [word[..<hundred.lowerBound], word[hundred.upperBound...]].allSatisfy {
                $0.isEmpty || SpokenFormatting.digitWords.contains(String($0)) || large.contains(String($0))
            }
        }

        func previousWord(before i: Int) -> String? {
            previousWordIndex(before: i).map { tokens[$0].key }
        }

        func previousWordIndex(before i: Int) -> Int? {
            var p = i - 1
            if p >= 0, tokens[p].kind == .space, !tokens[p].hasNewline { p -= 1 }
            guard p >= 0, p > lastCommandEnd, tokens[p].kind == .word else { return nil }
            return p
        }

        func nextWord(after end: Int) -> String? {
            nextWordIndex(after: end).map { tokens[$0].key }
        }

        func nextWordIndex(after end: Int) -> Int? {
            var q = end + 1
            if q < tokens.count, tokens[q].kind == .space, !tokens[q].hasNewline { q += 1 }
            guard q < tokens.count, tokens[q].kind == .word else { return nil }
            return q
        }

        func isPauseBoundary(_ token: Token) -> Bool {
            (token.kind == .space && token.hasNewline)
                || (token.kind == .punct && SpokenFormatting.pause.contains(Character(token.text)))
        }

        /// A noun-like single-word command fires only between pauses, right before another
        /// command, or at the very end of the dictation.
        func isStandalone(start: Int, end: Int) -> Bool {
            let atEnd = tokens[(end + 1)...].allSatisfy {
                $0.kind == .space || ($0.kind == .punct && SpokenFormatting.pause.contains(Character($0.text)))
            }
            if atEnd { return true }

            var p = start - 1
            if p >= 0, tokens[p].kind == .space, !tokens[p].hasNewline { p -= 1 }
            let prevOK = p < 0 || p == lastCommandEnd || isPauseBoundary(tokens[p])

            var q = end + 1
            if q < tokens.count, tokens[q].kind == .space, !tokens[q].hasNewline { q += 1 }
            // Directly followed by another command ("virgola a capo") counts like the end of
            // the dictation: the user is clearly chaining formatting commands.
            if q < tokens.count, tokens[q].kind == .word, case .command = match(at: q, allowAmbiguous: false) {
                return true
            }
            let nextOK = q >= tokens.count || isPauseBoundary(tokens[q])
            return prevOK && nextOK
        }

        // MARK: Output

        mutating func perform(_ action: Action) -> Action {
            switch action {
            case .toggleQuote:
                return perform(quoteDepth > 0 ? .close("\"") : .open("\""))
            case .mark(let c, let terminal):
                strip(SpokenFormatting.pause)
                out.append(c)
                pending = " "
                capitalizeNext = terminal
            case .newline(let count):
                strip([","])
                out.append(contentsOf: repeatElement("\n", count: count))
                pending = nil
                capitalizeNext = true
            case .open(let c):
                strip([","])
                if let last = out.last, !last.isWhitespace, !"([\"“„«'".contains(last) {
                    out.append(" ")
                }
                out.append(c)
                pending = nil
                if c == "\"" { quoteDepth += 1 }
            case .close(let c):
                strip([","])
                out.append(c)
                pending = " "
                if c == "\"" { quoteDepth = max(0, quoteDepth - 1) }
            }
            protectedCount = out.count
            return action
        }

        /// Removes trailing horizontal whitespace and the given punctuation the ASR model put
        /// next to a spoken command, never reaching into command-produced output.
        mutating func strip(_ punctuation: Set<Character>) {
            while out.count > protectedCount, let last = out.last,
                  last == " " || last == "\t" || last == "\u{00A0}" || punctuation.contains(last) {
                out.removeLast()
            }
        }

        /// Skips the whitespace and model punctuation that trail a command.
        func skip(after start: Int, following action: Action) -> Int {
            var j = start
            while j < tokens.count {
                let token = tokens[j]
                switch (token.kind, action) {
                case (.space, .newline):
                    j += 1
                case (.space, _) where !token.hasNewline:
                    j += 1
                case (.punct, .close):
                    guard token.text == "," else { return j }
                    j += 1
                case (.punct, _) where SpokenFormatting.pause.contains(Character(token.text)):
                    j += 1
                default:
                    return j
                }
            }
            return j
        }

        mutating func emitWord(_ text: String) {
            if let separator = pending { out.append(contentsOf: separator); pending = nil }
            out.append(contentsOf: capitalizeNext ? SentenceCase.capitalizingFirst(text) : text)
            capitalizeNext = false
        }

        mutating func emitOther(_ token: Token) {
            if let separator = pending {
                pending = nil
                let isPausePunct = token.kind == .punct
                    && SpokenFormatting.pause.contains(Character(token.text))
                if token.kind == .punct && !isPausePunct { out.append(contentsOf: separator) }
            }
            out.append(contentsOf: token.text)
        }

        mutating func removeFiller(at i: Int) -> Int {
            let wasCapitalized = tokens[i].text.first?.isUppercase ?? false
            var j = skipHorizontal(i + 1)
            // Hesitation ellipsis belongs to the filler: "ehm… allora", "ehm... allora".
            if j < tokens.count, tokens[j].text == "…" {
                j = skipHorizontal(j + 1)
            } else if j + 1 < tokens.count, tokens[j].text == ".", tokens[j + 1].text == "." {
                while j < tokens.count, tokens[j].text == "." { j += 1 }
                j = skipHorizontal(j)
            }
            if j < tokens.count, tokens[j].text == "," {
                // "Allora, ehm, andiamo" → keep the first comma, drop the filler's own.
                j = skipHorizontal(j + 1)
            } else if j < tokens.count, tokens[j].kind == .word {
                // "Allora ehm andiamo": the space before the filler already separates the words.
            } else if j < tokens.count, tokens[j].kind == .punct, !closesPhrase(j) {
                // "costa ehm €5", "ha detto ehm «ciao»": a symbol that opens what comes next needs
                // that space as much as a word does.
            } else {
                // Sentence end, newline or end of text: "andiamo, ehm." → "andiamo."
                strip([","])
            }
            if wasCapitalized {
                let trimmed = out.last(where: { $0 != " " && $0 != "\t" })
                if trimmed == nil || trimmed == "\n" || trimmed.map({ ".?!…".contains($0) }) == true {
                    capitalizeNext = true
                }
            }
            return j
        }

        /// Punctuation that belongs to what was said before it: a pause, a closing bracket or
        /// quote. A straight quote closes when no word is attached to it.
        func closesPhrase(_ i: Int) -> Bool {
            let mark = Character(tokens[i].text)
            if SpokenFormatting.pause.contains(mark) || ")]}»”".contains(mark) { return true }
            guard mark == "\"" else { return false }
            return i + 1 >= tokens.count || tokens[i + 1].kind == .space || isPauseBoundary(tokens[i + 1])
        }

        func skipHorizontal(_ start: Int) -> Int {
            var j = start
            while j < tokens.count, tokens[j].kind == .space, !tokens[j].hasNewline { j += 1 }
            return j
        }
    }
}
