// VocabularyTests.swift
// Dictari — VocabularyCorrector.
//
// Half of these tests assert that nothing happens. That is the point: a dictation app that
// rewrites words the model got right is worse than one with no vocabulary feature at all, so
// the negative cases carry as much weight as the Martino/Martina case the feature exists for.

import XCTest

final class VocabularyTests: XCTestCase {

    private func corrector(_ terms: VocabularyTerm...) -> VocabularyCorrector {
        VocabularyCorrector(terms: terms)
    }

    private let martino = VocabularyTerm(text: "Martino")

    func testCombinedResultPreservesTextAndOrderedRewrites() {
        let c = corrector(martino, VocabularyTerm(text: "kubectl", alternatives: ["cube cuddle"]))
        let result = c.result(for: "  Martina,\nrun cube cuddle; MARTINA!")
        XCTAssertEqual(result.text, "  Martino,\nrun kubectl; MARTINO!")
        XCTAssertEqual(result.corrections.map(\.original), ["Martina", "cube cuddle", "MARTINA"])
        XCTAssertEqual(result.corrections.map(\.replacement), ["Martino", "kubectl", "MARTINO"])
    }

    func testCombinedResultLeavesUnmatchedInputUnchanged() {
        for input in ["", " \n—🙂", "Martino"] {
            let result = corrector(martino).result(for: input)
            XCTAssertEqual(result.text, input)
            XCTAssertTrue(result.corrections.isEmpty)
        }
        let empty = VocabularyCorrector(terms: []).result(for: "Martina")
        XCTAssertEqual(empty.text, "Martina")
        XCTAssertTrue(empty.corrections.isEmpty)
    }

    // MARK: - The case the feature exists for

