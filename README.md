# FastCut

[![CI](https://github.com/ventus34/FastCut/actions/workflows/ci.yml/badge.svg)](https://github.com/ventus34/FastCut/actions/workflows/ci.yml)

Minimalist, keyboard-first macOS 14.0+ native video trimmer for fast lossless cuts without re-encoding, built in the spirit of [FastCull](https://github.com/ventus34/FastCull) and Avidemux Copy mode.

## Features

- **Lossless Stream Copy Export**: Uses FFmpeg (`-c copy`) to trim, split, reorder, and remove segments without re-encoding video or audio streams. Never silently falls back to transcoding.
- **Native Playback & MKV/WebM/TS Preview**: `AVPlayerLayer` hardware-accelerated playback for `MP4`/`MOV`/`M4V` with variable playback speed (`0.25×`–`4×`), audio track switching, mute (`M`), jump-to-timecode (`⌘G`), single-frame stepping, and skip-removed playback (`P`). Non-AVFoundation containers (`MKV`, `WebM`, `TS`/`MTS`) provide FFmpeg frame previews, keyframe thumbnails, and optional instant lossless `.mov` temporary preview remuxing.
- **Timeline Editing & Audio Waveform**: Asynchronous thumbnail strip, audio waveform visualization, embedded chapter markers, hover frame preview, pinch/button/keyboard zoom (`⌘+` / `⌘-` / `⌘0`), interactive edge-handle dragging with optional Snap to Keyframes (`S`), quick trim (`[` / `]`), split (`C`), toggle (`X`), invert (`I`), segment labeling & reordering, and dashed Stream Copy boundary hints.
- **Multi-Window & Background Queue**: Open independent windows (`⌘N`), queue multiple exports/merges in the background, and keep recent sessions (`File → Open Recent`) with file size & modification checks.
- **Extended Lossless Operations**:
  - **Single File** or **Separate Segments** (custom filename templates `{name}_part{index}_{label}`).
  - **Container Remuxing** across `MP4`, `MOV`, `M4V`, `MKV`, and `WebM` with explicit codec compatibility checks.
  - **Lossless Audio Extraction** (`M4A`, `MP3`, `Opus`, `FLAC`, `WAV`, `AC3`, `MKA`) with multi-track selection.
  - **Merge Compatible Videos** (`⇧⌘M` or drop 2+ files) with pre-merge codec/resolution/rotation/pixel-format/audio/container validation.
  - **Lossless Transforms & External Tracks**: Container rotation (`R` / `⇧R`), metadata stripping (GPS/camera tags), external audio mux/replace, and external `.srt`/`.vtt`/`.ass` subtitles.
  - **Auto-Detection & Smart Splitting**: FFmpeg `silencedetect`, `blackdetect`, and `scdet` scene detection, plus splitting by embedded chapters, fixed duration, or target file size.
  - **Snapshots & Cut Lists**: Export current frame (`⇧⌘E`) to PNG/JPEG/HEIC, copy YouTube chapters, and import/export JSON, CSV, or CMX 3600 EDL cut lists.
  - **Experimental Smart Cut** (opt-in only for 8-bit SDR H.264/HEVC): re-encodes only partial boundary GOPs while stream-copying the interior body.

## Screenshots

### WebM frame preview

![FastCut previewing a WebM video above the timeline and audio waveform](docs/screenshots/webm-preview.png)

### Timeline with multiple segments

![FastCut timeline with three kept segments and dashed keyframe boundaries](docs/screenshots/timeline-segments.png)

### Stream Copy export plan

![FastCut export dialog with the planned output duration, kept segments, and selected streams](docs/screenshots/export-plan.png)

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / Pause |
| `J` / `L` | Slow down / Speed up playback (`0.25×` – `4×`) |
| `M` | Mute / Unmute audio |
| `←` / `→` | Step backward / forward one frame |
| `Option + ←` / `→` | Jump ±1 second |
| `Shift + ←` / `Shift + →` | Jump ±5 seconds (configurable in Settings) |
| `Shift + Option + ←` / `→` | Jump ±30 seconds |
| `↑` / `↓` | Jump to previous / next keyframe |
| `Home` / `End` | Jump to start / end |
| `Cmd + G` | Jump to timecode |
| `[` / `]` | Trim start / end to playhead |
| `C` | Split segment at playhead |
| `X` | Toggle kept / removed segment at playhead |
| `A` / `B` | Set selection start / end at playhead |
| `Shift` + drag | Select a range on the timeline |
| `D` / `Backspace` | Remove selected range |
| `K` | Keep the first selected range or add another to the output |
| `I` | Invert kept and removed ranges |
| `S` | Toggle Snap to Keyframes |
| `Esc` | Clear A/B selection |
| `P` | Toggle Skip Removed Sections during playback |
| `R` / `Shift + R` | Rotate 90° CW / CCW (lossless) |
| `Cmd + +` / `Cmd + -` / `Cmd + 0` | Zoom in / out / reset timeline |
| `Cmd + Z` / `Cmd + Shift + Z` | Undo / Redo |
| `Cmd + O` / `Cmd + N` | Open video file / New window |
| `Cmd + S` / `Cmd + Shift + S` | Review plan & export / Quick Export to queue |
| `Cmd + Shift + E` | Save frame snapshot |
| `Cmd + Shift + M` | Merge compatible videos |
| `Cmd + ,` | Open Settings |
| `F` | Toggle full screen |
| `?` / `Cmd + /` | Show keyboard shortcuts |

## Requirements & FFmpeg Notes

- **macOS 14.0+** (Apple Silicon or Intel).
- **FFmpeg & ffprobe**: FastCut locates `ffmpeg` and `ffprobe` via `FASTCUT_FFMPEG_PATH` / `FASTCUT_FFPROBE_PATH`, Settings (`⌘,`), inside the app bundle (`Contents/Resources/bin`), `/opt/homebrew/bin`, `/usr/local/bin`, or `PATH`.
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
