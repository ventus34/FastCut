# FastCut

[![CI](https://github.com/ventus34/FastCut/actions/workflows/ci.yml/badge.svg)](https://github.com/ventus34/FastCut/actions/workflows/ci.yml)

Minimalist, keyboard-first macOS 14.0+ native video trimmer for fast lossless cuts without re-encoding, built in the spirit of [FastCull](https://github.com/ventus34/FastCull) and Avidemux Copy mode.

## Features

- **Lossless Stream Copy Export**: Uses FFmpeg (`-c copy`) to trim and remove segments without re-encoding video or audio streams. Never silently falls back to transcoding.
- **Native Playback & MKV/WebM Preview Mode**: `AVPlayerLayer` hardware-accelerated playback for `MP4`/`MOV`/`M4V` with coalesced scrubbing, single-frame stepping, and skip-removed playback (`P`). Non-AVFoundation containers (`MKV`, `WebM`, `TS`/`MTS`) use on-demand FFmpeg frame extraction while preserving full Stream Copy cutting.
- **Timeline Editing**: Shift-drag or set A/B markers to select a range. Press `K` to keep it, then repeat to add more segments from the same recording. Export them together with **Single File** or individually with **Segments**.
- **Timeline Ergonomics**: Asynchronous thumbnail strip, hover timestamps, pinch/button/keyboard zoom (`⌘+` / `⌘-` / `⌘0`), kept and removed ranges, and dashed Stream Copy boundary hints.
- **Session Resume**: Automatically saves your last session with file size & modification checks so you can resume right where you left off.
- **Extended Lossless Operations**:
  - **Single File** or **Separate Segments** (`_part01`, `_part02`, …).
  - **Container Remuxing** across `MP4`, `MOV`, `M4V`, `MKV`, and `WebM` with explicit codec compatibility checks.
  - **Lossless Audio Extraction** (`M4A`, `MP3`, `Opus`, `FLAC`, `WAV`, `AC3`, `MKA`) with multi-track selection.
  - **Merge Compatible Videos** (`⇧⌘M`) with pre-merge codec/resolution/pixel-format/audio validation.
  - **Experimental Smart Cut** (opt-in only for 8-bit SDR H.264/HEVC): re-encodes only partial boundary GOPs while stream-copying the interior body.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / Pause |
| `←` / `→` | Step backward / forward one frame |
| `Shift + ←` / `Shift + →` | Jump ±5 seconds |
| `↑` / `↓` | Jump to previous / next keyframe |
| `Home` / `End` | Jump to start / end |
| `A` / `B` | Set selection start / end at playhead |
| `Shift` + drag | Select a range on the timeline |
| `D` / `Backspace` | Remove selected range |
| `K` | Keep the first selected range or add another to the output |
| `Esc` | Clear A/B selection |
| `P` | Toggle Skip Removed Sections during playback |
| `Cmd + +` / `Cmd + -` / `Cmd + 0` | Zoom in / out / reset timeline |
| `Cmd + Z` / `Cmd + Shift + Z` | Undo / Redo |
| `Cmd + O` | Open video file |
| `Cmd + S` | Review plan & export |
| `Cmd + Shift + M` | Merge compatible videos |
| `F` | Toggle full screen |
| `?` / `Cmd + /` | Show keyboard shortcuts |

## Requirements & FFmpeg Notes

- **macOS 14.0+** (Apple Silicon or Intel).
- **FFmpeg & ffprobe**: FastCut locates `ffmpeg` and `ffprobe` via `FASTCUT_FFMPEG_PATH` / `FASTCUT_FFPROBE_PATH`, inside the app bundle (`Contents/Resources/bin`), `/opt/homebrew/bin`, `/usr/local/bin`, or `PATH`.
- Install locally with Homebrew:
  ```bash
  brew install ffmpeg
  ```
- **Limitations**:
  - Stream Copy cuts snap to verified keyframes/access points; exact frame-level cuts inside a GOP require explicit opt-in to **Smart Cut (Experimental)**.
  - Smart Cut is intentionally restricted to 8-bit SDR H.264/HEVC; 10-bit and HDR sources remain strictly lossless Stream Copy.
  - Note on FFmpeg distribution: If bundling FFmpeg binaries in future releases, review FFmpeg's LGPL/GPL build configuration and license obligations.

## Build, Test & Releases

```bash
# Build debug binary
swift build

# Run unit and integration tests
swift test --enable-swift-testing

# Run tests with Command Line Tools only (without Xcode.app)
swift test --disable-xctest --enable-swift-testing \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks

# Build release app bundle (build/FastCut.app)
./scripts/build-app.sh
open build/FastCut.app
```

- **CI ([ci.yml](.github/workflows/ci.yml))**: Runs `swift test --enable-swift-testing`, builds `FastCut.app`, verifies `codesign`, and uploads `FastCut-macos.zip`.
- **Releases ([release.yml](.github/workflows/release.yml))**: Pushing a tag `v*` builds a Universal Binary (`arm64` + `x86_64`), packages `.zip` and `.dmg` installers with `SHA256SUMS.txt`, and publishes a GitHub Release.
