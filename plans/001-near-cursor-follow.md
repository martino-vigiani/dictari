# 001 — Near Cursor: seguire fluido, fermarsi quando il puntatore si ferma, riagganciare senza salti

- **Status**: TODO
- **Commit**: 7bf2d82
- **Severity**: HIGH
- **Category**: Interruptibility / Performance / Physicality
- **Estimated scope**: 3 file + 1 file di test nuovo, ~180 righe
- **Sforzo**: L
- **Dipende da**: 002 (usa la misura giusta della pillola nel clamp)

Richiesta di Martino: la pillola che segue il mouse è «migliorabile, soprattutto quando si ferma».
Il piano copre quattro difetti dello stesso meccanismo; vanno fatti insieme perché toccano tutti
`followCursor`.

## Problem

### A. Il follow va a scatti sugli schermi a 120 Hz
```swift
// Sources/Dictari/Pill/PillController.swift:401-404 — current
let timer = DispatchSource.makeTimerSource(queue: .main)
// 60 Hz keeps both cursor following and the click-through boundary ahead of a normal
// mouse click. The panel property is written only when the boundary is crossed.
timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
```
Un timer a 16 ms (±4) non è allineato al refresh: su ProMotion il cursore si muove a 120 Hz e la
pillola a ~60 Hz irregolari, quindi «trema» dietro al puntatore.

