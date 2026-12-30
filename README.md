# Audio Capture

**Native macOS menu bar audio recorder & 100% local TinyASR transcription — no cloud, no bots, no subscriptions.**

[![Latest Release](https://img.shields.io/github/v/release/Mieraidihaimu/audio-capture?style=flat-square)](https://github.com/Mieraidihaimu/audio-capture/releases/latest)
[![macOS 26+](https://img.shields.io/badge/macOS-Tahoe%2026%2B-blue?style=flat-square&logo=apple)](https://github.com/Mieraidihaimu/audio-capture)
[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-orange?style=flat-square&logo=swift)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-green?style=flat-square)](LICENSE)

Audio Capture uses Apple's native Core Audio process taps and ScreenCaptureKit to record system or per-app audio alongside your microphone, then transcribes everything locally on your Mac with Core ML.

---

## Install

### Download DMG
Download the latest universal build (Apple Silicon & Intel) from [**GitHub Releases**](https://github.com/Mieraidihaimu/audio-capture/releases/latest), open the `.dmg`, and drag **Audio Capture.app** to **Applications**.

### Homebrew Cask
```sh
brew install --cask https://raw.githubusercontent.com/Mieraidihaimu/audio-capture/main/Casks/audio-capture.rb
```

> [!NOTE]
> If macOS Gatekeeper warns that an unsigned build cannot be opened, run:
> ```sh
> xattr -cr "/Applications/Audio Capture.app"
> ```

---

### Permissions stopped working after an update?
Builds without a Developer ID signature look like a new app to macOS each time, so System Settings can show a permission as on while it no longer applies. Quit the app, reset the old entries, then reopen it and allow access again:
```sh
for service in Microphone AudioCapture ScreenCapture Accessibility; do
  tccutil reset "$service" local.poc.AudioCapture
done
```

---

## Why Audio Capture?

- **Zero-bot meeting capture:** Records directly via Core Audio process taps and ScreenCaptureKit — no intrusive bot ever joins your Zoom, Meet, or Teams call.
- **100% local & private:** Audio files and TinyASR transcription never leave your Mac. Works offline from the first launch with the bundled TinyASR models.
- **Native & lightweight:** Written in Swift and SwiftUI as a universal binary for macOS Tahoe 26+. Lives quietly in your menu bar.
- **Open source (MIT):** Inspect every line of audio capture, storage, and transcription code.

---

## Key Features

### 1. Flexible System & Mic Recording
Click the waveform icon in the menu bar and choose **Start Recording** (or press the global capture shortcut):

| Source | What it captures | macOS permission |
| --- | --- | --- |
| **All output · Core Audio** | System-wide playback through a private process tap (default). | System Audio Recording |
| **Selected app** | Output from a specific app's Core Audio processes. | System Audio Recording |
| **ScreenCaptureKit** | System audio from a stream attached to the main display. | Screen & System Audio Recording |

- Optionally enable **Include microphone** to record your voice onto a separate local track (`microphone.caf` alongside `system.caf`, 32-bit float PCM).
- An interactive **Setup Guide** (`OnboardingView`) checks live macOS permission status and deep-links straight to System Settings.

### 2. Push-to-Talk Dictation Anywhere
- Hold **Option–Space** (or **Control–Shift–Space**) from any app to dictate, and release to transcribe.
- A floating waveform overlay responds to your mic level, transcribes locally with TinyASR, copies the text to your clipboard, and optionally **auto-pastes (`⌘V`)** into the active app while restoring your previous clipboard.

### 3. On-Device Meeting Intelligence & Live Scratchpad Synthesis
- **100% Local Briefs (`FoundationModels`):** Automatically or on-demand synthesize recordings and your timestamped Live Scratchpad notes into structured **Executive Summaries, Key Decisions, Action Items, and Open Questions** using Apple Intelligence on macOS 26+.
- **Long-Meeting Map-Reduce:** Automatically chunks long meetings along utterance boundaries and fuses segment digests with your scratchpad notes and `⌘⇧M` bookmarks.
- **Clickable Timestamp Citations & Reminders:** Click any `[MM:SS]` badge on a decision or action item to jump straight to that moment in audio playback, copy as Obsidian/Notion-ready Markdown, or send tasks straight to **Apple Reminders**.

### 4. Searchable Library, Unified Timeline & Exports
- **Full-text search (SQLite FTS5):** Instantly search across all transcripts and generated meeting briefs in the Library window.
- **Merged Session Timeline:** When both system and microphone tracks exist, copy or export a single chronological, speaker-labeled Markdown timeline (`System:` vs `You:`).
- **Multiple export formats:** Plain Text (`.txt`), Markdown (`.md`), Meeting Brief (`.md`), SubRip (`.srt`), WebVTT (`.vtt`), and compressed **M4A (`.m4a`)** audio.
- **Live Scratchpad & Bookmarks:** Take timestamped notes or drop `⌘⇧M` bookmarks while recording, and play back audio directly inside the transcript detail view.

### 5. Offline TinyASR transcription

Choose the spoken language under **Settings → Recording → Transcription model** for both recordings and dictation. TinyASRSwift requires an explicit language. Audio Capture uses your previous supported language or defaults to English. The matching language pack and Silero voice activity detector run locally without a first-use download.

Each track gets its own transcript with lines such as `[01:23] Welcome back.` Minutes continue past 59. Dictation copies just the spoken text.

### 6. Apple Shortcuts & Automation
Built-in `AppIntents` actions for Apple Shortcuts:
- **Start Audio Recording**
- **Stop Audio Recording**
- **Toggle Dictation**
- **Get Latest Transcript**
- **Summarize Latest Meeting**

---

## Storage & Privacy

Recordings are saved locally in:
```
~/Library/Application Support/Audio Capture/Recordings/<session>/
```
Each session folder can contain `system.caf`, `microphone.caf`, `system.txt`, `microphone.txt`, `bookmarks.json`, `scratchpad.json`, and `brief.json`. Audio and synthesis never leave your Mac.

---

## Build from Source

Requires **macOS Tahoe 26+** and **Xcode 26+** (`xcode-select`).

```sh
git clone https://github.com/Mieraidihaimu/audio-capture.git
cd audio-capture
swift test
./build.sh
open "build/Audio Capture.app"
```

`./build.sh` builds a universal (`arm64` + `x86_64`) binary, fetches and SHA-256-verifies the bundled TinyASR model files (about 1.3 GB compressed), and signs the bundle with your Apple Development or Developer ID certificate if you have one (otherwise ad hoc, which loses macOS permissions on every rebuild). Set `TINYASR_CACHE_DIR` to reuse an existing model cache, or run `./package-dmg.sh` to create a distributable `.dmg`.

See [CONTRIBUTING.md](CONTRIBUTING.md) for architecture notes and PR guidelines.

---

## License

Released under the [MIT License](LICENSE).
