import XCTest

/// The text steps between the engine and the paste, shared by a dictation and by a retry.
final class DictationTextTests: XCTestCase {
    private func finish(_ text: String, language: String = "it", spoken: [String] = ["it"],
                        commands: Bool = true) -> String {
        DictationText.finish(text, sessionLanguage: language, spokenLanguages: spoken, spokenCommands: commands)
    }

    // MARK: - Spoken line breaks at the edges

    func testALineBreakSpokenAtTheStartOrTheEndIsDelivered() {
        let standard = DictationPreferences(language: "it", capitalize: true, suffix: " ")
        XCTAssertEqual(standard.format(finish(" Caro Marco, a capo.")), "Caro Marco\n")
        XCTAssertEqual(standard.format(finish("A capo, secondo argomento.")), "\nSecondo argomento. ")
        XCTAssertEqual(standard.format(finish("A capo.")), "\n")
        XCTAssertEqual(standard.format(finish("Nuovo paragrafo")), "\n\n")
        XCTAssertEqual(standard.format(finish("Ciao Marco")), "Ciao Marco ")
    }

    func testBlanksOfTheEngineAreStillTrimmed() {
        XCTAssertEqual(finish(" \n Ciao \n"), "Ciao")
        XCTAssertEqual(finish(" \n "), "")
        XCTAssertEqual(finish(" Ciao a capo\n", commands: false), "Ciao a capo")
    }

    func testALineBreakAloneHasNoWords() {
        XCTAssertFalse(DictationText.hasWords(finish("a capo")))
        XCTAssertFalse(DictationText.hasWords(""))
        XCTAssertTrue(DictationText.hasWords("\nok"))
    }

    func testARevisionKeepsTheSpokenLineBreaks() {
        XCTAssertEqual(DictationText.restoringLineBreaks(of: "\nciao marco\n\n", around: "Ciao, Marco."),
                       "\nCiao, Marco.\n\n")
        XCTAssertEqual(DictationText.restoringLineBreaks(of: "ciao marco", around: "Ciao, Marco."), "Ciao, Marco.")
    }

    // MARK: - A retry reads like the dictation

    func testSpokenCommandsAreAppliedInTheRecordedLanguage() {
        XCTAssertEqual(finish("Ciao virgola come stai punto interrogativo"), "Ciao, come stai?")
        XCTAssertEqual(finish("Ciao virgola come stai", commands: false), "Ciao virgola come stai")
    }

    // MARK: - Short utterances

    func testAnExplicitLanguageDecidesWhatAShortPhraseWas() {
        XCTAssertEqual(finish("Thank you.", language: "auto"), "Grazie.")
        XCTAssertEqual(finish("Thank you.", language: "it"), "Grazie.")
        XCTAssertEqual(finish("Thank you.", language: "en"), "Thank you.")
        XCTAssertEqual(finish("Thank you.", language: "en-US"), "Thank you.")
        XCTAssertEqual(finish("Thank you.", language: "de"), "Danke.")
        XCTAssertEqual(finish("Thank you.", language: "it", spoken: ["it", "en"]), "Thank you.")
    }

    // MARK: - Capitals

    func testBrandsWithTheirOwnCapitalsAreLeftAlone() {
        XCTAssertEqual(SentenceCase.capitalizingFirst(" ciao a tutti"), " Ciao a tutti")
        XCTAssertEqual(SentenceCase.capitalizingFirst("élan"), "Élan")
        for text in ["iPhone nuovo", "eBay", "macOS 26", "", " ", "\"ciao"] {
            XCTAssertEqual(SentenceCase.capitalizingFirst(text), text)
        }
        XCTAssertEqual(finish("Primo a capo iPhone nuovo"), "Primo\niPhone nuovo")
    }
}
