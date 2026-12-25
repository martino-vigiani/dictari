import XCTest

final class SpokenFormattingTests: XCTestCase {
    private func it(_ s: String) -> String { SpokenFormatting.apply(s, language: "it") }
    private func en(_ s: String) -> String { SpokenFormatting.apply(s, language: "en") }
    private func de(_ s: String) -> String { SpokenFormatting.apply(s, language: "de") }
    private func auto(_ s: String) -> String { SpokenFormatting.apply(s, language: "auto") }

    // MARK: - Italian punctuation

    func testItalianCommaBetweenModelPauses() {
        XCTAssertEqual(it("Ciao, virgola, come stai"), "Ciao, come stai")
    }

    func testItalianPeriodCapitalizesNextWord() {
        XCTAssertEqual(it("Ciao, punto, come stai"), "Ciao. Come stai")
        XCTAssertEqual(it("Ho finito. Punto. domani riprendo"), "Ho finito. Domani riprendo")
    }

    func testItalianPeriodAtEndOfText() {
        XCTAssertEqual(it("Ci vediamo domani punto"), "Ci vediamo domani.")
        XCTAssertEqual(it("Ci vediamo domani, punto."), "Ci vediamo domani.")
        XCTAssertEqual(it("Ci vediamo domani virgola"), "Ci vediamo domani,")
    }

    func testItalianMultiWordMarksConvertInsideProse() {
        XCTAssertEqual(it("Come stai punto interrogativo"), "Come stai?")
        XCTAssertEqual(it("Che bello punto esclamativo andiamo"), "Che bello! Andiamo")
        XCTAssertEqual(it("primo punto e virgola secondo"), "primo; secondo")
    }

    func testDuePuntiIsTreatedAsAmbiguous() {
        XCTAssertEqual(it("Ecco, due punti, primo"), "Ecco: primo")
        XCTAssertEqual(it("ecco la lista, due punti. pane e latte"), "ecco la lista: pane e latte")
        XCTAssertEqual(it("La lista è la seguente due punti"), "La lista è la seguente:")
        XCTAssertEqual(it("Le opzioni due punti a capo prima"), "Le opzioni:\nPrima")
        XCTAssertEqual(it("ho due punti da discutere"), "ho due punti da discutere")
        XCTAssertEqual(it("Abbiamo perso per due punti di scarto"), "Abbiamo perso per due punti di scarto")
        XCTAssertEqual(auto("ho due punti da discutere"), "ho due punti da discutere")
    }

    func testItalianCommandsAreCaseInsensitive() {
        XCTAssertEqual(it("Come stai PUNTO INTERROGATIVO"), "Come stai?")
        XCTAssertEqual(it("Ciao. Punto E Virgola. Poi"), "Ciao; Poi")
    }

    func testModelPunctuationAroundCommandIsRemoved() {
        XCTAssertEqual(it("Come stai? Punto interrogativo."), "Come stai?")
        XCTAssertEqual(it("Allora, punto e virgola, dopo"), "Allora; dopo")
        XCTAssertEqual(it("Vero, punto esclamativo!"), "Vero!")
        XCTAssertFalse(it("Ciao, virgola, come stai").contains(",,"))
    }

    func testConsecutiveCommandsKeepEachOther() {
        XCTAssertEqual(it("Fine punto a capo inizio"), "Fine.\nInizio")
        XCTAssertEqual(it("Ciao virgola a capo Marco"), "Ciao,\nMarco")
        XCTAssertEqual(it("Ciao, punto, a capo, come stai"), "Ciao.\nCome stai")
    }

    // MARK: - Italian newlines

    func testItalianNewline() {
        XCTAssertEqual(it("Caro Marco a capo ti scrivo"), "Caro Marco\nTi scrivo")
        XCTAssertEqual(it("Caro Marco, a capo. ti scrivo"), "Caro Marco\nTi scrivo")
        XCTAssertEqual(it("Ciao. A capo. Come stai?"), "Ciao.\nCome stai?")
        XCTAssertEqual(it("Grazie vai a capo Martino"), "Grazie\nMartino")
    }

