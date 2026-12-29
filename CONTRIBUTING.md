# Contributing to Dictari

Thanks for helping. Bug reports, fixes and small focused features are all welcome. For anything
big, open an issue first so we can agree on the approach before you spend time on it.

Architecture and engineering rules live in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md). Read it
before you change behavior.
[docs/PRODUCT.md](docs/PRODUCT.md) says what Dictari is for and what it leaves out on purpose.
The original spec and the latency budget are in [REQUIREMENTS.md](REQUIREMENTS.md).

## Warning: Dictari types and pastes for real

Dictari posts real keystrokes and pastes into whatever app has focus. Running the app, the in-app
self test or some of the tests on a Mac where you are typing can insert text into your own work.
Do not run `DICTARI_SELFTEST=1` on a machine you are actively using.

## Build

Requirements: Apple Silicon Mac, macOS 26, Xcode 26, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
xcodegen generate
xcodebuild -project Dictari.xcodeproj -scheme Dictari -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build CODE_SIGNING_ALLOWED=NO
```

`project.yml` is the source of truth. `Dictari.xcodeproj` is generated and not committed, so run
`xcodegen generate` again whenever you add, remove or move a source file.

To run the app with stable permission grants, copy `Local.xcconfig.example` to `Local.xcconfig`
and set your own signing identity. Without it, macOS asks for Microphone and Accessibility again
after every rebuild.

## Tests

```sh
./scripts/ci-tests.sh
```

That is the suite CI runs on every push and pull request: every test class except the few listed in
the script, about 1,000 deterministic tests. They download no model, open no microphone and post no
keyboard events. Run it before you open a pull request.

Everything else runs locally only, because it needs real speech models or a microphone:
transcription and streaming (`TranscriptionEngineTests`, `CohereEngineTests`, `StreamingTranscriptionTests`,
`BackgroundTranscriptionRuntimeTests`, …), audio capture, and the latency and ASR quality
benchmarks. Run the class you touched:

```sh
xcodebuild -project Dictari.xcodeproj -scheme Dictari -destination 'platform=macOS,arch=arm64' \
  test -only-testing:DictariTests/TranscriptionEngineTests
```

- The test target is host-less. It compiles a hand-picked list of files from `Sources/` (listed
  in `project.yml`), so a new file is only testable after you add it to the `DictariTests` sources.
- Tests use real audio, not mocks. `Tests/AudioFixture.swift` makes speech with `/usr/bin/say`.
- The first run of a transcription test downloads the model, so it is slow.
- Microphone tests skip themselves when the harness has no permission.
- A new test class runs in CI by default. If it needs a model, a microphone or minutes of real time,
  add it to `LOCAL_ONLY` in `scripts/ci-tests.sh`.

## Localization

The UI ships in eight languages: English (source), Italian, German, French, Spanish, Portuguese,
Russian and Ukrainian. If you change UI text, run `./scripts/sync-strings.sh` to add the new keys
to `Resources/Localizable.xcstrings`, then add the seven translations. Only string literals that
reach the compiler as localizable are translated, see the Localization section of
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Design

The UI is monochrome. Use the tokens in `Core/DesignTokens.swift` (`Mono.*`, `Color.adaptive`).
No raw colors, system tints or accent colors. [DESIGN.md](DESIGN.md) has the rest: type, spacing,
the pill and motion.

## Pull requests

- Keep a PR to one change, and say how you tested it.
- Match the style and comment density of the surrounding code. Comments explain why, not what.
- Latency matters: anything on the start-dictation or stop-to-paste path is checked against the
  budget in REQUIREMENTS.md.
- By contributing you agree that your work is released under the [MIT License](LICENSE).
