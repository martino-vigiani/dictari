# 003 — L'orb resta un disco: in ingresso, in uscita, in trascrizione; e mostra «stop» all'hover

- **Status**: TODO
- **Commit**: 7bf2d82
- **Severity**: HIGH
- **Category**: Physicality & origin / Purpose (affordance)
- **Estimated scope**: 5 file, ~90 righe; test esistenti da aggiornare
- **Sforzo**: M
- **Dipende da**: 002 (usa `PillGeometry.visibleSize`)

Richiesta di Martino: con lo stile «Orb» la pillola deve restare un disco anche durante la
dettatura. Oggi è un disco solo a riposo e in ascolto; nei passaggi si deforma in capsula.

## Problem

### A. Ingresso e uscita passano dalla capsula 62×26
```swift
// Sources/Dictari/Pill/PillView.swift:87-91 — current
// A hidden presentation rests at the small capsule, so first appearance grows from its
// anchor and dismissal contracts there before the window disappears.
private var renderedSize: CGSize {
    app.pillVisible ? shellSize : CGSize(width: PillGeometry.idleWidth, height: 26)
}
```
Con lo stile orb (38×38) l'ingresso parte da una capsula 62×26 (raggio 13) e diventa disco con
la spring `Motion.morph`; l'uscita fa il contrario. In più `PillMorphingSurface` ritaglia il
contenuto alla forma animata (PillView.swift:566-570), quindi il Canvas dell'orb è tagliato a
26 pt di altezza per tutta la transizione. Per gli altri stili la capsula di riposo è una scelta
documentata (il commento sopra): non va cambiata.

### B. In trascrizione l'orb diventa una capsula 70×28
```swift
// Sources/Dictari/Pill/PillGeometry.swift:54-55 — current
case .transcribing:
    return style == .expanded ? expandedTranscribingWidth : transcribingWidth
```
```swift
// Sources/Dictari/Pill/PillGeometry.swift:87-89 — current
case .transcribing, .success(.inserted), .success(.pastedUnverified),
     .success(.submitFailed), .error:
    return 28
```
```swift
// Sources/Dictari/Pill/PillView.swift:371-386 — current
private var dotsPill: some View {
    HStack(spacing: 8) {
        PillProcessingIndicator(isRevising: app.isRevising, isActive: app.pillVisible)
            .frame(width: app.isRevising ? 38 : 24, height: 16)
    ...
    .frame(width: isExpandedStyle ? PillGeometry.expandedTranscribingWidth : PillGeometry.transcribingWidth,
           height: 28)
```

### C. Il disco in ascolto non dice che un clic lo ferma
```swift
// Sources/Dictari/Pill/PillView.swift:177-184 — current
if app.state.isActive {
    // No ✕ on a disc: Escape cancels, as it does in every style.
    Button { app.stopDictation() } label: { orbArtwork }
        ...
        .help("Finish (click) · Cancel (Esc)")
```
`.help` non compare in un pannello che non diventa mai key, con Dictari inattiva (il pannello è
`NonActivatingPanel`, PillController.swift:13-15). Senza un segnale visivo il disco sembra solo
un indicatore. L'hover SwiftUI non è affidabile qui (commento in PillController.swift:448-451):
il segnale di hover va preso dal controller.

## Target

1. Con stile `.orb` la forma di riposo (pillola nascosta) è il disco `orbWidth × orbWidth`.
   Gli stili `.compact` e `.expanded` restano invariati (capsula 62×26).
2. Con stile `.orb`, `.transcribing` misura `orbWidth × orbWidth` e mostra l'indicatore di
   elaborazione dentro il disco (puntini 24×16; «revising» 26×16).
3. In `.listening` con stile orb, quando il puntatore è sopra il disco, le barre lasciano il
   posto a un quadrato di stop: lato **12 pt** (≈ 0.32 × diametro), raggio **3 pt**,
   `Mono.pillOn(0.95)`. Passaggio con smoothing esponenziale τ = **0.035 s** (≈ 140 ms),
   barre in dissolvenza (opacità 1 − mix), quadrato in dissolvenza e scala 0.9 → 1.
   Con Riduci movimento: scambio istantaneo.

