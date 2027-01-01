# Product principles

One page on what Dictari is for and how to choose between two designs.
[REQUIREMENTS.md](../REQUIREMENTS.md) is the long original spec. It is layered: later sections
replace earlier ones, and parts of it describe plans that changed. Where it disagrees with this
page, [DEVELOPMENT.md](DEVELOPMENT.md) or the code, the spec is the one that is out of date.

## Who it is for

People who write a lot on a Mac and would rather talk: messages, prompts, notes, commit messages.
They dictate dozens of times a day into apps Dictari knows nothing about, often in more than one
language, and many of them cannot send audio to a cloud service.

## What it has to do well

1. **Put the text where the cursor is.** This is the product. Everything else can be a little
   worse; a dictation that does not land is a failure the user sees immediately.
2. **Never lose what was said.** When delivery or transcription fails, the text is on the pill's
   copy button and in History, and the recording is kept. A recording that never produced a
   transcript is deleted only by the user, unless there is nothing in it: a mis-tap, or a
   microphone that sent only zeros.
3. **Be fast from key press to pasted text.** The budget is in REQUIREMENTS.md. Work that is not
   needed for the paste happens after it.
4. **Stay out of the way.** The pill never takes focus or activates the app, and Dictari claims no
   key it did not register.
5. **Get names right.** Vocabulary corrections, learned from the user's own fixes. A variant that
   is also an ordinary word would damage correct sentences, so variants are proposed and the user
   approves them.

## What it does not do, on purpose

- **No cloud.** No remote transcription, no account, no telemetry. The network is used for model
  downloads and update checks only. The clean-up feature uses Apple's on-device model. A server of
  the user's own is accepted only at a loopback address of the same Mac (see the next exception).
- **Nothing to buy.** MIT licensed, no tiers, no trial, no locked features.
- **No keyboard monitoring.** Shortcuts are registered with the system. The cost is accepted: no
  shortcut made of a bare modifier key, and no reacting to keys typed during a dictation beyond
  knowing that one was pressed.
- **No Mac App Store build.** Dictari ships as a notarized DMG and is not sandboxed.
- **No iOS, Windows, Linux or Intel version.** The models run on the Neural Engine.
- **No always-listening mode or wake word.** The microphone opens because the user asked.
- **No silent rewriting.** Dictated text is delivered as spoken unless the user turned on a rule
  for that app or used the correction shortcut. The original always stays in History.
- **No long model menu.** A few models, ordered by recommendation, each with a one-line reason.
  The one exception is **Local server**, under Advanced and outside that list: people who already run
  a model of their own can have Dictari send the audio to it, through the request format most
  speech servers share. Dictari does not load other people's model files, because it could not
  verify them. The card says that nobody checked the model's quality or what the program does with
  the audio.

New behaviour that types, listens, connects or rewrites starts switched off: Live Typing, spoken
punctuation, writing rules, the local server and the MCP server are all opt-in.

## How to decide between two options

- Paste or hold back? Paste, unless macOS *proves* there is no text field or it is a password
  field. "Could not tell" is not a reason to withhold: gates that asked for proof of an editable
  field once broke pasting in the most used apps.
- Faster or cleverer? Faster, if it is on the path from key press to paste.
- New setting or better default? Better default. A setting has to be worth finding, translating
  into seven languages and testing.
- Automatic or suggested? Suggested, whenever a wrong guess would change the user's words.
- Another engine or model? Only with a measurement on the languages people dictate in, not from a
  published benchmark. `Tests/ASRQualityBenchmarkTests.swift` exists for that. This holds for what
  Dictari recommends; a model behind the user's own local server is their choice and is not measured.
