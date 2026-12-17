# 004 — Movimento del guscio della pillola: niente rimbalzo, ingresso più fermo, crossfade in ordine

- **Status**: TODO
- **Commit**: 7bf2d82
- **Severity**: MEDIUM
- **Category**: Easing & duration / Cohesion & tokens
- **Estimated scope**: 2 file, ~25 righe
- **Sforzo**: S
- **Dipende da**: 003 se eseguito dopo (tocca le stesse righe 20-38 di PillView.swift; nessun conflitto logico)

## Problem

```swift
// Sources/Dictari/Core/DesignTokens.swift:119-120 — current
static let appear = Animation.spring(response: 0.32, dampingFraction: 0.76)
static let morph = Animation.spring(response: 0.38, dampingFraction: 0.72)
```
```swift
// Sources/Dictari/Core/DesignTokens.swift:151 — current
static let pillDismiss = Animation.easeOut(duration: pillExit)
```
```swift
// Sources/Dictari/Pill/PillView.swift:24-38 — current
ZStack(alignment: .top) {
    content
        .id(presentationID)
        .transition(.opacity)
}
.animation(Motion.reduced(Motion.snap, reduceMotion: reduceMotion), value: presentationID)
}
    .animation(reduceMotion ? nil : (app.pillVisible ? Motion.morph : Motion.pillDismiss), value: renderedSize)
    .scaleEffect(reduceMotion || app.pillVisible ? 1 : 0.86, anchor: shellAnchor)
    .opacity(app.pillVisible ? 1 : 0)
    .animation(
        Motion.reduced(app.pillVisible ? Motion.appear : Motion.pillDismiss,
                       reduceMotion: reduceMotion),
        value: app.pillVisible
    )
```

1. `morph` con damping 0.72 supera visibilmente la misura finale a ogni cambio di stato
   (idle → listening → transcribing → risultato): la pillola «balla» decine di volte al giorno.
   Il resto dell'app non rimbalza (DesignTokens.swift:124: «Nothing in Settings bounces: every
   damping here is >= 0.82»). Anche `appear` (0.76) rimbalza.
2. Ingresso da scala 0.86: troppo piccolo per un elemento che compare decine di volte al giorno;
   il valore di riferimento per un ingresso è 0.95 con opacità 0.
3. `pillDismiss` usa l'ease-out di sistema, debole; il controller usa già la curva forte
   `CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)` (PillController.swift:59).
4. Il contenuto si scambia con `Motion.snap` (~0.22 s) mentre il guscio si deforma con `morph`
   (~0.38 s): il contenuto nuovo è già pieno mentre i bordi stanno ancora crescendo, quindi viene
   tagliato dalla forma (`clipShape` in PillView.swift:570); il vecchio resta visibile mentre il
   guscio si restringe. Sotto Riduci movimento il guscio salta (`nil`) ma il vecchio contenuto
   dissolve per 0.1 s dentro la forma nuova, tagliato.

`Motion.morph` e `Motion.appear` sono usati anche dall'onboarding (OnboardingChrome.swift:97,133;
OnboardingDictationView.swift:108-122; OnboardingView.swift:104,212), dove il rimbalzo è
accettabile (momento raro): **non vanno cambiati**. Servono token dedicati alla pillola.

## Target

```swift
// Sources/Dictari/Core/DesignTokens.swift, nel blocco "Pill enter/exit" (:142-151)
/// The pill changes shape many times a day (idle → listening → transcribing → result), so its
/// morph must settle without overshoot. `morph`/`appear` stay springier for onboarding.
static let pillMorph = Animation.spring(response: 0.36, dampingFraction: 0.86)
static let pillAppear = Animation.spring(response: 0.30, dampingFraction: 0.90)
/// Entrance starts just under full size: enough to read as arriving, not as growing from nothing.
static let pillEnterScale: CGFloat = 0.95

/// The pill's own dismissal: a short, firm ease-out (same curve as the window fade in
/// PillController). Springs overshoot, and an element that bounces on its way out reads as indecisive.
static let pillDismiss = Animation.timingCurve(0.23, 1, 0.32, 1, duration: pillExit)
```

