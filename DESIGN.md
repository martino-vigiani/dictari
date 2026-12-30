# Design

Dictari is black, white and the space between them. The pill is on screen dozens of times a day
over other people's apps, so it has to be readable at a glance and then gone.

Values live in [`Core/DesignTokens.swift`](Sources/Dictari/Core/DesignTokens.swift) (`Mono`,
`Metrics`, `Motion`, `Typo`) and
[`Pill/PillGeometry.swift`](Sources/Dictari/Pill/PillGeometry.swift). This page says how to use
them. If a number here and the code disagree, the code is right.

## Colour

- Monochrome only. No accent, no system tint, no semantic red or green. Danger is carried by the
  word ("Delete All…") and a confirmation; a warning is an icon and a sentence on field grey.
- `Mono.ink` / `Mono.paper` and the adaptive surfaces (`windowBackground`, `card`, `fieldFill`,
  `hover`) follow light and dark appearance. The pill does not: it is black with white content
  (`pillFill`, `pillOn`) in both.
- System controls that draw the accent colour are replaced: `MonoSegmented`, `MonoToggleStyle`,
  `MonoActionButtonStyle`. Use those instead of a tinted native control.
- One `.primary` button per card at most. It is the only emphasis there is.
- No translucent materials in the app's own views. The menu bar menu is a native `NSMenu` and
  looks the way macOS draws it.

## Type and space

- System font. Page title 26 semibold, sheet title 20, body 13, secondary 11, section labels
  11 semibold uppercase. The rounded design is for metric values; the serif is for one number
  only, the "Time Saved" figure.
- Settings share one rhythm: page gutter 28, 22 between blocks, card padding 16, card radius 12,
  control radius 7 so nested corners stay concentric.
- Build pages from `SettingsCard`, `SettingsRow`, `SettingsFootnote`, `SettingsNotice` and
  `SettingsEmptyState` before writing a new container.
- Text comes in eight languages. German and Russian run long: labels wrap or the row grows,
  nothing truncates an explanation.

## The pill

- It never becomes key or main and never activates Dictari. Only the drawn shape takes clicks.
- One persistent black shell for every state. Width, height and radius morph; the content
  cross-fades inside. Never replace the shell with a second view.
- Three styles: Compact (default), Expanded, Orb. The orb stays a 38 pt disc from idle to
  transcribing.
- Sizes come from `PillGeometry.visibleSize`, for the view and for the controller's hit area. A
  state measured in only one of the two leaves buttons that cannot be clicked.
- Undo and Try again are one shape (`PillOfferView`): what happened on the left, one button on the right.
  They appear only when they can work, and never claim Escape.
- Every result says what is known. "Inserted" is used only when it was verified.

## Motion

Motion shows a change of state. At rest nothing moves.

| Use | Token |
|---|---|
| Press, hover | `press` 0.12 s, `hover` 0.14 s |
| Toggles, small state changes | `snap` spring 0.22 / 0.82 |
| Segmented thumb, picker | `select` spring 0.30 / 0.86 |
| Disclosures, notices, rows | `reveal` spring 0.30 / 0.88, 6 pt of travel |
| Label swaps such as "Copied" | `swap` 0.18 s, held for `feedbackHold` 1.5 s |
| Pill morph, enter, leave | `pillMorph` 0.36 / 0.86, `pillAppear` 0.30 / 0.90, `pillDismiss` 0.22 s ease-out |

- The pill and Settings do not bounce: damping is 0.82 or higher. The springier `appear` and
  `morph` belong to onboarding.
- Moving between Settings sections, search results and keyboard highlights does not animate.
  They repeat many times a session, and there motion reads as delay.
- Springs for what the user drives, because they retarget when interrupted. Short ease-outs for
  what leaves.
- Every animation goes through `Motion.reduced` or the `Mono` helpers, so Reduce Motion gets a
  0.1 s fade with no travel or scale.
- Audio levels arrive about 50 times a second. They go to a `Canvas` through `LevelBuffer`, never
  through observed state.

## Checking a change

Render every Settings page to PNG with `DICTARI_SETTINGS_SNAPSHOT` (see
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md), Localization), in light and dark and at least in
German. Give icon-only buttons an `accessibilityLabel` and a `.help`.