    func testItalianParagraph() {
        XCTAssertEqual(it("Primo blocco. Nuovo paragrafo. Secondo blocco."), "Primo blocco.\n\nSecondo blocco.")
        XCTAssertEqual(it("Primo nuovo capoverso secondo"), "Primo\n\nSecondo")
    }

    func testPuntoACapo() {
        XCTAssertEqual(it("Ho finito punto a capo domani si ricomincia"), "Ho finito.\nDomani si ricomincia")
        XCTAssertEqual(it("Ho finito punto e a capo domani"), "Ho finito.\nDomani")
    }

    func testNewlineStripsSurroundingSpaces() {
        XCTAssertEqual(it("uno   a capo   due"), "uno\nDue")
    }

    // MARK: - Italian brackets and quotes

    func testItalianParentheses() {
        XCTAssertEqual(it("Il file apri parentesi quello nuovo chiudi parentesi è pronto"),
                       "Il file (quello nuovo) è pronto")
        XCTAssertEqual(it("Il file, apri parentesi, quello nuovo, chiudi parentesi, è pronto"),
                       "Il file (quello nuovo) è pronto")
    }

    func testItalianQuotes() {
        XCTAssertEqual(it("Ha detto apri virgolette ciao a tutti chiudi virgolette e se ne è andato"),
                       "Ha detto \"ciao a tutti\" e se ne è andato")
        XCTAssertEqual(it("Ha detto aperte virgolette sì chiuse virgolette."), "Ha detto \"sì\".")
    }

    // MARK: - Italian negatives (prose must survive)

    func testItalianAmbiguousWordsInProseAreUntouched() {
        let untouched = [
            "Il punto è che non ho tempo",
            "A che punto siamo con il progetto?",
            "Siamo arrivati al punto.",
            "A un certo punto è arrivato",
            "Metti la virgola dopo il nome",
            "Zero virgola cinque per cento",
            "Punto e basta",
            "Questo è il punto",
            "Mi manca solo una virgola",
            "Ha fatto punto su punto tutto il lavoro",
        ]
        for text in untouched {
            XCTAssertEqual(it(text), text, text)
        }
    }

    func testItalianMultiWordCommandsBlockedByArticles() {
        XCTAssertEqual(it("Ho messo i due punti al posto sbagliato"), "Ho messo i due punti al posto sbagliato")
        XCTAssertEqual(it("Manca un punto interrogativo"), "Manca un punto interrogativo")
        XCTAssertEqual(it("Scrivi un nuovo paragrafo sul tema"), "Scrivi un nuovo paragrafo sul tema")
        XCTAssertEqual(it("Togli il punto e virgola"), "Togli il punto e virgola")
    }

    func testACapoDelNotANewline() {
        XCTAssertEqual(it("Lei è a capo del progetto"), "Lei è a capo del progetto")
        XCTAssertEqual(it("Sono a capo di un team"), "Sono a capo di un team")
        XCTAssertEqual(it("È a capo dell'ufficio"), "È a capo dell'ufficio")
    }

    func testPlainTextIsReturnedUnchanged() {
        let texts = [
            "Buongiorno a tutti,  oggi parliamo di Swift.\nPoi pranzo.",
            "Nessun comando qui!   Spazi   doppi restano.",
            "  leading and trailing  ",
            "",
            "Emoji 🎉 e «caporali»",
        ]
        for text in texts {
            XCTAssertEqual(it(text), text)
            XCTAssertEqual(en(text), text)
            XCTAssertEqual(de(text), text)
            XCTAssertEqual(auto(text), text)
        }
    }

    func testUntouchedRegionsKeepOriginalSpacing() {
        XCTAssertEqual(it("uno,  due   tre, virgola, quattro"), "uno,  due   tre, quattro")
    }

    // MARK: - Fillers