    func testFixesTheGenderFlippedName() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("Ciao, sono Martina."), "Ciao, sono Martino.")
    }

    func testFixesTheNameInTheMiddleOfASentence() {
        let c = corrector(martino)
        XCTAssertEqual(
            c.correct("I told Martina that the build is green"),
            "I told Martino that the build is green"
        )
    }

    func testReportsWhatItChanged() {
        let c = corrector(martino)
        let corrections = c.corrections(in: "Martina and Martine")
        XCTAssertEqual(corrections.map(\.original), ["Martina", "Martine"])
        XCTAssertEqual(corrections.map(\.replacement), ["Martino", "Martino"])
    }

    func testLeavesAnAlreadyCorrectTranscriptUntouched() {
        let c = corrector(martino)
        let input = "Ciao, sono Martino."
        XCTAssertEqual(c.correct(input), input)
        XCTAssertTrue(c.corrections(in: input).isEmpty)
    }

    // MARK: - Negative cases: these must NOT be rewritten

    /// The one the brief calls out. "Martini" is a real word; `i` is a high vowel and not in
    /// the confusable class with `o`, so it survives.
    func testDoesNotRewriteMartiniTheDrink() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("I ordered a Martini"), "I ordered a Martini")
    }

    /// Different consonant skeleton (mrn vs mrtn) — rejected before distance matters, even
    /// though the plain edit distance is only 2.
    func testDoesNotRewriteADifferentWordWithASimilarShape() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("We sailed into the marina"), "We sailed into the marina")
    }

    func testDoesNotFuzzyMatchShortWords() {
        let c = corrector(VocabularyTerm(text: "Ada"))
        XCTAssertEqual(c.correct("He said odo and ado"), "He said odo and ado")
    }

    /// A word the user themselves wrote down as another term is never fuzzily eaten by its
    /// neighbour, in either direction.
    func testATermIsNeverRewrittenIntoAnotherTerm() {
        let c = corrector(VocabularyTerm(text: "Martino"), VocabularyTerm(text: "Martina"))
        XCTAssertEqual(c.correct("Martina met Martino"), "Martina met Martino")
    }

    func testDoesNotRewriteWhenTheVowelCountDiffers() {
        let c = corrector(VocabularyTerm(text: "Dictari"))
        XCTAssertEqual(c.correct("dictar and dictaria"), "dictar and dictaria")
    }

    func testDisabledTermsDoNothing() {
        let c = corrector(VocabularyTerm(text: "Martino", enabled: false))
        XCTAssertEqual(c.correct("sono Martina"), "sono Martina")
    }

    func testEmptyVocabularyReturnsTheTranscriptUnchanged() {
        let c = VocabularyCorrector(terms: [])
        XCTAssertEqual(c.correct("Ciao, sono Martina."), "Ciao, sono Martina.")
    }

    // MARK: - Word boundaries

    func testDoesNotMatchInsideALongerWord() {
        let c = corrector(VocabularyTerm(text: "Swift"))
        XCTAssertEqual(c.correct("Swiftly does not become Swiftly"), "Swiftly does not become Swiftly")
    }

    func testMatchesAWholeWordSurroundedByOtherWords() {
        let c = corrector(VocabularyTerm(text: "kubectl", alternatives: ["cube cuddle"]))
        XCTAssertEqual(c.correct("run cube cuddle apply"), "run kubectl apply")
    }

    // MARK: - Punctuation adjacency

    func testPreservesTrailingPunctuation() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("Martina, Martina! Martina?"), "Martino, Martino! Martino?")
    }

    func testPreservesEnclosingPunctuationAndQuotes() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("«Martina» (Martina) — \"Martina\""),
                       "«Martino» (Martino) — \"Martino\"")
    }

    func testPreservesAPossessive() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("Martina's Mac"), "Martino's Mac")
    }

    func testPreservesWhitespaceAndNewlines() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("  Martina\n\tMartina  "), "  Martino\n\tMartino  ")
    }

    // MARK: - Casing

    func testUsesTheStoredSpellingForCasing() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("martina arrived"), "Martino arrived")
    }

    func testPreservesShouting() {
        let c = corrector(martino)
        XCTAssertEqual(c.correct("MARTINA!"), "MARTINO!")
    }

    /// A lowercase-by-design term keeps its spelling mid-sentence but is capitalised when the
    /// transcript capitalised it — a sentence-initial "Kubectl" must not become "kubectl".
    func testCapitalisesALowercaseTermWhenTheTranscriptDid() {
        let c = corrector(VocabularyTerm(text: "kubectl", alternatives: ["cubecuddle"]))
        XCTAssertEqual(c.correct("Cubecuddle apply, then cubecuddle get"),
                       "Kubectl apply, then kubectl get")
    }

    func testRestoresCanonicalSpellingIncludingAccents() {
        let c = corrector(VocabularyTerm(text: "Bézier"))
        XCTAssertEqual(c.correct("a bezier curve"), "a Bézier curve")
    }

    /// "IPhone" is as wrong as "Iphone": a term with its own capitals is written as stored.
    func testATermWithInnerCapitalsIsNeverRecapitalised() {
        let c = corrector(VocabularyTerm(text: "iPhone", alternatives: ["ifon"]), VocabularyTerm(text: "eBay"))
        XCTAssertEqual(c.correct("Il mio Iphone. Ifon vecchio su Ebay"), "Il mio iPhone. iPhone vecchio su eBay")
    }

    // MARK: - Terms with symbols

    func testSymbolsOfATermAreNotDuplicatedNorGivenToOtherWords() {
        let cpp = VocabularyTerm(text: "C++", alternatives: ["c plus plus"])
        let cases: [(VocabularyTerm, String, String)] = [
            (cpp, "Il codice C++ è veloce e c'è tempo.", "Il codice C++ è veloce e c'è tempo."),
            (cpp, "uso c++ e c plus plus, c’era C", "uso C++ e C++, c’era C"),
            (VocabularyTerm(text: "C#"), "I write C# and C code.", "I write C# and C code."),
            (VocabularyTerm(text: ".NET"), "Usiamo .net e the net result.", "Usiamo .NET e the net result."),
            (VocabularyTerm(text: ".NET", alternatives: ["net"]), "uso .NET e net", "uso .NET e .NET"),
            (VocabularyTerm(text: ".NET", alternatives: ["net"]), "scrivi a info@sample.net (.net)",
             "scrivi a info@sample.net (.NET)"),
            (VocabularyTerm(text: "Yahoo!"), "Apri Yahoo! e yahoo", "Apri Yahoo! e Yahoo!"),
            (VocabularyTerm(text: "Acme Inc."), "Acme Inc. e acme inc", "Acme Inc. e Acme Inc."),
            (VocabularyTerm(text: "C"), "c'è il c", "c'è il C"),
            // A "Heard as" copied with its full stop does not eat the one of the sentence.
            (VocabularyTerm(text: "Martino", alternatives: ["Martina."]), "Sono Martina. Ciao", "Sono Martino. Ciao"),
            (VocabularyTerm(text: "dotnet", alternatives: [".net"]), "uso .net qui", "uso dotnet qui"),
        ]
        for (term, input, expected) in cases {
            let c = corrector(term)
            XCTAssertEqual(c.correct(input), expected, term.text)
            XCTAssertEqual(c.correct(expected), expected, "\(term.text): a second pass changed the text")
        }
    }

    func testTermsThatDifferOnlyBySymbolsKeepTheirOwn() {
        let c = corrector(VocabularyTerm(text: "C++"), VocabularyTerm(text: "C#"), VocabularyTerm(text: "C"))
        XCTAssertEqual(c.correct("c# e c++ e c"), "C# e C++ e C")
    }

    func testUncertainWordsKeepTheirPlaceAroundSymbols() {
        let words = [("uso", 0.9), ("c++", 0.3), ("con", 0.9), (".net", 0.3), ("sempre", 0.3)]
        let output = TranscriptionOutput(
            text: words.map(\.0).joined(separator: " "),
            words: words.map { TranscribedWord(text: $0.0, confidence: Float($0.1)) }
        )
        let result = corrector(VocabularyTerm(text: "C++"), VocabularyTerm(text: ".NET")).correct(output)
        XCTAssertEqual(result.text, "uso C++ con .NET sempre")
        XCTAssertEqual(result.uncertainWords.map(\.text), ["C++", ".NET", "sempre"])
    }

    func testMatchesTheTermsOwnInnerPunctuation() {
        XCTAssertEqual(corrector(VocabularyTerm(text: "L'Oréal")).correct("Compra l'oreal, l’oreal"),
                       "Compra L'Oréal, L'Oréal")
        let node = corrector(VocabularyTerm(text: "Node.js", alternatives: ["nod.js"]))
        XCTAssertEqual(node.correct("usa node.js o nod.js"), "usa Node.js o Node.js")
        XCTAssertEqual(node.correct("un node. Js dopo"), "un node. Js dopo")
    }

    // MARK: - Ordinary words

    func testAnOrdinaryWordIsNotRewrittenIntoASimilarTerm() {
        let marco = VocabularyTerm(text: "Marco")
        let c = VocabularyCorrector(terms: [marco, martino], ordinaryWords: ["marca"])
        XCTAssertEqual(c.correct("La marca del telefono, sono Martina"), "La marca del telefono, sono Martino")
        // "Heard as" is the user's word against the dictionary's.
        let forced = VocabularyTerm(text: "Marco", alternatives: ["marca"])
        XCTAssertEqual(VocabularyCorrector(terms: [forced], ordinaryWords: ["marca"]).correct("la marca"), "la Marco")
    }

    /// What the store asks the dictionaries about must cover what the fuzzy rule would rewrite.
    func testFuzzyNeighboursCoverTheRule() {
        let rosa = VocabularyTerm(text: "Rosa")
        let neighbours = VocabularyCorrector.fuzzyNeighbours(of: rosa)
        for word in ["rose", "roso", "rosso", "rossa", "resa"] {
            XCTAssertEqual(corrector(rosa).correct(word), "Rosa", word)
            XCTAssertTrue(neighbours.contains(word), word)
        }
        XCTAssertFalse(neighbours.contains("rosa"))
        XCTAssertTrue(VocabularyCorrector.fuzzyNeighbours(of: VocabularyTerm(text: "Ada")).isEmpty)
    }

    @MainActor
    func testTheStoreProtectsOrdinaryWordsOfNewTermsToo() async {
        let store = VocabularyStore(terms: [VocabularyTerm(text: "Marco")])
        XCTAssertEqual(store.corrector.correct("la marca, la lana"), "la Marco, la lana")
        store.protectOrdinaryWords { ["marca", "lana"].contains($0) }
        await store.ordinaryWordLookup?.value
        XCTAssertEqual(store.corrector.correct("la marca, la lana"), "la marca, la lana")
        store.add(VocabularyTerm(text: "Lena"))
        await store.ordinaryWordLookup?.value
        XCTAssertEqual(store.corrector.correct("la marca, la lana, lene"), "la marca, la lana, Lena")
    }

    /// 28 Dec 2026: "si sente" came out as "si Sonnet" three times in one dictation. Same
    /// consonants, one vowel apart, but not in the same places.
    func testAWordWithItsVowelsElsewhereIsNotAMishearing() {
        let c = corrector(VocabularyTerm(text: "Sonnet"))
        for text in ["si sente bene", "ma sente che", "la santo", "una sonata"] {
            XCTAssertEqual(c.correct(text), text)
        }
        XCTAssertEqual(c.correct("usa sonet, sonnat o sennet"), "usa Sonnet, Sonnet o Sonnet")
    }

    /// The looser rule for words the engine was unsure of reaches "sente" too: there the
    /// dictionaries decide.
    @MainActor
    func testAnUncertainOrdinaryWordIsNotRewrittenIntoATermThatSoundsAlike() {
        func unsure(_ word: String, in text: String) -> TranscriptionOutput {
            TranscriptionOutput(text: text, words: text.split(separator: " ").map {
                TranscribedWord(text: String($0), confidence: $0 == word ? 0.3 : 0.95)
            })
        }
        let store = VocabularyStore(terms: [VocabularyTerm(text: "Sonnet")])
        XCTAssertEqual(store.correct(unsure("sente", in: "si sente bene")).text, "si Sonnet bene")
        store.protectOrdinaryWords { ["sente", "santé"].contains($0) }
        XCTAssertEqual(store.correct(unsure("sente", in: "si sente bene")).text, "si sente bene")
        // Known only with its accent, which matching folds away.
        XCTAssertEqual(store.correct(unsure("santé", in: "la santé prima")).text, "la santé prima")
        // A real mishearing is no word, and "Heard as" still beats the dictionary.
        XCTAssertEqual(store.correct(unsure("sunnet", in: "usa sunnet qui")).text, "usa Sonnet qui")
        let forced = VocabularyStore(terms: [VocabularyTerm(text: "Sonnet", alternatives: ["sente"])])
        forced.protectOrdinaryWords { $0 == "sente" }
        XCTAssertEqual(forced.correct(unsure("sente", in: "usa sente qui")).text, "usa Sonnet qui")
    }

    // MARK: - Multi-word phrases

    func testCorrectsAMultiWordPhrase() {
        let c = corrector(VocabularyTerm(text: "Dictari Pro", alternatives: ["dictary pro"]))
        XCTAssertEqual(c.correct("I use dictary pro daily"), "I use Dictari Pro daily")
    }

    func testAMultiWordPhraseToleratesOneMisheardWord() {
        let c = corrector(VocabularyTerm(text: "Martino Vigiani"))
        XCTAssertEqual(c.correct("from Martina Vigiani"), "from Martino Vigiani")
    }

    func testAMultiWordPhraseDoesNotMatchAcrossASentenceBoundary() {
        let c = corrector(VocabularyTerm(text: "Martino Vigiani"))
        XCTAssertEqual(c.correct("Martino. Vigiani spoke"), "Martino. Vigiani spoke")
    }

    func testTheLongestPhraseWins() {
        let c = corrector(
            VocabularyTerm(text: "Martino"),
            VocabularyTerm(text: "Martino Vigiani", alternatives: ["martina viviani"])
        )
        XCTAssertEqual(c.correct("martina viviani here"), "Martino Vigiani here")
    }

    // MARK: - Alternatives

    func testAnExplicitAlternativeIsAppliedEvenWhenFuzzyRulesWouldNot() {
        // "Martelli" shares no vowel pattern with "Martino": only the explicit alternative
        // can fix it, which is exactly what alternatives are for.
        let c = corrector(VocabularyTerm(text: "Martino", alternatives: ["Martelli"]))
        XCTAssertEqual(c.correct("ciao Martelli"), "ciao Martino")
    }

    func testAlternativesAreMatchedExactlyNotFuzzily() {
        let c = corrector(VocabularyTerm(text: "Dictari", alternatives: ["dick tarry"]))
        XCTAssertEqual(c.correct("dick terry app"), "dick terry app")
    }

    // MARK: - Doubled letters

    func testFixesADoubledConsonant() {
        let c = corrector(VocabularyTerm(text: "Dictari"))
        XCTAssertEqual(c.correct("the Dictarri app"), "the Dictari app")
    }

    // MARK: - Prompt building

    func testPromptListsEnabledTermsOnly() {
        let prompt = VocabularyPrompt.promptText(for: [
            VocabularyTerm(text: "Martino"),
            VocabularyTerm(text: "Parakeet", enabled: false),
            VocabularyTerm(text: "Dictari"),
        ])
        XCTAssertEqual(prompt, "Martino, Dictari.")
    }

    func testPromptIsNilWhenThereIsNothingToSay() {
        XCTAssertNil(VocabularyPrompt.promptText(for: []))
        XCTAssertNil(VocabularyPrompt.promptText(for: [VocabularyTerm(text: "x", enabled: false)]))
    }

    func testPromptStaysWithinItsCharacterBudget() {
        let terms = (0..<50).map { VocabularyTerm(text: "Term\($0)") }
        let prompt = try? XCTUnwrap(VocabularyPrompt.promptText(for: terms, maxCharacters: 40))
        XCTAssertLessThanOrEqual((prompt ?? "").count, 41)   // budget + the final full stop
    }

    // MARK: - Decoding

    // MARK: - Throughput

    /// Not a functional test — a fixed-workload benchmark for the stop→inject budget: a
    /// 150-term vocabulary (plus alternatives) against a 120-word transcript, the size of a
    /// paragraph dictated in one breath. Prints ms per correction pass; the assertion is a
    /// generous ceiling so a pathological regression fails loudly instead of silently eating
    /// the latency budget.
    func testCorrectorThroughputOnALargeVocabulary() {
        var terms: [VocabularyTerm] = []
        for i in 0..<150 {
            terms.append(VocabularyTerm(
                text: "Zylophar\(i)ne",
                alternatives: ["zylo far \(i)", "silophar\(i)ne"]
            ))
        }
        let corrector = VocabularyCorrector(terms: terms)
        let words = (0..<120).map { "parola\($0 % 37)" }
        let transcript = words.joined(separator: " ") + ", con Zylophar3ne e silophar7ne."

        // Warm-up pass, then the timed passes.
        _ = corrector.correct(transcript)
        let clock = ContinuousClock()
        let iterations = 20
        let elapsed = clock.measure {
            for _ in 0..<iterations { _ = corrector.correct(transcript) }
        }
        let msPerPass = (Double(elapsed.components.seconds) * 1_000
            + Double(elapsed.components.attoseconds) / 1e15) / Double(iterations)
        print(String(format: "corrector: %.3f ms per 120-word pass at 150 terms", msPerPass))
        XCTAssertLessThan(msPerPass, 50, "corrector pass has regressed catastrophically")

        // The workload must actually exercise the matcher, or the number measures nothing.
        XCTAssertTrue(corrector.correct(transcript).contains("Zylophar7ne"))
    }

    /// A vocabulary file written by an older build must still decode; a `keyNotFound` here
    /// would silently wipe every word the user added.
    func testDecodesATermFileMissingNewerKeys() throws {
        let json = Data(#"[{"text":"Martino"}]"#.utf8)
        let terms = try JSONDecoder().decode([VocabularyTerm].self, from: json)
        XCTAssertEqual(terms.count, 1)
        XCTAssertEqual(terms[0].text, "Martino")
        XCTAssertTrue(terms[0].enabled)
        XCTAssertTrue(terms[0].alternatives.isEmpty)
    }
}
