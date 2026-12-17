# 002 — Dare al controller la misura vera della scheda «testo inserito»

- **Status**: TODO
- **Commit**: 7bf2d82
- **Severity**: HIGH
- **Category**: Interruptibility / correttezza dell'interazione (hit area e clamp)
- **Estimated scope**: 3 file, ~40 righe + 1 test
- **Sforzo**: S
- **Da eseguire per primo**: i piani 001 e 003 usano l'helper `PillGeometry.visibleSize` introdotto qui.

## Problem

In «Near Cursor» con «Show text after inserting», dopo un inserimento la pillola disegna la
scheda del testo (290×52, o 360×220 se espansa). La vista la misura giusta, il controller no:

```swift
// Sources/Dictari/Pill/PillView.swift:75-84 — current (passa insertedTranscript)
width: PillGeometry.visibleWidth(state: app.state, style: app.settings.data.pillStyle,
                                 isExpanded: app.pillExpanded, transcriptExpanded: app.transcriptExpanded,
                                 conversation: app.conversationPillLayout,
                                 insertedTranscript: app.insertedTranscriptVisible),
```

```swift
// Sources/Dictari/Pill/PillController.swift:352-373 — current (NON passa insertedTranscript)
private var visibleSize: CGSize {
    ...
    width: PillGeometry.visibleWidth(
        state: coordinator.state,
        style: coordinator.settings.data.pillStyle,
        isExpanded: coordinator.pillExpanded,
        transcriptExpanded: coordinator.transcriptExpanded,
        conversation: coordinator.conversationPillLayout
    ),
    ...
```

Quindi per `.success(.inserted)` il controller crede che la pillola sia 58×28
(`PillGeometry.insertedWidth`). Conseguenze, tutte visibili:

1. `updateInteractiveRegion()` (PillController.swift:375-383) imposta un rettangolo
   interattivo di 58×28: il pannello resta click-through su quasi tutta la scheda
   (`updateMousePassthrough`, :452-467). Copy e Close (a destra della scheda) non ricevono il clic.
2. L'hover-to-hold (`coordinator.pillPointerDidChange`, AppCoordinator.swift:2286) scatta solo
   nella striscia centrale: il puntatore sopra il testo non ferma il timer di 4 s.
3. `clampFrozenPanel` (:516-525) tiene sullo schermo un rettangolo di 58 pt: vicino al bordo
   destro/sinistro la scheda da 290 pt esce dallo schermo.

C'è anche una duplicazione: la stessa logica `shellSize`/`visibleSize` è scritta due volte
(PillView.swift:70-85 e PillController.swift:352-373), ed è così che una delle due è rimasta indietro.

## Target

Una sola funzione pura in `PillGeometry` che restituisce la misura disegnata, usata da
entrambi. Il controller osserva anche `insertedTranscriptVisible`.

```swift
// Sources/Dictari/Pill/PillGeometry.swift — dentro enum PillGeometry, dopo visibleHeight
/// The drawn size, for the view and the controller alike. Kept in one place because the
/// controller's hit area and clamp drifted from the view once (the inserted-text card).
static func visibleSize(
    state: DictationState,
    style: PillStyle,
    idleMenuExpanded: Bool,
    transcriptExpanded: Bool,
    conversation: ConversationPillLayout,
    insertedTranscript: Bool,
    writingVisible: Bool,
    writingExpanded: Bool
) -> CGSize {
    if writingVisible {
        return CGSize(width: expandedTranscriptWidth,
                      height: writingExpanded ? expandedTranscriptHeight : writingPromptHeight)
    }
    return CGSize(
        width: visibleWidth(state: state, style: style, isExpanded: idleMenuExpanded,
                            transcriptExpanded: transcriptExpanded, conversation: conversation,
                            insertedTranscript: insertedTranscript),
        height: visibleHeight(state: state, style: style, idleMenuExpanded: idleMenuExpanded,
                              transcriptExpanded: transcriptExpanded, conversation: conversation,
                              insertedTranscript: insertedTranscript)
    )
}
```

