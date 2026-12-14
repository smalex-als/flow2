# Flow2

> Native macOS push-to-talk dictation with OpenAI transcription and fast text insertion back into
> the app you were using. Two shortcuts, two modes: say it, or say it and get it translated.

## Three Modes

Which shortcut you hold decides what comes out. Push-to-talk gives you no chance to state the
intent afterwards, so the mode is the key, not a setting.

| Mode | Default shortcut | Result |
| --- | --- | --- |
| **Dictate** | `⌃⌥Space` or Right Ctrl | The transcript exactly as recognized, in the language you spoke |
| **Dictate & Translate** | `⌃Space` or Right Command | The transcript in your target language |
| **Smart Dictate** | `⌥⌘Space` | Nothing, until you accept it — the transcript appears in a panel first |

`Dictate` never sends your text to a second model. `Dictate & Translate` always does — you held
that key on purpose. `Smart Dictate` sends it only when you press one of the panel's buttons.

Existing installations keep their saved combinations. In `Settings → Shortcuts`, click a field
to change a combination. The two switches under **Additional shortcuts** let you turn Right Ctrl
and Right Command on or off independently.

The recording indicator appears as soon as you press the shortcut. If you release it before
250 ms of audio, Flow2 discards the take and keeps the indicator visible for another 300 ms.
The microphone stops on release. Press again during that interval to start a fresh take in
the same panel. Pressing another key or clicking while holding Right Ctrl or Right Command
cancels the take immediately.
Single modifiers need Accessibility access for use in other apps.

### Smart Dictate

The other two modes put the transcript straight into the app you were using. Smart Dictate shows it
next to your caret and waits. From there it can be made **Shorter**, **Longer**, or **Formal**, or
**Translated** into your target language — each button reshapes the text in the panel, and they can
be used one after another. **Insert** puts the current version in; **Discard** throws it away.

Reshaping happens before insertion for a reason. Editing text that is already in somebody's document
means finding it again and proving it has not moved, which cannot be done reliably in every app —
so nothing is written until there is something to write that you have already approved.

The panel never takes keyboard focus, because the field you were typing in has to keep it: that is
where the text is going. Everything in the panel is therefore clicked rather than typed.

## Highlights

- 🎙️ Hold a global shortcut to record, release to transcribe
- 🌍 A dedicated shortcut that returns a language of your choosing, from any language or a named one
- 📚 Preferred terms dictionary for names, products, and custom spellings
- 📝 Native insertion for apps like Notes
- 💻 Dedicated typing path for `Terminal` and `iTerm`
- 📋 Paste fallback when direct insertion is not available
- 🕘 Persistent transcript history with `Copy` and `Delete`
- 📊 Words dictated, words per day, and speaking rate
- ✨ `Smart Dictate` previews the transcript and can reshape it before anything is inserted
- 🍎 Menu bar controls, launch-at-login, and a debug log in Settings

## How It Works

1. Press and hold the shortcut for the mode you want.
2. Speak.
3. Release the shortcut.
4. Flow2 transcribes the audio with OpenAI.
5. In `Dictate & Translate`, Flow2 translates the transcript into your target language.
6. The result is saved into transcript history.
7. Flow2 inserts the text back into the target app — except in `Smart Dictate`, where it shows the
   transcript and inserts nothing until you accept it.

You can record the next passage while Flow2 transcribes, translates, or inserts the previous one.
Flow2 processes finished recordings in order, with each recording's own mode, settings, and target
app. Only microphone startup, recording, and audio file finalization occupy the recorder.
If a new recording starts before a Smart Dictate preview or translation error arrives, the earlier
transcript stays in history and its panel stays closed.

If translation fails, Flow2 saves the original transcript and inserts nothing. A panel beside the
caret offers **Retry translation**, **Copy original**, and **Dismiss**, without taking keyboard
focus. Retry uses the original language settings and context, with the current API key, and resumes
insertion when translation succeeds. Dismiss keeps the original in history; starting a new recording
also closes the recovery panel. Recovery is available while that panel remains open.

## AI Pipeline

### 1. Transcription

- Endpoint: `POST /v1/audio/transcriptions`
- Default model: `gpt-transcribe`
- Runs for every recording, in both modes

