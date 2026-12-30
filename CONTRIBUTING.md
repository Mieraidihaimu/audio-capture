# Contributing to Audio Capture

Thank you for your interest in contributing to **Audio Capture**!

## Prerequisites

- **macOS Tahoe 26.0 or later** (required for Core Audio process taps and SDK)
- **Xcode 26 or later** with Command Line Tools (`xcode-select`)
- Swift 6.2+

## Getting Started

1. Fork and clone the repository:
   ```sh
   git clone https://github.com/Mieraidihaimu/audio-capture.git
   cd audio-capture
   ```

2. Run the test suite:
   ```sh
   swift test
   ```

3. Build the universal `.app` bundle (this also downloads and verifies the bundled TinyASR language packs and Silero VAD):
   ```sh
   ./build.sh
   open "build/Audio Capture.app"
   ```
   > **Tip:** To reuse a directory containing the compressed archives listed in `TinyASR.sha256`, set `TINYASR_CACHE_DIR` before running `./build.sh`.

4. Optionally package a distributable `.dmg`:
   ```sh
   ./package-dmg.sh
   ```

## Project Structure

- `Sources/AudioCaptureApp.swift` — App entry point, menu bar UI, and window scenes
- `Sources/Recorder.swift` — Recording lifecycle, audio levels, and dictation clipboard/auto-paste
- `Sources/ProcessTap.swift` — Core Audio process taps and private aggregate device setup
- `Sources/OtherInputs.swift` — ScreenCaptureKit system audio & `AVAudioEngine` microphone capture
- `Sources/SessionTranscriber.swift` — TinyASR transcription pipeline
- `Sources/TranscriptLibrary.swift` & `Sources/TranscriptSearchIndex.swift` — Session storage, exports, and SQLite FTS5 search
- `Sources/TranscriptsView.swift` — Library window, audio playback bar, and export menus
- `Sources/ScratchpadView.swift` & `Sources/BookmarkShortcut.swift` — Live scratchpad and `⌘⇧M` bookmarks
- `Sources/OnboardingView.swift` — Live macOS permission checklist
- `Sources/AudioCaptureIntents.swift` — App Intents & Apple Shortcuts integration
- `Tests/AudioCaptureTests/` — Swift Testing unit tests

## Pull Request Guidelines

- Keep changes focused and small.
- Add or update unit tests in `Tests/AudioCaptureTests/` for new logic or bug fixes.
- Ensure `swift test` passes before opening a PR.
- Preserve existing comments and documentation unless your change alters the documented behavior.