## Repo conventions to follow

- Dimensioni solo in `PillGeometry` (commento PillGeometry.swift:3-4).
- `OrbView` disegna tutto in un unico Canvas, senza allocazioni per frame e con smoothing basato
  sul tempo (OrbView.swift:7-13, 56-60, 116-118): il crossfade va fatto lì dentro, non con
  overlay SwiftUI che si sovrappongono al disco.
- Colori solo da `Mono.*` (docs/DEVELOPMENT.md:162).

## Steps

1. **Geometria** (`Sources/Dictari/Pill/PillGeometry.swift`)
   - :54-55 →
     ```swift
     case .transcribing:
         // The orb stays a disc for the whole dictation; the dots fit inside it.
         if style == .orb { return orbWidth }
         return style == .expanded ? expandedTranscribingWidth : transcribingWidth
     ```
   - In `visibleHeight`, prima del `case .transcribing, .success(.inserted), ...` (:87), aggiungi
     ```swift
     case .transcribing where style == .orb:
         return orbWidth
     ```
   - Aggiungi
     ```swift
     /// The shape a hidden pill rests at: entrance grows from it, dismissal contracts to it.
     /// The orb rests as its own disc, so it never passes through a capsule.
     static func restingSize(style: PillStyle) -> CGSize {
         style == .orb ? CGSize(width: orbWidth, height: orbWidth) : CGSize(width: idleWidth, height: 26)
     }
     ```