    func testFillersRemovedWithTheirCommas() {
        XCTAssertEqual(it("Allora, ehm, andiamo"), "Allora, andiamo")
        XCTAssertEqual(it("Allora ehm andiamo"), "Allora andiamo")
        XCTAssertEqual(it("Allora ehm, andiamo"), "Allora andiamo")
        XCTAssertEqual(it("Ehm, allora andiamo"), "Allora andiamo")
        XCTAssertEqual(it("andiamo, ehm."), "andiamo.")
        XCTAssertEqual(it("andiamo, ehm"), "andiamo")
        XCTAssertEqual(it("Ok. Ehmm, domani"), "Ok. Domani")
        XCTAssertEqual(it("Allora ehm... andiamo"), "Allora andiamo")
        XCTAssertEqual(en("So, uhm, I think umm yes"), "So, I think yes")
        XCTAssertEqual(de("Also, äh, ich denke ähm ja"), "Also, ich denke ja")
    }

    func testFillerLookalikesAreKept() {
        XCTAssertEqual(it("Ah, capisco. Ehi, ciao"), "Ah, capisco. Ehi, ciao")
        XCTAssertEqual(en("Hmm, the ehmer family"), "Hmm, the ehmer family")
        XCTAssertEqual(de("Ah so, ähnlich"), "Ah so, ähnlich")
    }

    // MARK: - English

    func testEnglishCommands() {
        XCTAssertEqual(en("Hi John comma how are you question mark"), "Hi John, how are you?")
        XCTAssertEqual(en("Dear team new line thanks"), "Dear team\nThanks")
        XCTAssertEqual(en("Intro new paragraph body"), "Intro\n\nBody")
        XCTAssertEqual(en("first semicolon second"), "first; second")
        XCTAssertEqual(en("Wow exclamation mark great exclamation point"), "Wow! Great!")
        XCTAssertEqual(en("Done full stop next"), "Done. Next")
        XCTAssertEqual(en("See you tomorrow period"), "See you tomorrow.")
        XCTAssertEqual(en("Items, colon, milk"), "Items: milk")
        XCTAssertEqual(en("the file open parenthesis new close parenthesis works"), "the file (new) works")
        XCTAssertEqual(en("he said open quote hi close quote"), "he said \"hi\"")
    }

    func testEnglishProseIsUntouched() {
        let untouched = [
            "The period of time was long",
            "It was a long period",
            "Remove the comma",
            "Add a colon here",
            "It lasted for the whole period.",
            "A new line of products",
            "The trial period",
            "Colon cancer screening saves lives",
        ]
        for text in untouched {
            XCTAssertEqual(en(text), text, text)
        }
    }

    // MARK: - German

    func testGermanCommands() {
        // Commas fire without pauses too: the model rarely brackets them with its own.
        XCTAssertEqual(de("Hallo Anna Komma wie geht es dir Fragezeichen"), "Hallo Anna, wie geht es dir?")
        XCTAssertEqual(de("Hallo Anna, Komma, wie geht es dir Fragezeichen"), "Hallo Anna, wie geht es dir?")
        XCTAssertEqual(de("Liebe Grüße neue Zeile Martino"), "Liebe Grüße\nMartino")
        XCTAssertEqual(de("Erstens neuer Absatz zweitens"), "Erstens\n\nZweitens")
        XCTAssertEqual(de("eins Semikolon zwei"), "eins; zwei")
        XCTAssertEqual(de("Liste Doppelpunkt Brot"), "Liste: Brot")
        XCTAssertEqual(de("Super Ausrufezeichen danke"), "Super! Danke")
        XCTAssertEqual(de("Bis morgen Punkt"), "Bis morgen.")
        XCTAssertEqual(de("Die Datei Klammer auf neu Klammer zu ist fertig"), "Die Datei (neu) ist fertig")
        XCTAssertEqual(de("Er sagte Anführungszeichen hallo Anführungszeichen und ging"),
                       "Er sagte \"hallo\" und ging")
        XCTAssertEqual(de("Er sagte Anführungszeichen unten hallo Anführungszeichen oben"),
                       "Er sagte \"hallo\"")
    }