### 2. Translation

- Endpoint: `POST /v1/chat/completions`
- Default model: `gpt-6-luna`
- [Latest models](https://developers.openai.com/api/docs/models) in Settings include `gpt-6-luna`, `gpt-6.1-terra`, `gpt-6.2-sol`, and `gpt-6.3-astra`
- [Earlier models](https://developers.openai.com/api/docs/models/all) remain selectable below the divider, including `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6.2-astra`, and `gpt-6-astra`
- Smart Dictate uses the selected model for rewrites and translation
- Runs on every `Dictate & Translate` recording, and never on plain dictation
- Source language is either a named one or `Any language`, where the model works it out
- With `Any language`, text already in the target language is returned unchanged
- Translates without correcting, rewriting, or summarizing
- Uses a limited recent-history context only to resolve ambiguity
- Accepts a preferred-terms list so the model gives priority to your spellings

### Preferred Terms Dictionary

Add one preferred term per line in Settings:

```text
ChatGPT
Smalex
iTerm2
Flow2
```

These terms are sent to `gpt-transcribe` as `keywords[]` hints in both modes, and are passed into
translation as authoritative spellings.

## Insertion Paths

Flow2 tries the most appropriate path for the current app:

1. `Accessibility` insertion for native macOS text fields
2. Terminal typing path for `Terminal` and `iTerm`
3. Pasteboard + the target app's Paste menu command, falling back to `Cmd+V` sent to that process

The paste path waits one second before restoring the previous clipboard contents. If you copy
something new while the paste is in flight, your new clipboard wins and nothing is put back.
Dispatching Paste does not confirm that text appeared in the field; diagnostics report the
delivery method and mark the result as unverified. Flow2 checks keyboard-event access before
sending synthetic keystrokes.

## Recordings on Disk

Audio is temporary. A recording is deleted as soon as transcription succeeds, and is only kept
while a `Failed Recording` entry in history can still retry it — deleting that entry, or letting
it age out of history, removes the file too. Anything left over from a crash or force quit is
swept on the next launch.

## Menu Bar

Flow2 lives in the menu bar. With no window open it stays out of the Dock and out of `⌘Tab`,
and closing its last window puts it back there. While a window *is* open it behaves as an ordinary
app, which is what keeps the menu bar — and with it `⌘V` in the API key field — working.

The menu bar extra supports:

- Current status, and a warning when the system refused one of the shortcuts
- Start recording in either mode, with each mode's shortcut shown next to it
- Stop the recording in flight
- Show the main Flow2 window
- Open Settings
- Quit the app (`⌘Q`, which the menu carries itself since Flow2 usually has no menu bar)

## Settings

Changes apply as you make them — there is no Save button, so the menu bar and the settings window
can never disagree. Typed fields (API key, dictionary) are written once typing settles, or when
you leave the tab.

- **General** — OpenAI API key, translation languages (`From` / `To`) and model, `Launch Flow2 at login`
- **Dictionary** — preferred terms, one per line
- **Shortcuts** — one combination per mode plus optional Right Ctrl and Right Command bindings
- **Permissions** — `Accessibility` and `Microphone` status, the buttons that ask for them, and the
  path of this copy of the app
- **Diagnostics** — the outcome of the last insertion and the debug log

### Upgrading from an earlier version

Configurations written before the two-mode split are migrated on first launch. Your old main
shortcut keeps the mode it used to produce: if `Auto-translate Russian to English` was on it
becomes `Dictate & Translate`, otherwise it becomes `Dictate`, and the old no-translate shortcut
takes the other mode. `Auto-edit transcript with AI` no longer exists — `Dictate` returns the raw
transcript.

Translation languages start at `Russian → English` for an upgraded configuration, matching what
the app used to do, and at `Any language → English` for a fresh install.

## Permissions

Depending on the insertion path, Flow2 may need:

- `Microphone`
- `Accessibility`
- `Input Monitoring`

For cross-app native insertion, `Accessibility` is the important one. For synthetic key events and some terminal/paste paths, `Input Monitoring` may also be required.

## Build

Open [`Flow2.xcodeproj`](/Users/smalex/jsprojects/flow2tmp/Flow2.xcodeproj) in Xcode and run the `Flow2` scheme, or build locally:

```bash
xcodebuild -project Flow2.xcodeproj -scheme Flow2 -configuration Debug -derivedDataPath .deriveddata build
```

The repository also includes a Makefile with shortcuts for common build tasks:

```bash
make          # Build the Debug configuration
make run      # Build and launch Flow2
make test     # Run the unit tests
make clean    # Remove build products
```

To build another configuration, pass it on the command line:

```bash
make run CONFIGURATION=Release
```

## Project Layout

- `Flow2/Flow2App.swift`: app entry point, scenes, menu bar extra
- `Flow2/AppDelegate.swift`: global hotkey registration
- `Flow2/AppViewModel.swift`: recording/transcription flow, AI logic, history, status
- `Flow2/AudioRecorder.swift`: audio capture and stop finalization
- `Flow2/OpenAITranscriptionClient.swift`: multipart transcription request
- `Flow2/OpenAITranslationClient.swift`: translation step for `Dictate & Translate`
- `Flow2/OpenAIRewriteClient.swift`: the shorter/longer/formal rewrites offered by `Smart Dictate`
- `Flow2/TranscriptPreviewController.swift`: the `Smart Dictate` panel
- `Flow2/TextInsertionService.swift`: native insertion, terminal typing, paste fallback
- `Flow2/SettingsView.swift`: settings UI, including permissions and diagnostics
- `Flow2/ContentView.swift`: main window, mode buttons, summary strip, transcript list
- `Flow2/AppConfiguration.swift`: persisted config, migrations, and storage paths
- `Flow2/DictationStatistics.swift`: word counting, aggregation, and the append-only stats file
- `Flow2/SecretStore.swift`: the API key's keychain entry
- `Flow2Tests/`: unit tests for configuration migration, pasteboard restore, and level metering

## Data Storage

- Config: `~/Library/Application Support/Flow2/config.json`
- History: `~/Library/Application Support/Flow2/history.json`
- Statistics: `~/Library/Application Support/Flow2/stats.jsonl`
- OpenAI API key: the login keychain, as a generic password under `com.smalex.Flow2`

Statistics are one line of JSON per dictation and hold no transcript text — only a timestamp, a
duration, a word count, and the mode. That is what makes them safe to keep indefinitely, unlike
history, which is capped at 12 entries because it holds what you actually said.

The word count comes from the raw transcript rather than the inserted text, so translating does not
change how many words you are credited with saying. Recordings shorter than three seconds count
towards the totals but not towards the speaking rate: the silence around a two-word reply is most of
its length, and it would drag the figure well below how fast you actually speak.

Versions up to 8 wrote the API key into `config.json` in plain text. It is moved to the keychain on
first launch and the file is rewritten without it — the key only counts as migrated once the
keychain holds it, so a keychain that refuses leaves the file alone rather than losing the key.

Keychain access survives rebuilds for the same reason the Accessibility grant does: the designated
requirement names the signing certificate, not a `cdhash`. The entry is readable by other processes
running as you while the keychain is unlocked; what it buys is that the key is no longer sitting in
a plain file that any tool, sync client, or backup can read.

## Notes

- When launched outside `/Applications` or `~/Applications`, Flow2 offers to install a copy and
  relaunch it. If `/Applications` is not writable, it uses `~/Applications`. The original copy is
  kept. Replacing an existing installation requires confirmation and that copy must be closed.
  Choose `Later` to defer or `Don't Ask Again` to disable the prompt. Xcode builds and previews
  do not prompt. macOS may ask for permissions again after installation.

- `About Flow2` reports the marketing version, a build number taken from the commit count, the
  commit it was built from, and that commit's subject — so a running app can be tied to the exact
  set of changes in it. `MARKETING_VERSION` in the project is the only number to bump by hand.
- `Launch at login` is more reliable when the app is run from `/Applications/Flow2.app`
- Accessibility trust is tied to the exact app bundle path
- The main window holds only what the app produces: the two mode buttons, a strip of standing facts
  — which models run, and how much has been dictated — and the transcripts. Anything the app can
  only report on afterwards lives in Settings, under `Permissions` and `Diagnostics`

## Repository

Git remote:

```text
git@github.com:smalex-als/flow2.git
```
