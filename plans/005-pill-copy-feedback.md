# 005 — Conferma «Copiato» coerente nella pillola, e bottoni con i token di pressione/hover

- **Status**: TODO
- **Commit**: 7bf2d82
- **Severity**: MEDIUM
- **Category**: Cohesion & tokens / Accessibility
- **Estimated scope**: 3 file, ~30 righe
- **Sforzo**: S
- **Dipende da**: nessuno (indipendente dagli altri piani)

## Problem

### A. Nella scheda di scrittura «Copied» non torna mai indietro
```swift
// Sources/Dictari/Pill/WritingPillView.swift:53 — current
iconButton(copied ? "Copied" : "Copy revision", icon: copied ? "checkmark" : "doc.on.doc", prominent: true) { app.copyPillRevision(); copied = true }
```
`copied` torna `false` solo scegliendo un'altra azione (:100). Dopo una copia il ✓ resta per
sempre: un secondo clic non dà nessun riscontro nuovo, e lo stato mente se nel frattempo
l'utente ha copiato altro.

### B. La scheda del testo usa tempi e curve scritti a mano
```swift
// Sources/Dictari/Pill/TranscriptPillView.swift:58-60 — current
Image(systemName: copyConfirmed ? "checkmark" : "doc.on.doc")
    .contentTransition(.opacity)
```
```swift
// Sources/Dictari/Pill/TranscriptPillView.swift:151-160 — current
withAnimation(.easeOut(duration: 0.1)) { copyConfirmed = true }
copyFeedbackTask = Task { @MainActor in
    try? await Task.sleep(for: .seconds(TranscriptPillPolicy.copyConfirmationSeconds))
    guard !Task.isCancelled else { return }
    withAnimation(.easeOut(duration: 0.1)) { copyConfirmed = false }
}
```
```swift
// Sources/Dictari/Pill/TranscriptPillView.swift:210-212 — current
.scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
.animation(.easeOut(duration: 0.1), value: configuration.isPressed)
.animation(.easeOut(duration: 0.1), value: isHovered)
```
```swift
// Sources/Dictari/Core/Models.swift:686 — current
static let copyConfirmationSeconds: Double = 1.2
```
Il resto dell'app tiene le conferme 1.5 s (`Motion.feedbackHold`, DesignTokens.swift:137) e
scambia le etichette con `Motion.swap` (:135). Qui: 1.2 s, ease-out 0.1 a mano, nessun
`Motion.reduced`, e il ✓ non viene annunciato a VoiceOver (l'etichetta cambia, ma un cambio di
etichetta non viene letto se il focus non è lì).

## Target

- Una conferma di copia, ovunque nella pillola: ✓ per `Motion.feedbackHold` (1.5 s), scambio
  del glifo con `.contentTransition(.symbolEffect(.replace))` e `Motion.swap`, sotto
  `Motion.reduced`; annuncio VoiceOver «Copied».
- Bottoni della scheda: pressione con `Motion.press` (ease-out 0.12 s), hover con `Motion.hover`
  (0.14 s), entrambi tramite `Motion.reduced`.

## Repo conventions to follow

- Token in `enum Motion` (`Sources/Dictari/Core/DesignTokens.swift:112-157`).
- Esempio corretto di stile bottone con token e Riduci movimento:
  `WritingPillTextButtonStyle` in `Sources/Dictari/Pill/WritingPillView.swift:150-155`
  (`Motion.reduced(configuration.isPressed ? Motion.press : Motion.snap, reduceMotion:)`).

## Steps

1. `Sources/Dictari/Core/Models.swift:686`: `Models.swift` è compilato nel target di test
   host-less (project.yml:98) mentre `DesignTokens.swift` no, quindi niente riferimento a `Motion`:
   ```swift
   /// Matches Motion.feedbackHold, the hold of every other "Copied"/"Saved" confirmation.
   static let copyConfirmationSeconds: Double = 1.5
   ```
   Il test esistente `AppFeedbackPresentationTests.swift:296` controlla solo `> 0`.
2. `TranscriptPillView.swift`:
   - la view principale ha già `reduceMotion` (:19);
   - :60 `.contentTransition(.opacity)` → `.contentTransition(.symbolEffect(.replace))`;
   - :154 e :158: `withAnimation(Motion.reduced(Motion.swap, reduceMotion: reduceMotion))`;
   - dopo `copyConfirmed = true` (:154) aggiungi
     `AccessibilityNotification.Announcement("Copied").post()`;
   - `TranscriptActionButtonStyle` (:211-212):
     ```swift
     .animation(Motion.reduced(configuration.isPressed ? Motion.press : Motion.hover,
                               reduceMotion: reduceMotion), value: configuration.isPressed)
     .animation(Motion.reduced(Motion.hover, reduceMotion: reduceMotion), value: isHovered)
     ```
3. `WritingPillView.swift`:
   - nuova `@State private var copiedTask: Task<Void, Never>?`;
   - :53, l'azione diventa una funzione `copyRevision()`:
     ```swift
     private func copyRevision() {
         app.copyPillRevision()
         copiedTask?.cancel()
         withAnimation(Motion.reduced(Motion.swap, reduceMotion: reduceMotion)) { copied = true }
         AccessibilityNotification.Announcement("Copied").post()
         copiedTask = Task { @MainActor in
             try? await Task.sleep(for: Motion.feedbackHold)
             guard !Task.isCancelled else { return }
             withAnimation(Motion.reduced(Motion.swap, reduceMotion: reduceMotion)) { copied = false }
         }
     }
     ```
   - dove `copied = false` a :100, cancella anche `copiedTask`;
   - aggiungi `.onDisappear { copiedTask?.cancel() }` sulla view radice.
   - `iconButton` (:126-134): `.contentTransition(.opacity)` (:129) → `.contentTransition(.symbolEffect(.replace))`.
   - Se la view non ha già `@Environment(\.accessibilityReduceMotion) private var reduceMotion`, aggiungilo.

## Boundaries

- Non cambiare i tempi di permanenza delle schede (`collapsedHoldSeconds`, `expandedHoldSeconds`,
  `InsertedTranscriptPolicy.holdSeconds`).
- Non toccare `PointingHandCursorModifier` né la logica di hover (vedi «Scartati» nel README).
- Nessun colore nuovo: solo `Mono.*`.
- Se il codice non corrisponde agli estratti, fermati e segnala.

## Verification

- **Mechanical**: `./scripts/ci-tests.sh` verde; `./scripts/build-run.sh` compila.
- **Feel check**:
  - scheda del testo (detta con nessun campo attivo): Copy → il glifo si trasforma in ✓ e
    dopo 1.5 s torna; due clic rapidi ripartono da capo senza sfarfallio.
  - scheda di scrittura (Improve → risultato → Copy): stesso comportamento, ✓ torna a 📄 dopo 1.5 s.
  - con VoiceOver attivo: dopo Copy si sente «Copied».
  - con «Riduci movimento»: lo scambio è una dissolvenza breve, nessuna scala in pressione.
- **Done when**: nessun `.easeOut(duration: 0.1)` resta in TranscriptPillView.swift e «Copied»
  nella scheda di scrittura torna indietro da solo.