### B. Quando il puntatore si ferma, la pillola resta irraggiungibile
```swift
// Sources/Dictari/Pill/PillGeometry.swift:142-164 — current
/// "Near Cursor" keeps the pill just above the pointer, so the pointer can never reach it: the
/// pill moves away as fast as the user approaches. ...
case .idle, .listening, .transcribing, .cancelled: return true
```
La pillola sta 24 pt sopra il puntatore (`cursorOrigin`, PillController.swift:504). In ascolto
ha ✕/✓ (o il disco dell'orb da cliccare per finire), ma appena il puntatore sale verso di loro la
pillola sale con lui: si raggiungono solo con uno scatto veloce che «entra» prima del tick
successivo. Il blocco `pointerInsidePill` esiste ma scatta solo dopo esserci arrivati.

### C. Alla ripresa del follow la pillola si teletrasporta
```swift
// Sources/Dictari/Pill/PillController.swift:288-289 — current (cambio di stato)
if self.shouldFollowCursor(pointerInsidePill: self.pointerInside) {
    self.positionPanel(panel, reusingCurrentScreen: true)
```
```swift
// Sources/Dictari/Pill/PillController.swift:480-486 — current (ogni tick)
let origin = cursorOrigin(mouse: mouse)
...
lastCursorOrigin = origin
panel.setFrameOrigin(origin)
```
Dopo uno stato fermo (menu aperto, puntatore uscito dalla pillola, fine di un risultato) la
pillola salta in un frame dalla posizione vecchia a quella del puntatore, anche di centinaia di pt.

### D. Il clamp di una pillola ferma è istantaneo mentre la forma si anima
```swift
// Sources/Dictari/Pill/PillController.swift:521-524 — current
let origin = NSPoint(x: clamped.minX - local.minX, y: clamped.minY - local.minY)
lastCursorOrigin = origin
panel.setFrameOrigin(origin)
```
Vicino al bordo, quando la pillola ferma cresce (es. diventa scheda), la finestra salta di lato in
un frame mentre SwiftUI anima la forma con una spring: il contenuto «scivola» e poi scatta.

## Target

1. **Display link** in modalità Near Cursor: un tick per frame dello schermo, follow 1:1 (nessuna
   spring sul follow normale: deve sembrare attaccata al puntatore). Le posizioni fisse tengono
   il timer da 16 ms attuale (costa meno e lì basta).
2. **Dwell freeze**: se il puntatore resta entro **3 pt** per **300 ms**, la pillola si ferma dov'è.
   Riprende a seguire solo quando il puntatore si allontana più di **80 pt** dal rettangolo
   disegnato della pillola. Vale in idle, listening, transcribing (gli stati in cui oggi segue).
3. **Riaggancio morbido**: ogni volta che il follow riparte (dopo dwell, dopo uno stato fermo,
   dopo un cambio di stato), la pillola insegue il bersaglio con smoothing esponenziale,
   costante di tempo **τ = 0.05 s** (≈ 200 ms per coprire il 98%), poi torna 1:1 quando è entro
   **0.5 pt**. Con Riduci movimento: salto diretto (comportamento attuale).
4. **Clamp animato**: lo spostamento di una pillola ferma per restare sullo schermo dura
   **0.25 s** con `CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)` (già presente come
   `PillController.easeOut`, :59). Con Riduci movimento: `setFrameOrigin` diretto.

## Repo conventions to follow

- Logica pura in `Sources/Dictari/Pill/PillGeometry.swift` (già nel target di test host-less,
  project.yml:102), come `PillCursorFollowPolicy`. Il controller resta colla AppKit.
- Smoothing esponenziale dipendente dal tempo, non per frame: stesso schema di
  `Sources/Dictari/Pill/OrbView.swift:56-60,116-118` (`dt` limitato, `1 - exp(-dt / tau)`).
- Display link da una view: esempio in `Sources/Dictari/App/SettingsPerfProbe.swift:85-87`
  (`hosting.displayLink(target:selector:)`, `add(to: .main, forMode: .common)`). Il deployment
  target è macOS 26 (project.yml:10), quindi l'API è sempre disponibile.
- Riduci movimento lato AppKit: `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`
  (esempio in `Sources/Dictari/Settings/HistoryTableView.swift:74`).
- Commenti che spiegano il perché (docs/DEVELOPMENT.md).

## Steps

### 1. Logica pura (PillGeometry.swift, in fondo al file)

```swift
/// "Near Cursor" dwell. A pointer that rests is a pointer that wants to reach the pill, so the
/// pill settles where it is; it lets go once the pointer has clearly moved on elsewhere.
struct PillCursorDwell: Equatable {
    /// Drift still counted as resting: trackpad noise is 1-2 pt.
    static let stillRadius: CGFloat = 3
    static let dwellSeconds: TimeInterval = 0.30
    /// Far enough that reaching for ✕/✓ (24 pt above the pointer) never releases it.
    static let releaseDistance: CGFloat = 80

    private(set) var isSettled = false
    private var anchor: CGPoint?
    private var anchorTime: TimeInterval = 0

    /// Feed one pointer sample. `pillRect` is the drawn pill in screen coordinates.
    mutating func update(mouse: CGPoint, time: TimeInterval, pillRect: CGRect) {
        if isSettled {
            guard Self.distance(from: mouse, to: pillRect) > Self.releaseDistance else { return }
            isSettled = false
            anchor = mouse
            anchorTime = time
            return
        }
        if let anchor, hypot(mouse.x - anchor.x, mouse.y - anchor.y) <= Self.stillRadius {
            if time - anchorTime >= Self.dwellSeconds { isSettled = true }
        } else {
            anchor = mouse
            anchorTime = time
        }
    }

    mutating func reset() { self = PillCursorDwell() }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

/// Resuming the follow glides to the pointer instead of jumping there, then locks 1:1.
enum PillCursorCatchUp {
    /// About 200 ms to cover 98% of any distance: quick enough to read as "following".
    static let timeConstant: TimeInterval = 0.05
    static let lockDistance: CGFloat = 0.5

    static func step(from current: CGPoint, to target: CGPoint,
                     dt: TimeInterval) -> (point: CGPoint, locked: Bool) {
        // A stalled frame (debugger, sleep) must not turn into one big jump or a negative step.
        let clamped = min(max(dt, 0), 0.1)
        let k = CGFloat(1 - exp(-clamped / timeConstant))
        let next = CGPoint(x: current.x + (target.x - current.x) * k,
                           y: current.y + (target.y - current.y) * k)
        if hypot(target.x - next.x, target.y - next.y) < lockDistance { return (target, true) }
        return (next, false)
    }
}
```

### 2. Test host-less (file nuovo `Tests/PillCursorFollowTests.swift`)

Classe `final class PillCursorFollowTests: XCTestCase` con almeno:
- `testRestingPointerSettlesAfterTheDwell`: campioni a t=0, 0.1, 0.2 nello stesso punto → non
  settled; a t=0.31 → settled.
- `testDriftUnderThreePointsStillCounts`: punti che oscillano di 2 pt → settled a 0.31 s.
- `testMovingPointerNeverSettles`: un punto nuovo ogni 0.1 s spostato di 5 pt → mai settled.
- `testReachingForThePillDoesNotRelease`: settled, poi mouse dentro o a 30 pt dal `pillRect` → resta settled.
- `testMovingAwayReleases`: settled, poi mouse a 81 pt dal rettangolo → `isSettled == false`.
- `testCatchUpCoversMostOfTheDistanceIn200ms`: da (0,0) a (100,0), 12 passi da 1/60 s → x > 95, e
  converge con `locked == true` entro 30 passi.
- `testCatchUpIgnoresStalls`: `dt = 5` produce lo stesso punto di `dt = 0.1`; `dt = -1` non muove.

Poi:
- `xcodegen generate` (il file è nuovo; `Tests` è già una sorgente del target in project.yml:89).
- `scripts/ci-tests.sh`: aggiungi `PillCursorFollowTests` all'array `CLASSES` (riga 21, prima di
  `PillGeometryTests`, ordine alfabetico).

### 3. Display link nel controller (PillController.swift)