2. **PillView** (`Sources/Dictari/Pill/PillView.swift`)
   - :87-91 → `app.pillVisible ? shellSize : PillGeometry.restingSize(style: app.settings.data.pillStyle)`;
     aggiorna il commento: «…rests at its resting shape (the capsule, or the orb's own disc)…».
   - `dotsPill` (:371-389): se `isOrb`, ritorna
     ```swift
     PillProcessingIndicator(isRevising: app.isRevising, isActive: app.pillVisible)
         .frame(width: app.isRevising ? 26 : 24, height: 16)
         .frame(width: PillGeometry.orbWidth, height: PillGeometry.orbWidth)
         .accessibilityElement(children: .ignore)
         .accessibilityLabel(app.isRevising ? "Revising text on your Mac" : "Transcribing")
     ```
     altrimenti il corpo attuale.
   - `orbArtwork` (:192-197): passa `showsStop: app.state == .listening && app.pillPointerInside`
     a `OrbView`.
3. **Segnale di hover osservabile** (`Sources/Dictari/Core/AppCoordinator.swift`)
   - Proprietà: `/// The pointer is over the drawn pill. From the controller's boundary check, because SwiftUI hover is unreliable in a panel that is click-through most of the time.`
     `private(set) var pillPointerInside = false`
   - In `pillPointerDidChange(inside:)` (:2286) prima riga: `if pillPointerInside != inside { pillPointerInside = inside }`.
   - Nuovo metodo `func clearPillPointer() { if pillPointerInside { pillPointerInside = false } }`
     con commento: «Hiding resets hover without touching the auto-hide, which `pillPointerDidChange` would re-arm.»
   - `Sources/Dictari/Pill/PillController.swift:418` (`stopPointerTracking`): dopo
     `pointerInside = false` aggiungi `coordinator.clearPillPointer()`.
4. **OrbView** (`Sources/Dictari/Pill/OrbView.swift`)
   - Nuovo parametro `var showsStop: Bool = false`.
   - `OrbSmoothing`: aggiungi `var stopMix: CGFloat = 0`.
   - In `draw`, dopo il calcolo di `dt`:
     ```swift
     // Hovering the listening disc turns its bars into a stop mark: the click finishes.
     let stopTarget: CGFloat = showsStop && isActive ? 1 : 0
     let stopK: CGFloat = reduceMotion ? 1 : 1 - exp(-dt / 0.035)
     smoothing.stopMix += (stopTarget - smoothing.stopMix) * min(1, stopK)
     let stopMix = smoothing.stopMix
     ```
   - Barre: `shading` con opacità `(isActive ? 0.95 : 0.4) * (1 - stopMix)`.
   - Dopo `context.fill(bars, ...)`:
     ```swift
     if stopMix > 0.01 {
         let side = diameter * 0.32 * (0.9 + 0.1 * stopMix)
         let stop = Path(roundedRect: CGRect(x: center.x - side / 2, y: center.y - side / 2,
                                             width: side, height: side),
                         cornerRadius: 3)
         context.fill(stop, with: .color(tint.opacity(0.95 * stopMix)))
     }
     ```
     (`Path(roundedRect:cornerRadius:)` alloca un path solo durante l'hover, accettabile; se vuoi
     zero allocazioni, riusa un path memorizzato in `OrbSmoothing`.)
5. **Test** (`Tests/PillGeometryTests.swift`)
   - In `testVisibleWidthMapsEveryStateAndStyle` (:20-82, blocco transcribing intorno a :51-58)
     l'atteso per `.orb` diventa `PillGeometry.orbWidth`.
   - In `testVisibleHeightMapsEveryStateAndStyle`, il ciclo a :144-161 controlla altezza 28 per
     `.transcribing` in ogni stile: cambia l'atteso in
     `state == .transcribing && style == .orb ? PillGeometry.orbWidth : 28`.
   - Nuovo test:
     ```swift
     func testOrbRestsAsADiscAndOtherStylesAsTheCapsule() {
         XCTAssertEqual(PillGeometry.restingSize(style: .orb),
                        CGSize(width: PillGeometry.orbWidth, height: PillGeometry.orbWidth))
         XCTAssertEqual(PillGeometry.restingSize(style: .compact), CGSize(width: 62, height: 26))
         XCTAssertEqual(PillGeometry.restingSize(style: .expanded), CGSize(width: 62, height: 26))
     }
     ```
   `PillGeometryTests` è già in `CLASSES` di `scripts/ci-tests.sh`.

## Boundaries

- Non cambiare la forma di riposo di `.compact`/`.expanded` (decisione documentata in PillView.swift:87-88).
- Non aggiungere ✕ all'orb: Esc annulla (commento PillView.swift:178). Non toccare `listeningPill`.
- Risultati ed errori con stile orb restano capsule/schede (PillView.swift:16): solo idle,
  listening e transcribing sono dischi.
- Non cambiare le spring (`Motion.*`): è il piano 004.
- Se il codice non corrisponde agli estratti, fermati e segnala.

## Verification

- **Mechanical**: `./scripts/ci-tests.sh` verde; `./scripts/build-run.sh` compila.
- **Feel check** (Impostazioni › stile «Orb»; prova sia «Bottom Center» sia «Near Cursor»):
  - con «Always show pill» spento, avvia una dettatura: il disco compare da piccolo a pieno
    (scala + opacità) senza mai allungarsi in orizzontale; finendo, si ritira come disco.
  - durante la trascrizione resta un disco con i tre puntini dentro; con la revisione attiva le
    tre righe stanno dentro il disco senza toccare il bordo.
  - in ascolto, porta il puntatore sul disco: le barre diventano un quadrato in ~140 ms; esci e
    tornano le barre. Clic: la dettatura finisce.
  - registra lo schermo e scorri frame per frame l'ingresso: nessun frame con contenuto tagliato
    sopra/sotto.
  - con «Riduci movimento»: niente scala, il quadrato appare/sparisce di colpo.
- **Done when**: con stile orb nessun frame di ingresso/ascolto/trascrizione/uscita mostra una
  forma non circolare, e lo stop all'hover funziona.
