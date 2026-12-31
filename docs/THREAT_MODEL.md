# Threat model

What Dictari protects, from whom, and which trade-offs are deliberate. To report a problem, see
[SECURITY.md](../SECURITY.md).

## What is worth protecting

- **What the user said:** live audio, saved recordings, transcripts, meeting files, vocabulary.
- **The user's other apps:** Dictari holds the Accessibility grant and can post key events.
- **The code that runs:** updates and Core ML models are downloaded and then executed.

## Trust boundaries

| Boundary | Untrusted side | What holds it |
|---|---|---|
| Update feed | network, the feed's host | HTTPS feed, archives signed with an EdDSA key whose public half is in `Info.plist`, notarized Developer ID builds |
| Model files | Hugging Face and its CDN | `ModelIntegrityManifest.json` pins a revision and the size and SHA-256 of every file; unlisted Core ML bundles and symbolic links are refused before anything is loaded |
| Local MCP server | every other process on the Mac, web pages | off by default; no socket is open until the user enables access; bound to `127.0.0.1`; bearer token on every route, `/health` included; requests with an `Origin` or a foreign `Host` are refused; each data type has its own switch, read again on every call from both the running app and the saved settings; at most 16 connections, each closed after 10 s without a complete request |
| The user's own transcription server | the program listening at that address, whoever wrote it | off until the user sets it up; only `127.0.0.1` and `::1`, as literal addresses that are never looked up, and only over `http`; the address is checked again every time the settings are read; redirects are refused and system proxies ignored, so Dictari sends the audio nowhere else; time limit on the whole exchange, 1 MB limit on the answer; control characters and line breaks are removed from the text it sends (see below for spoken punctuation); the optional key is in the Keychain, tied to one address and port |
| Agent proposals | the connected agent | agents can only *propose* vocabulary changes; nothing is applied until the user approves it, and the approval shows the entry that will really change, not the word the agent wrote |
| Text delivery | the app in front | password fields and secure input never receive synthetic input; if the front app changes before delivery, the text goes to the pill instead |
| Imported files | whoever made them | vocabulary and settings packages are bounded in size and entry count and rejected whole when malformed |

Dictari does not see the keyboard. The shortcut is a registered hot key, and Live Typing learns
*that* a key was pressed from the system idle timer, never which one.

## Attackers considered

- A web page or a sandboxed app trying to reach the MCP port.
- Another user account on the same Mac. `~/Library` is private to its owner, and the MCP token
  file is readable by its owner only.
- Someone controlling the network, or the hosts serving models and the update feed.
- A connected agent that is wrong or manipulated by text it has read.

## Accepted on purpose

- **History, recordings and vocabulary are ordinary files**, not encrypted by Dictari. A process
  running as the user can read them, as it can read the user's documents. FileVault covers a lost
  Mac.
- **The MCP token is a file, not a Keychain item.** Clients need it in plain text in their own
  configuration, so the Keychain would add prompts and no protection against the same user.
- **What an agent reads leaves Dictari's control.** With access on, transcripts go to whichever
  AI provider that agent uses. The switch is the user's decision, and the server says so in
  `get_capabilities`.
- **What a local server does with the audio is out of Dictari's control.** It can store it or send
  it on. Dictari also cannot tell which program answers: if the chosen one is not running, another
  process on the Mac could listen on its port and receive the next recording. Choosing the server is
  the user's decision, and the settings card says so before it is turned on.
- **With spoken punctuation on, a local server can cause a line break** by writing the words for one
  ("new line"), as any engine does when the user says them. In a terminal that runs the line. Both
  settings are off by default, and turning spoken punctuation off for these servers would take the
  feature away from people who use their own model.
- **The app is not sandboxed.** Before it pastes, it asks other apps through Accessibility what has
  focus, and the sandbox does not allow that.
- **Pasting goes through the general pasteboard**, so other software watching the clipboard can
  see the text. The previous contents are restored afterwards when that setting is on.
- **When macOS cannot say what has focus, Dictari pastes.** See [PRODUCT.md](PRODUCT.md).

## Not a vulnerability

- Reading Dictari's files, or its token, as the same user or as root.
- Posting events into other apps after the user granted Accessibility: that is the feature.
- `DICTARI_*` environment variables. They are development harnesses, and whoever can set them can
  already run code as the user.
- `SUPublicEDKey` in the repository. It is the public half.
- Diagnostics on disk. The activity log has no field for text, app names or clipboard contents;
  next to it are Apple's own MetricKit reports. They leave the Mac only through an explicit export.

## Where secrets live

None are in the repository. The Sparkle private key, the Developer ID certificate and the
notarization credentials are in the maintainer's login Keychain (see `scripts/appcast.md`).
`Local.xcconfig`, which names a signing identity, is ignored by git. The MCP token is created on
each Mac at `~/Library/Application Support/Dictari/mcp-token`. The key of a local transcription
server, when it needs one, is in the user's login Keychain; `settings.json` only records that there is one.

## Rules for changes

- A new network destination, listening socket, entitlement or permission needs a reason in the
  pull request and a line in the table above.
- Anything that reads the MCP switches fails closed: a missing or unreadable setting means no.
- Never add a free-text field to the diagnostics schema.
- Do not bring back a `CGEventTap`.