- AppKit chiama il selettore su un `NSObject`; `PillController` non lo è. Aggiungi in fondo al file:
  ```swift
  /// CADisplayLink needs an Objective-C target; the controller itself is not an NSObject.
  private final class PillDisplayLinkTarget: NSObject {
      let onTick: (CADisplayLink) -> Void
      init(onTick: @escaping (CADisplayLink) -> Void) { self.onTick = onTick }
      @objc func tick(_ link: CADisplayLink) { onTick(link) }
  }
  ```
- Nuove proprietà vicino a `pointerTimer` (:49):
  ```swift
  /// Near Cursor only: one sample per display frame, so the pill moves with the pointer at the
  /// screen's own rate (120 Hz on ProMotion). Fixed positions keep the cheaper 60 Hz timer.
  private var displayLink: CADisplayLink?
  private var displayLinkTarget: PillDisplayLinkTarget?
  private var dwell = PillCursorDwell()
  /// True while the panel glides back to the pointer after a pause in following.
  private var isCatchingUp = false
  private var lastFollowTimestamp: CFTimeInterval = 0
  ```
- `startPointerTracking()` (:398): se `coordinator.settings.data.pillPosition == .cursor`, crea il
  display link invece del timer:
  ```swift
  guard let hostingView else { return }
  let target = PillDisplayLinkTarget { [weak self] link in
      MainActor.assumeIsolated { self?.trackPointer(timestamp: link.targetTimestamp) }
  }
  let link = hostingView.displayLink(target: target, selector: #selector(PillDisplayLinkTarget.tick(_:)))
  link.add(to: .main, forMode: .common)
  displayLink = link
  displayLinkTarget = target
  ```
  Altrimenti crea il timer come oggi, con handler `trackPointer(timestamp: CACurrentMediaTime())`.
  La guardia diventa `guard pointerTimer == nil, displayLink == nil else { return }`.
- `stopPointerTracking()` (:412): in più `displayLink?.invalidate(); displayLink = nil;
  displayLinkTarget = nil; dwell.reset(); isCatchingUp = false; lastFollowTimestamp = 0`.
- Cambio di posizione nelle impostazioni mentre la pillola è visibile: in `refresh()` (:253),
  prima di `show()`, se il tipo di tracking attivo non corrisponde più alla posizione
  (display link presente ma posizione ≠ `.cursor`, o viceversa) chiama `stopPointerTracking()`.
- Promozione del pannello di riserva (`promoteStandbySurface`, :163-193): il display link
  appartiene alla hosting view, che viene spostata; dopo `replacement.contentView = hostingView`
  chiama `stopPointerTracking(); startPointerTracking()` per ricrearlo sul nuovo schermo/finestra.

### 4. Follow con dwell e riaggancio

- Nuova funzione:
  ```swift
  /// The policy says whether this state may follow at all; the dwell says whether the user
  /// has stopped to reach for it.
  private func isFollowingCursor(pointerInsidePill: Bool) -> Bool {
      shouldFollowCursor(pointerInsidePill: pointerInsidePill) && !dwell.isSettled
  }
  ```
- Proprietà in più: `private var followHeld = false` («il follow è sospeso da uno stato fermo o
  dal puntatore sulla pillola»).
- `trackPointer()` (:421) diventa `trackPointer(timestamp: CFTimeInterval)`:
  ```swift
  guard panel?.isVisible == true else { return }
  let mouse = NSEvent.mouseLocation
  if coordinator.settings.data.pillPosition == .cursor, let drawn = interactiveScreenRect() {
      let inside = drawn.contains(mouse)
      if shouldFollowCursor(pointerInsidePill: inside) {
          if followHeld {
              // Resuming after a held state: glide back, never jump.
              followHeld = false
              beginCatchUp()
          }
          let wasSettled = dwell.isSettled
          dwell.update(mouse: mouse, time: timestamp, pillRect: drawn)
          if wasSettled, !dwell.isSettled { beginCatchUp() }
          if !dwell.isSettled { followCursor(mouse: mouse, timestamp: timestamp) }
      } else if !followHeld {
          // A state with controls, or the pointer on the pill, holds it; any dwell ends here.
          followHeld = true
          dwell.reset()
      }
  }
  updateMousePassthrough(mouse: mouse)
  ```
  In `stopPointerTracking()` azzera anche `followHeld = false`.
- ```swift
  private func beginCatchUp() {
      isCatchingUp = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      lastFollowTimestamp = 0
  }
  ```