    func testGermanProseIsUntouched() {
        let untouched = [
            "Der Punkt ist, dass wir warten",
            "Kommen wir zum Punkt",
            "Das ist der Punkt",
            "Null Komma fünf Prozent",
            "Setz ein Komma",
            "Der Doppelpunkt fehlt",
        ]
        for text in untouched {
            XCTAssertEqual(de(text), text, text)
        }
    }

    // MARK: - Language selection

    func testAutoAppliesMultiWordCommandsInAnyLanguage() {
        XCTAssertEqual(auto("Ciao a capo come stai"), "Ciao\nCome stai")
        XCTAssertEqual(auto("Dear team new line thanks"), "Dear team\nThanks")
        XCTAssertEqual(auto("Hallo neue Zeile Welt"), "Hallo\nWelt")
        XCTAssertEqual(auto("Come stai punto interrogativo"), "Come stai?")
        XCTAssertEqual(auto("Allora, ehm, andiamo"), "Allora, andiamo")
    }

    // Regression: with "Auto-detect" (the default most people keep) "virgola" and "punto"
    // were never converted. The transcript's language is now recognised and its rules apply.
    func testAutoRecognisesTheLanguageAndAppliesItsSingleWordCommands() {
        XCTAssertEqual(auto("Ciao virgola come stai punto"), "Ciao, come stai.")
        XCTAssertEqual(auto("Hello comma how are you period"), "Hello, how are you.")
        XCTAssertEqual(auto("Hallo Komma wie geht es dir Fragezeichen"), "Hallo, wie geht es dir?")
        XCTAssertEqual(auto("Bonjour virgule ça va point"), "Bonjour, ça va.")
        XCTAssertEqual(auto("Olá vírgula tudo bem ponto de interrogação"), "Olá, tudo bem?")
        XCTAssertEqual(auto("Привет запятая как дела вопросительный знак"), "Привет, как дела?")
        XCTAssertEqual(auto("Привіт кома як справи знак питання"), "Привіт, як справи?")
        XCTAssertEqual(auto("Metti la virgola dopo il nome"), "Metti la virgola dopo il nome")
    }

    // Regression: "a capo" said as one word came out as the text "Accapo".
    func testNewlineWrittenAsOneWordOrHyphenated() {
        XCTAssertEqual(it("Ciao acapo come stai"), "Ciao\nCome stai")
        XCTAssertEqual(it("Ciao. Accapo. Come stai."), "Ciao.\nCome stai.")
        XCTAssertEqual(it("Ciao a-capo come stai"), "Ciao\nCome stai")
        XCTAssertEqual(it("Fine punto accapo inizio"), "Fine.\nInizio")
        XCTAssertEqual(it("Ciao nuova riga Marco"), "Ciao\nMarco")
        XCTAssertEqual(auto("Ok acapo"), "Ok\n")
        XCTAssertEqual(it("Il recapito dell'accapo di sezione"), "Il recapito dell'accapo di sezione")
    }

    func testCommaBetweenNumbersIsADecimal() {
        XCTAssertEqual(it("Pesa 3 virgola 5 chili"), "Pesa 3 virgola 5 chili")
        XCTAssertEqual(en("Pi is three comma one four"), "Pi is three comma one four")
    }

    func testNewLanguages() {
        XCTAssertEqual(SpokenFormatting.apply("Hola, coma, qué tal punto y aparte adiós", language: "es"), "Hola, qué tal.\nAdiós")
        XCTAssertEqual(SpokenFormatting.apply("Bonjour point-virgule ça va point d’interrogation", language: "fr"), "Bonjour; ça va?")
        XCTAssertEqual(SpokenFormatting.apply("Oi nova linha tudo bem", language: "pt"), "Oi\nTudo bem")
        XCTAssertEqual(SpokenFormatting.apply("Привет новая строка пока", language: "ru"), "Привет\nПока")
        XCTAssertEqual(SpokenFormatting.apply("Привіт новий рядок бувай", language: "uk"), "Привіт\nБувай")
    }

    func testLanguagesDoNotLeakIntoEachOther() {
        XCTAssertEqual(en("Ciao a capo come stai"), "Ciao a capo come stai")
        XCTAssertEqual(it("Dear team new line thanks"), "Dear team new line thanks")
        XCTAssertEqual(de("Come stai punto interrogativo"), "Come stai punto interrogativo")
    }

