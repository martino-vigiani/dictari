# Piani di movimento — Dictari (wf-fix, step 2/5)

Audit `improve-animations` su `Sources/Dictari/Pill`, `Sources/Dictari/Settings`,
`Sources/Dictari/MenuBar`, `Core/DesignTokens.swift`, commit `7bf2d82`. Input: due audit
precedenti (review-animations, emil-design-eng) e quanto lasciato dallo step 1, ognuno
riverificato sul codice attuale.

Contesto: app macOS nella barra dei menu, SwiftUI + AppKit. La pillola è un `NSPanel` mai key,
monocromo. Superficie ad altissima frequenza (decine di dettature al giorno): niente rimbalzi,
tutto interrompibile.

## Piani

| # | Titolo | Gravità | Sforzo | Stato | File principali |
| --- | --- | --- | --- | --- | --- |
| 001 | [Near Cursor: follow fluido, dwell freeze, riaggancio, clamp animato](001-near-cursor-follow.md) | HIGH | L | TODO | PillController.swift, PillGeometry.swift, Tests/PillCursorFollowTests.swift (nuovo), scripts/ci-tests.sh |
| 002 | [Misura vera della scheda «testo inserito» nel controller](002-inserted-card-hit-area.md) | HIGH | S | TODO | PillGeometry.swift, PillView.swift, PillController.swift, Tests/PillGeometryTests.swift |
| 003 | [L'orb resta un disco + stop all'hover](003-orb-stays-a-disc.md) | HIGH | M | TODO | PillGeometry.swift, PillView.swift, OrbView.swift, AppCoordinator.swift, PillController.swift, Tests/PillGeometryTests.swift |
| 004 | [Guscio della pillola: niente rimbalzo, ingresso 0.95, crossfade in ordine](004-pill-shell-motion.md) | MEDIUM | S | TODO | DesignTokens.swift, PillView.swift |
| 005 | [Conferma «Copiato» coerente e token nei bottoni della pillola](005-pill-copy-feedback.md) | MEDIUM | S | TODO | TranscriptPillView.swift, WritingPillView.swift, Models.swift |

## Ordine consigliato

1. **002** — bug vero (Copy/Close della scheda non cliccabili, hover-to-hold rotto) e introduce
   `PillGeometry.visibleSize`, usato da 001 e 003. Piccolo.
2. **001** — la richiesta principale di Martino («migliorabile soprattutto quando si ferma»).
3. **003** — la seconda richiesta (l'orb deve restare un disco).
4. **004** — rifinitura del guscio; tocca le stesse righe di PillView di 003, quindi dopo.
5. **005** — indipendente, si può fare in parallelo a qualsiasi altro.

Dipendenze: 001 → 002; 003 → 002; 004 dopo 003 (stesse righe). 005 nessuna.

## Finding verificati ma non pianificati (LOW, o fuori dalle richieste)

- `MenuBarController.swift:144-147,186-201` — «respiro» dell'icona di caricamento: scambio secco
  0.20↔0.55 ogni 1.6 s, ignora Riduci movimento. LOW (stato raro).
- `MenuBarController.swift:154-155` vs `:164` — icona idle e listening identiche (`waveform`).
  Reale, ma è iconografia, non movimento.
- `TranscriptPillView.swift:169-216` — hover delle azioni via `.onHover` SwiftUI, che
  PillController.swift:448-451 dichiara inaffidabile nel pannello. Possibile hover bloccato al
  bordo; non dimostrabile dal codice, serve una prova manuale. Il cursore invece è bilanciato:
  `PointingHandCursorModifier` fa `pop` anche in `onDisappear` (:234-239), quindi «push senza pop»
  è sbagliato.
- Scale di pressione diverse (0.95, 0.92, 0.985, 0.94, 0.97) e hover mancante su capsula idle/menu:
  consolidamento LOW.
- `Shared/MonoControls.swift` (toggle, righe, hover che scurisce), `DashboardView.swift:495`,
  `HistoryTableView.swift:74`, `SettingsSearchUI.swift:90`, `MediaLibraryView.swift:169`:
  Impostazioni, frequenza bassa; LOW.
- Tooltip con «Esc» fisso mentre la scorciatoia è configurabile (PillView.swift:184,
  TranscriptPillView.swift:74): testo, non movimento.

## Scartati

- **Espansione della scheda senza transazione** (`AppCoordinator.toggleTranscriptExpansion`):
  il cambio di misura passa da `renderedSize`, che ha già `.animation(…, value: renderedSize)` in
  PillView.swift:31 sopra tutto il contenuto. Già animata.
- **Ingresso/uscita a capsula per tutti gli stili**: per Compact/Expanded la capsula di riposo è
  una scelta documentata (PillView.swift:87-88). Corretto solo per l'orb (piano 003).
- **Cambiare `Motion.morph`/`Motion.appear` direttamente**: li usa anche l'onboarding, dove il
  rimbalzo è voluto. Il piano 004 aggiunge token dedicati alla pillola.
- Duplicati uniti: follow 120 Hz + teletrasporto + dwell (review 2/3/4, emil 1) e clamp animato
  (review 5) → 001; forma dell'orb (review 1/8) + affordance di stop (emil 2) → 003; spring e
  scala d'ingresso (review 6/10/11/7/14, emil 5/6) → 004; conferma copia (review 13, emil 8/9) → 005.

## Nuovo, non presente negli audit precedenti

- `PillController.visibleSize` (:352-373) non passa `insertedTranscript`: hit area e clamp della
  scheda «testo inserito» sono quelli di una pillola 58×28 (piano 002).