- `followCursor(mouse:)` (:469-487) diventa `followCursor(mouse:timestamp:)`:
  ```swift
  guard let panel, panel.isVisible else { return }
  let pointerMoved = abs(mouse.x - lastMouseLocation.x) >= 1 || abs(mouse.y - lastMouseLocation.y) >= 1
  // Deadband first (see the old comment: a still pointer must cost nothing), unless the panel
  // is still gliding toward a pointer that has already stopped.
  guard pointerMoved || isCatchingUp else { return }
  lastMouseLocation = mouse
  let target = cursorOrigin(mouse: mouse)
  var origin = target
  if isCatchingUp {
      let dt = lastFollowTimestamp == 0 ? 1.0 / 60.0 : timestamp - lastFollowTimestamp
      let step = PillCursorCatchUp.step(from: panel.frame.origin, to: target, dt: dt)
      origin = step.point
      isCatchingUp = !step.locked
  }
  lastFollowTimestamp = timestamp
  guard abs(origin.x - lastCursorOrigin.x) >= 0.5 || abs(origin.y - lastCursorOrigin.y) >= 0.5
  else { return }
  lastCursorOrigin = origin
  panel.setFrameOrigin(origin)
  ```
  Mantieni (adattati) i due commenti esistenti sul deadband. La soglia di applicazione scende da
  1 pt a 0.5 pt perché a 120 Hz i passi del riaggancio finale sono sotto il punto.
- `observeVisibleGeometry` (:288-292): sostituisci `self.positionPanel(panel, reusingCurrentScreen: true)`
  con `self.beginCatchUp()` quando `isFollowingCursor(pointerInsidePill: self.pointerInside)` è vero
  (il tick successivo porta la pillola al punto giusto planando); altrimenti `clampFrozenPanel(panel)`
  come oggi. Aggiorna il commento: «re-anchoring glides; a jump read as the pill escaping».
- `show()` (:92) resta con `positionPanel` diretto: la pillola nasce invisibile al punto giusto, lì
  non c'è nulla da planare. Ma prima di `positionPanel` chiama `dwell.reset()` e `isCatchingUp = false`.

### 5. Clamp animato (PillController.swift:516-525)

Sostituisci l'ultima riga `panel.setFrameOrigin(origin)` con:
```swift
// The shell is morphing in SwiftUI at the same time; a window that jumps sideways in one frame
// makes the content slide and then snap. Glide with the same curve the window already uses.
if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    panel.setFrameOrigin(origin)
} else {
    NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.25
        context.timingFunction = Self.easeOut
        panel.animator().setFrame(NSRect(origin: origin, size: panel.frame.size), display: true)
    }
}
```

### 6. Documentazione nel codice

Aggiorna il commento di `PillCursorFollowPolicy` (PillGeometry.swift:142-144) aggiungendo:
«A pointer that rests for a moment also settles the pill (PillCursorDwell), so its controls can be
reached; it glides back once the pointer moves on.» E il commento di `startPointerTracking`
(:387-397) per dire che in Near Cursor il campionamento è per frame tramite display link.

## Boundaries

- Non toccare la geometria (`cursorOrigin` +24 pt, larghezze) né `PillCursorFollowPolicy.shouldFollow`.
- Non aggiungere spring o inerzia al follow normale: quando è agganciata è 1:1.
- Non cambiare `updateMousePassthrough` né la logica di hover-to-hold.
- Il pannello non deve mai diventare key/main (docs/DEVELOPMENT.md:146): niente `makeKey`.
- Niente dipendenze nuove. Se il codice non corrisponde agli estratti, fermati e segnala.

## Verification

- **Mechanical**: `xcodegen generate`, poi `./scripts/ci-tests.sh` verde con `PillCursorFollowTests`
  nell'elenco; `./scripts/build-run.sh` compila senza warning nuovi.
- **Feel check** (posizione «Near Cursor», «Always show pill» attivo, preferibilmente su un
  MacBook Pro a 120 Hz):
  - muovi il mouse in cerchi veloci: la pillola resta incollata, nessun tremolio rispetto al
    puntatore (confronta con un video a 240 fps del telefono se serve).
  - ferma il puntatore ~1/3 s, poi sali verso la pillola: non scappa; in ascolto ✕/✓ (o il disco
    dell'orb) si cliccano al primo tentativo.
  - da ferma, allontanati di molto: la pillola plana fino al puntatore in ~0.2 s, poi torna 1:1.
  - apri il menu della pillola, chiudilo con il puntatore lontano: nessun salto, plana.
  - con «Riduci movimento» attivo (Impostazioni di Sistema › Accessibilità › Schermo): niente
    planata, la pillola salta come prima; il dwell funziona comunque.
  - con la pillola ferma vicino al bordo destro, fai crescere la scheda: la finestra scivola
    dentro lo schermo in 0.25 s insieme alla forma, senza scatto finale.
  - Monitoraggio Attività: con il puntatore fermo, Dictari non supera l'uso CPU di prima (il
    deadband resta la prima cosa nel tick).
- **Done when**: tutti i punti sopra passano e il timer da 16 ms non è più usato in Near Cursor.