## Repo conventions to follow

- `PillGeometry` è la «tabella» condivisa da clamp, hit area e SwiftUI (commento in cima a
  PillGeometry.swift:3-4); è già compilato nel target di test host-less (project.yml:102).
- Esempio di test esistente da imitare: `InsertedTranscriptPolicyTests.testGeometryUsesTheTranscriptCard`
  in `Tests/PillGeometryTests.swift:416`.

## Steps

1. `Sources/Dictari/Pill/PillGeometry.swift`: aggiungi `visibleSize(...)` come sopra.
2. `Sources/Dictari/Pill/PillView.swift:70-85`: sostituisci il corpo di `shellSize` con
   ```swift
   PillGeometry.visibleSize(
       state: app.state, style: app.settings.data.pillStyle,
       idleMenuExpanded: app.pillExpanded, transcriptExpanded: app.transcriptExpanded,
       conversation: app.conversationPillLayout,
       insertedTranscript: app.insertedTranscriptVisible,
       writingVisible: app.pillWritingVisible, writingExpanded: app.pillWritingExpanded
   )
   ```
3. `Sources/Dictari/Pill/PillController.swift:352-373`: stesso corpo per `visibleSize`, con
   `coordinator.` al posto di `app.` e `insertedTranscript: coordinator.insertedTranscriptVisible`.
4. `Sources/Dictari/Pill/PillController.swift:268-277` (`observeVisibleGeometry`): aggiungi
   `_ = coordinator.insertedTranscriptVisible` dopo `_ = coordinator.conversationPillLayout`.
   Commento sopra la riga: `// The inserted-text receipt changes size without a state change of its own (setting, transcript).`
5. `Tests/PillGeometryTests.swift`, dentro `InsertedTranscriptPolicyTests`, aggiungi:
   ```swift
   func testVisibleSizeCarriesTheReceiptForTheController() {
       let size = PillGeometry.visibleSize(
           state: .success(.inserted), style: .compact, idleMenuExpanded: false,
           transcriptExpanded: false, conversation: .none, insertedTranscript: true,
           writingVisible: false, writingExpanded: false)
       XCTAssertEqual(size, CGSize(width: PillGeometry.transcriptWidth,
                                   height: PillGeometry.collapsedTranscriptHeight))
       let writing = PillGeometry.visibleSize(
           state: .success(.inserted), style: .compact, idleMenuExpanded: false,
           transcriptExpanded: false, conversation: .none, insertedTranscript: true,
           writingVisible: true, writingExpanded: true)
       XCTAssertEqual(writing, CGSize(width: PillGeometry.expandedTranscriptWidth,
                                      height: PillGeometry.expandedTranscriptHeight))
   }
   ```
   La classe è già in `CLASSES` di `scripts/ci-tests.sh`: nessuna modifica lì.

## Boundaries

- Non cambiare nessun valore di geometria, né `InsertedTranscriptPolicy`.
- Non toccare il follow del cursore (piano 001) né l'orb (piano 003).
- Se il codice non corrisponde agli estratti (drift dopo 7bf2d82), fermati e segnala.

## Verification

- **Mechanical**: `xcodegen generate` non serve (nessun file nuovo). `./scripts/ci-tests.sh` verde.
- **Feel check** (app con `./scripts/build-run.sh`, posizione «Near Cursor», «Show text after inserting» attivo):
  - detta in un campo di testo; quando compare la scheda, porta il puntatore sul testo: la
    scheda deve restare oltre i 4 s finché il puntatore è sopra.
  - clicca Copy e Close: rispondono al primo clic.
  - ripeti con il puntatore a 20 pt dal bordo destro dello schermo: la scheda resta tutta visibile.
- **Done when**: i tre controlli sopra passano e `PillView`/`PillController` non calcolano più la misura a mano.
