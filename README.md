# glassbar

Small native macOS menu bar apps with Liquid Glass panels. Each one is a single Swift binary with no dependencies,
built from source in seconds, using a few dozen megabytes of memory and next to no CPU while idle.

| App | What it does |
| --- | --- |
| [Spotify Bar](#spotify-bar) | The current Spotify track in the menu bar and around the notch, with controls. |
| [AI Limits](#ai-limits) | Several accounts of the Claude and ChatGPT desktop apps, and how much of their limits is left. |
| [Toolbox](#toolbox) | Screen text, translation, GIFs, colors, sound, clipboard, dictation, text actions, window tiling and a voice assistant. |
| [Pulse](#pulse) | CPU, memory, temperature, fans, and the apps using them, measured like Activity Monitor. |

## Download

Every push to `main` builds all four apps on GitHub Actions: open the latest run under Actions and download
`glassbar-apps`. Tagged versions (`v1.0`, …) also go to [Releases](../../releases). These builds are signed ad hoc,
so macOS asks once: right-click the app, choose Open, then confirm.

Needs an Apple silicon Mac with macOS 26 or newer (Spotify Bar also runs on macOS 14 and newer).

## Build it yourself

```sh
sh build.sh              # builds every app, installs it in /Applications and starts it
sh build.sh pulse        # one app
sh pulse/build.sh        # build only, the app stays in pulse/
```

Needs the Xcode Command Line Tools.

Builds are signed with a code signing certificate named `menubits local signing` from your login keychain when it
exists, so macOS keeps the permissions you gave across rebuilds. Without it they are signed ad hoc and macOS asks
again after every rebuild. To make one: Keychain Access → Certificate Assistant → Create a Certificate, certificate
type Code Signing, with that name.

## Spotify Bar

- The playing track in the menu bar, or just an icon.
- A panel with the artwork, play/pause, previous, next and a progress bar you can drag to seek.
- The notch becomes a small island: a thin progress line under it while music plays, a player when you point at it,
  and a short notice on a new song or when the charger is plugged in or out.
- Idle, it animates nothing and redraws about once per 1% of the song.
- Asks once for permission to control Spotify (Settings → Privacy & Security → Automation).

## AI Limits

- Keeps any number of accounts for the Claude and ChatGPT desktop apps. Each extra account lives in its own data
  folder (`~/.claude-profiles/`, `~/.chatgpt-profiles/`), so switching quits the app and opens it on that folder.
  Logins are never copied between folders.
- Shows the limits of every account in the menu bar and the panel, as used or remaining. ChatGPT limits come from
  each account's `auth.json`; Claude limits come from a claude.ai web view you sign in to yourself. Both use
  undocumented endpoints and may break.
- Copies the list of local Claude Code chats to the account being opened, so every account shows the same chats
  (turn it off in the panel). Entries it replaces are backed up in `~/.claude-profiles/.backup`. Regular claude.ai
  chats stay with their account.
- Waits for an app update that installs on quit before it reopens the app, tries twice, and logs each step:
  `log show --last 1h --predicate 'subsystem == "local.ailimity"'`.
- Hands the sign-in link from the Claude email straight to the right window.

## Toolbox

| Shortcut | Tool |
| --- | --- |
| ⌃⌥T | Grab text: select an area of the screen and its text is copied. |
| ⌃⌥E | Translate the text in an area of the screen. |
| ⌃⌥G | Record an area of the screen as a GIF. |
| ⌃⌥C | Pick a color anywhere on screen; its hex value is copied. |
| ⌃⌥S | Switch to the next sound output. |
| ⌃⌥M | Deafen: mute the microphone and the sound together. |
| ⌃⌥V | Clipboard history, kept in memory only; entries password managers mark as secret are skipped. |
| ⌃⌥D | Dictation into any app, recognized on this Mac. |
| ⌃⌥A | Text actions on the selection: translate, fix spelling, read aloud, search the web, change case, or ask Claude to explain, rewrite or reply. |
| ⌃⌥B | Hide or show the other menu bar icons. |
| ⌃⌥← ⌃⌥→ | Left or right half of the screen; press again for ⅔ and ⅓. |
| ⌃⌥↑ ⌃⌥↓ | Fill the screen, or put the window back. |
| ⌃⌥ U I J K | Window corners. |
| ⌃⌥Space | Talk to Xera, the voice assistant. |

- Volume per app, in the panel.
- Drop images or videos on the icon to shrink them. Results and recordings go to `~/Movies/Toolbox`; originals stay.
- Needs Screen Recording (screen text, GIFs), Accessibility (windows, selected text, typing), Microphone
  (dictation, Xera) and System Audio Recording (volume per app), each asked for on first use.
- Hiding icons uses a private macOS 27 API, the way [Hidden Bar](https://github.com/consolelabs/hidden) does
  (MIT, see `toolbox/LICENSE-HiddenBar`). Apps running outside `/Applications` are hidden along with them.

### Xera, the voice assistant

Xera speaks Polish and runs entirely on your Mac: nothing you say leaves it.

- Wakes on "Cześć Xera", two claps or ⌃⌥Space. While she listens for her name the microphone stays open (macOS shows
  the orange dot); what she hears is recognized on this Mac and dropped. Off by default; turn it on in the panel.
- Opens and quits apps, closes windows, controls music and volume, searches, sets reminders, translates and
  remembers what you tell her. Plain rules handle these orders; everything else goes to the language model.
- Reads the screen or the open Discord chat when you ask about it, explains it, gives ideas and chats.
- Drafts a Discord reply as you, in the other person's language, and sends it in the background only after you say
  "wyślij".
- You can talk over her; echo cancelling keeps her own voice out.
- Memory is one file, `~/Library/Application Support/Xera/memory.json`. "Zapomnij wszystko" deletes it.
- The language model is Gemma 4 E4B in llama.cpp, started only for a conversation and stopped a minute after.
  Without it, Apple's on-device model answers. Her voice is Supertonic 3 (Apache-2.0, see
  `toolbox/LICENSE-speech-swift`); without it, the system voice.
- Files she needs, in `~/Library/Application Support/Xera/` and not in this repository: `engine/llama-b13269/` from
  ggml-org/llama.cpp, `model/gemma.gguf` (gemma-4-E4B-it-Q4_0 from ggml-org) and `voice/`
  (aufklarer/Supertonic-3-CoreML), about 5 GB together.
- A small local model has limits: orders and replies work well, open-ended reasoning less so.

## Pulse

- CPU and memory use as percentages in the menu bar.
- A panel with total CPU split into user and system, every core grouped by type, recent history, temperature,
  fan speed, uptime and load.
- Memory the way Activity Monitor counts it (apps, wired, compressed), swap and memory pressure.
- The apps using the most CPU or memory, with their helpers counted in. Your own processes are read straight from
  the kernel: CPU time to the nanosecond and the same memory figure as Activity Monitor. System processes are read
  through `ps`, which gives resident memory; `kernel_task` cannot be read without administrator rights.
- Reads the sensors and the app list only while the panel is open.

## Third-party code

`toolbox/LICENSE-HiddenBar` (MIT) and `toolbox/LICENSE-speech-swift` (Apache-2.0) cover the parts they name.

## License

MIT, see [LICENSE](LICENSE). The third-party parts above keep their own licenses.