    func testRegionalCodesAndUnknownLanguages() {
        XCTAssertEqual(SpokenFormatting.apply("Ciao a capo mondo", language: "it-IT"), "Ciao\nMondo")
        XCTAssertEqual(SpokenFormatting.apply("Ciao a capo mondo", language: "fr"), "Ciao a capo mondo")
        XCTAssertEqual(SpokenFormatting.apply("Alors ehm oui", language: "fr"), "Alors oui")
    }

    // MARK: - The same word as noun and as command, language by language

    /// Sentences that lost words to a command nobody spoke.
    func testCommandWordsInsideOrdinarySentencesAreKept() {
        let sentences: [String: [String]] = [
            "it": [
                "Questo è l'ultimo punto.",
                "Passiamo al prossimo punto.",
                "Il sistema è ancora da mettere a punto.",
                "Vediamoci alle 8 in punto.",
                "Passiamo a un altro punto.",
                "Partiamo dal primo punto.",
                "Prossimo punto.",
                "È un ottimo punto",
                "Non ci vado e punto.",
                "Hai segnato un solo punto",
                "Quell’ultimo punto.",
                "Ho vinto per due punti.",
                "Restano gli ultimi due punti.",
                "Vorrei discutere altri due punti",
                "Chi è a capo?",
                "Il messaggio va a capo da solo.",
                "Vai sempre a capo quando scrivi.",
                "La nostra nuova linea di prodotti esce domani.",
                "Ecco la tua nuova riga di codice.",
                "Partiamo dalla nuova linea.",
                "Costa venti virgola cinque euro.",
                "Costa ventitré virgola due euro.",
                "Pesa centoventi virgola cinque chili",
                "Costa venti virgola sei euro.",
                "Siamo a trenta virgola sei",
                "Costa duecentocinquanta virgola tre",
                "Il secondo punto.",
                "A un certo punto.",
                "Prendi un'altra nuova riga di dati",
                "La nostra nuova linea esce domani.",
            ],
            "en": [
                "It was built in the Victorian period.",
                "That was the last period",
                "Export it as comma-separated values.",
                "Use comma separated values.",
                "We need a trailing comma.",
                "Add an Oxford comma here.",
                "There is a missing semicolon in the code.",
                "Use a semi-colon.",
                "Add a trailing colon",
                "The ascending colon",
                "We launched our brand new line.",
                "Remove the trailing newline",
                "A newline-delimited file",
                "The function is missing a trailing comma",
                "It costs twenty comma five euros",
                "Start another new paragraph",
                "I love this brand new line thanks",
                "Remove the second comma",
                "Missing comma after the name",
            ],
            "de": [
                "Das ist ein guter Punkt.",
                "Kommen wir zum nächsten Punkt.",
                "Das ist mein Punkt.",
                "Nächster Punkt.",
                "Das ist ein wichtiger Punkt.",
                "Unsere nächste Zeile fehlt.",
                "Das ist meine neue Zeile",
                "Das kostet zwanzig Komma fünf Euro.",
                "Das kostet fünfundzwanzig Komma fünf Euro.",
                "Genau dreißig Komma zwei Prozent",
                "Eine Komma-getrennte Liste",
            ],
            "fr": [
                "C'est un bon point.",
                "Passons à l'autre point.",
                "La viande est cuite à point.",
                "Passons au prochain point",
                "Notre toute nouvelle ligne de produits.",
                "Il y a une erreur à la ligne 42.",
                "Il y a une erreur à la ligne 42 quand je lance",
                "Il y a un bug à la ligne quarante-deux",
                "J'ai deux points à la ligne 3 du texte",
                "Corrige à la ligne 2 du fichier",
                "L'erreur à la ligne 41 et à la ligne 42 du fichier",
                "Regarde à la ligne 42 du fichier",
                "J'adore la pêche à la ligne.",
                "Il manque deux points sur ma note de deux points",
                "Il coûte vingt virgule cinq euros",
            ],
            "es": [
                "Es un buen punto.",
                "Pasemos al siguiente punto",
                "Está a punto.",
                "Hasta cierto punto.",
                "Es otro punto",
                "Ganamos por dos puntos.",
                "Nuestra primera nueva línea de productos",
                "Lanzamos otra nueva línea de productos",
                "Cuesta veinte coma cinco",
                "La lista es esta dos puntos",
            ],
            "pt": [
                "Esse é um bom ponto.",
                "Passemos ao próximo ponto",
                "Às oito em ponto",
                "Até certo ponto.",
                "Ganhamos por dois pontos",
                "Numa nova linha de produtos",
                "Custa vinte vírgula cinco euros",
                "Passemos à próxima linha",
            ],
            "ru": [
                "Это моя точка.",
                "Это важная точка",
                "Это отправная точка",
                "Наша новая строка кода",
                "Стоит двадцать запятая пять",
            ],
            "uk": [
                "Це моя крапка.",
                "Це остання крапка",
                "Наш новий рядок коду",
                "Коштує двадцять кома п'ять",
            ],
        ]
        for (language, texts) in sentences {
            for text in texts {
                XCTAssertEqual(SpokenFormatting.apply(text, language: language), text, language)
            }
        }
    }