Crossfade del contenuto: il nuovo entra con un leggero ritardo (dopo che il guscio ha iniziato a
crescere), il vecchio esce in fretta.
```swift
// Sources/Dictari/Pill/PillView.swift — target delle righe 24-38
ZStack(alignment: .top) {
    content
        .id(presentationID)
        .transition(contentTransition)
}
// Kept: it opens the transaction; the curves attached to the transition take over.
.animation(Motion.reduced(Motion.snap, reduceMotion: reduceMotion), value: presentationID)
}
    .animation(reduceMotion ? nil : (app.pillVisible ? Motion.pillMorph : Motion.pillDismiss), value: renderedSize)
    .scaleEffect(reduceMotion || app.pillVisible ? 1 : Motion.pillEnterScale, anchor: shellAnchor)
    .opacity(app.pillVisible ? 1 : 0)
    .animation(
        Motion.reduced(app.pillVisible ? Motion.pillAppear : Motion.pillDismiss,
                       reduceMotion: reduceMotion),
        value: app.pillVisible
    )
```
```swift
// Sources/Dictari/Pill/PillView.swift — nuova proprietà accanto a presentationID
/// New artwork waits for the shell to start growing so the edges never cut into it; the old
/// artwork leaves fast so it is not squeezed by a shrinking shell. Under Reduce Motion the
/// shell jumps, so the old artwork must vanish with it instead of dissolving inside the new shape.
private var contentTransition: AnyTransition {
    if reduceMotion {
        return .asymmetric(insertion: .opacity.animation(.easeInOut(duration: 0.1)),
                           removal: .identity)
    }
    return .asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.06)),
        removal: .opacity.animation(.easeOut(duration: 0.10))
    )
}
```
La riga `.animation(Motion.reduced(Motion.snap, ...), value: presentationID)` (:29) resta: apre la
transazione dello scambio; le curve attaccate alla transizione hanno la precedenza. Nel feel
check verifica che il ritardo di 0.06 s si veda davvero (se l'inserimento parte subito, la curva
della transizione non sta vincendo: segnalalo invece di improvvisare).

## Repo conventions to follow

- Tutti i valori di movimento in `enum Motion` di `Sources/Dictari/Core/DesignTokens.swift`, con
  un commento sul perché (vedi `pillExitMilliseconds`, :145-147).
- Riduci movimento: `Motion.reduced(_:reduceMotion:)` (:154-156) dove si usa un'animazione unica.

## Steps

1. `DesignTokens.swift`: aggiungi `pillMorph`, `pillAppear`, `pillEnterScale`; sostituisci
   `pillDismiss` come nel Target. Non toccare `appear`, `morph`, `snap`.
2. `PillView.swift:20-38`: applica il Target (sostituisci `Motion.morph` → `Motion.pillMorph`,
   `Motion.appear` → `Motion.pillAppear`, `0.86` → `Motion.pillEnterScale`, transizione nuova;
   aggiungi sopra :29 il commento «Kept: it opens the transaction…»).
3. `PillView.swift:42-43`: il commento sull'overshoot della spring resta valido (la spring può
   ancora superare di poco la misura): lascialo.

## Boundaries

- Non cambiare `Motion.morph`, `Motion.appear`, `Motion.snap` né i loro usi fuori da PillView.
- Non toccare le durate `pillEnter`/`pillExit` né `pillExitMilliseconds` (il controller ne dipende).
- Non toccare `PillMorphingSurface` né le misure.
- Se il codice non corrisponde agli estratti, fermati e segnala.

## Verification

- **Mechanical**: `./scripts/ci-tests.sh` verde; `./scripts/build-run.sh` compila.
- **Feel check** (stile «Compact», poi «Orb»; registra lo schermo e guarda frame per frame):
  - idle → listening → transcribing → ✓: a ogni passaggio la larghezza arriva alla misura e si
    ferma, senza superarla e tornare indietro.
  - il contenuto nuovo compare quando il guscio è già a metà crescita: nessun frame con testo o
    icone tagliati dal bordo.
  - comparsa della pillola: parte da poco sotto la misura piena, non «esplode» dal piccolo.
  - uscita: rapida e decisa, senza rimbalzo.
  - con «Riduci movimento»: forma e contenuto cambiano insieme, nessun fantasma del contenuto vecchio.
  - onboarding invariato (ancora con il suo leggero rimbalzo).
- **Done when**: i controlli sopra passano e PillView non usa più `Motion.morph`/`Motion.appear`.