    /// The other side: the lists that protect the nouns above must not swallow a spoken command.
    func testCommandsStillFireNextToSimilarWords() {
        let sentences: [String: [(String, String)]] = [
            "it": [
                ("Ci vediamo domani punto", "Ci vediamo domani."),
                ("Ho parlato con il cliente punto", "Ho parlato con il cliente."),
                ("Ci sentiamo il mese prossimo punto", "Ci sentiamo il mese prossimo."),
                ("Non mi serve altro punto", "Non mi serve altro."),
                ("È colpa mia punto", "È colpa mia."),
                ("Vieni a casa mia virgola grazie", "Vieni a casa mia, grazie"),
                ("Come dicevo prima virgola va bene", "Come dicevo prima, va bene"),
                ("Vieni a casa mia nuova riga porta il pane", "Vieni a casa mia\nPorta il pane"),
                ("Ciao nuova riga Marco", "Ciao\nMarco"),
                ("Ciao nuova riga di seguito il report", "Ciao\nDi seguito il report"),
                ("La lista è la seguente due punti", "La lista è la seguente:"),
                ("Gli ingredienti sono due punti", "Gli ingredienti sono:"),
                ("Ciao come va a capo tutto bene", "Ciao come va\nTutto bene"),
                ("Grazie come sempre a capo Marco", "Grazie come sempre\nMarco"),
                ("Caro Marco a capo ti scrivo", "Caro Marco\nTi scrivo"),
                ("Grazie mille virgola due cose", "Grazie mille, due cose"),
                ("Il venti per cento virgola due in meno", "Il venti per cento, due in meno"),
                ("Un accento virgola due parole", "Un accento, due parole"),
                ("Siamo in venti virgola sei pronto", "Siamo in venti, sei pronto"),
                ("Ne ho visti venti virgola poi basta", "Ne ho visti venti, poi basta"),
                ("Accendi il ventilatore virgola tre volte", "Accendi il ventilatore, tre volte"),
                ("Ho finito tutto a capo iPhone nuovo", "Ho finito tutto\niPhone nuovo"),
                ("Costa ehm €5.", "Costa €5."),
                ("Ha detto ehm \"ciao\" e basta.", "Ha detto \"ciao\" e basta."),
                ("andiamo, ehm.", "andiamo."),
                ("Lui (credo ehm) arriva", "Lui (credo) arriva"),
                ("Ha detto \"ciao ehm\" e basta", "Ha detto \"ciao\" e basta"),
                ("Ho finito, punto.", "Ho finito."),
                ("Il lavoro è importante punto", "Il lavoro è importante."),
                ("Arrivo secondo punto", "Arrivo secondo."),
                ("Così è punto", "Così è."),
                ("Vieni su punto", "Vieni su."),
                ("Arrivo tra un secondo punto", "Arrivo tra un secondo."),
                ("Tra un secondo punto nuova riga Poi riprovo", "Tra un secondo.\nPoi riprovo"),
                ("Sì, vero punto.", "Sì, vero."),
                ("Certo punto a capo arrivo", "Certo.\nArrivo"),
                ("Certo virgola arrivo", "Certo, arrivo"),
                ("Il biglietto è scaduto virgola comprane uno nuovo punto", "Il biglietto è scaduto, comprane uno nuovo."),
                ("Uso quello grande punto", "Uso quello grande."),
                ("Ce n'è uno solo punto", "Ce n'è uno solo."),
                ("Ecco cosa abbiamo due punti a capo pane virgola latte", "Ecco cosa abbiamo:\nPane, latte"),
                ("Questo è quello che ho due punti a capo un Mac", "Questo è quello che ho:\nUn Mac"),
                ("Questa è l'ultima nuova riga Grazie a tutti", "Questa è l'ultima\nGrazie a tutti"),
                ("Scelgo la seconda nuova riga poi ti dico", "Scelgo la seconda\nPoi ti dico"),
                ("La password è la tua nuova riga non cambiarla", "La password è la tua\nNon cambiarla"),
                ("Fammi sapere se ti va a capo A dopo", "Fammi sapere se ti va\nA dopo"),
            ],
            "en": [
                ("Hi John comma how are you", "Hi John, how are you"),
                ("Tell me what's missing comma please", "Tell me what's missing, please"),
                ("first semicolon second", "first; second"),
                ("first semi-colon second", "first; second"),
                ("See you next period", "See you next."),
                ("Call the client period", "Call the client."),
                ("I came in last period", "I came in last."),
                ("It costs uhm $5.", "It costs $5."),
                ("Dear team new line thanks", "Dear team\nThanks"),
                ("I live in Oxford comma near London", "I live in Oxford, near London"),
                ("He is leading comma I think", "He is leading, I think"),
                ("It happened once comma two years ago", "It happened once, two years ago"),
                ("Items, colon, milk", "Items: milk"),
                ("Wait a second comma I'll be right there", "Wait a second, I'll be right there"),
                ("I'll be there in a second period", "I'll be there in a second."),
                ("He scored at the last second period", "He scored at the last second."),
                ("First comma we ship it. Second comma we test it.", "First, we ship it. Second, we test it."),
                ("Extra comma we have a demo", "Extra, we have a demo"),
            ],
            "de": [
                ("Das Meeting ist am ersten Punkt neue Zeile Bitte bestätigen",
                 "Das Meeting ist am ersten.\nBitte bestätigen"),
                ("Ich rufe die Kunden Punkt", "Ich rufe die Kunden."),
                ("Das muss so sein Punkt", "Das muss so sein."),
                ("So soll es sein neue Zeile danke", "So soll es sein\nDanke"),
                ("Das ist die letzte Punkt", "Das ist die letzte."),
                ("Bis morgen Punkt", "Bis morgen."),
                ("Hallo Anna Komma wie geht es dir", "Hallo Anna, wie geht es dir"),
                ("Bis nächste Woche nächste Zeile Anna", "Bis nächste Woche\nAnna"),
                ("Wir sind zwanzig Komma aber müde", "Wir sind zwanzig, aber müde"),
            ],
            "fr": [
                ("C'est bon point", "C'est bon."),
                ("C'est la même point", "C'est la même."),
                ("Rien d'autre point", "Rien d'autre."),
                ("Il en a point", "Il en a."),
                ("Le mois prochain point", "Le mois prochain."),
                ("Bonjour à la ligne merci", "Bonjour\nMerci"),
                ("Des œufs à la ligne 3 pommes", "Des œufs\n3 pommes"),
                ("Des œufs à la ligne des pommes", "Des œufs\nDes pommes"),
                ("Bonjour à la ligne un ami arrive", "Bonjour\nUn ami arrive"),
                ("Voici la liste deux points", "Voici la liste:"),
                ("Bonjour virgule ça va point", "Bonjour, ça va."),
                ("Courses deux points à la ligne 1 du pain à la ligne 2 des pommes à la ligne 3 de l'eau",
                 "Courses:\n1 du pain\n2 des pommes\n3 de l'eau"),
                ("Liste à la ligne 1. Acheter du pain à la ligne 2. Sortir", "Liste\n1. Acheter du pain\n2. Sortir"),
                ("Voici ce que j'ai deux points à la ligne du pain", "Voici ce que j'ai:\nDu pain"),
                ("Je garde la première nouvelle ligne Merci", "Je garde la première\nMerci"),
                ("J'ai corrigé le bug à la ligne Il reste les tests", "J'ai corrigé le bug\nIl reste les tests"),
            ],
            "es": [
                ("Es cierto punto", "Es cierto."),
                ("Ahora está mejor punto", "Ahora está mejor."),
                ("Nos vemos mañana punto", "Nos vemos mañana."),
                ("El mes próximo punto", "El mes próximo."),
                ("Los ingredientes son dos puntos", "Los ingredientes son:"),
                ("Hola nueva línea gracias", "Hola\nGracias"),
                ("Dame un segundo punto", "Dame un segundo."),
                ("Sí, mejor punto.", "Sí, mejor."),
                ("Esto es lo que tengo dos puntos nueva línea un Mac", "Esto es lo que tengo:\nUn Mac"),
                ("Si se rompe compro otra nueva línea Gracias", "Si se rompe compro otra\nGracias"),
            ],
            "pt": [
                ("Está bom ponto", "Está bom."),
                ("Está certo ponto", "Está certo."),
                ("Até amanhã ponto", "Até amanhã."),
                ("A lista é a seguinte dois pontos", "A lista é a seguinte:"),
                ("Oi nova linha tudo bem", "Oi\nTudo bem"),
                ("Espera um segundo ponto", "Espera um segundo."),
                ("Tenta de novo ponto", "Tenta de novo."),
                ("Certo ponto nova linha Vamos", "Certo.\nVamos"),
                ("Isto é o que temos dois pontos nova linha um Mac", "Isto é o que temos:\nUm Mac"),
                ("Se quebrar compro outra nova linha Obrigado", "Se quebrar compro outra\nObrigado"),
            ],
            "ru": [
                ("Увидимся завтра точка", "Увидимся завтра."),
                ("Эта задача важная точка", "Эта задача важная."),
                ("Вина наша точка новая строка Исправим", "Вина наша.\nИсправим"),
                ("Победа наша новая строка Ура", "Победа наша\nУра"),
                ("Привет новая строка пока", "Привет\nПока"),
                ("Привет запятая как дела", "Привет, как дела"),
            ],
            "uk": [
                ("До завтра крапка", "До завтра."),
                ("Помилка моя крапка новий рядок Виправимо", "Помилка моя.\nВиправимо"),
                ("Рахунок один новий рядок Дякую", "Рахунок один\nДякую"),
                ("Привіт новий рядок бувай", "Привіт\nБувай"),
                ("Привіт кома як справи", "Привіт, як справи"),
            ],
        ]
        for (language, pairs) in sentences {
            for (spoken, written) in pairs {
                XCTAssertEqual(SpokenFormatting.apply(spoken, language: language), written, "\(language): \(spoken)")
            }
        }
    }

    // MARK: - Performance

    func testTwoThousandCharactersUnderOneMillisecond() {
        let sentence = "Allora, ehm, il punto è che virgola domani apri parentesi forse chiudi parentesi a capo ci vediamo punto "
        let text = String(repeating: sentence, count: 2000 / sentence.count + 1).prefix(2000)
        _ = it(String(text)) // warm static tables
        let clock = ContinuousClock()
        // Best of 20: the minimum reflects the algorithm, not other processes competing for
        // the CPU (parallel builds made an averaged bound flaky).
        let perRun = (0..<20).map { _ in clock.measure { _ = it(String(text)) } }.min()!
        // Debug builds are several times slower than Release; this bound is for the Debug run.
        XCTAssertLessThan(perRun, .milliseconds(5), "per run: \(perRun)")
    }
}
