# FastCut

[![CI](https://github.com/ventus34/FastCut/actions/workflows/ci.yml/badge.svg)](https://github.com/ventus34/FastCut/actions/workflows/ci.yml)

Minimalist, keyboard-first macOS 14.0+ native video trimmer for fast lossless cuts without re-encoding, built in the spirit of [FastCull](https://github.com/ventus34/FastCull) and Avidemux Copy mode.

## Features

- **Lossless Stream Copy Export**: Uses FFmpeg (`-c copy`) to trim, split, reorder, and remove segments while preserving compressed streams. PCM and FLAC audio cuts preserve the original decoded sample values, and FLAC joins rebuild lossless headers. Lossy audio conversion and video Smart Cut require explicit opt-in.
- **Native Playback & Continuous MKV/WebM/TS Playback**: `AVPlayerLayer` hardware-accelerated playback for `MP4`/`MOV`/`M4V`, plus a zero-copy-to-disk `AVSampleBufferDisplayLayer` + FFmpeg continuous decode backend (`VideoToolbox` hardware decode when available, with CPU fallback) for `MKV`, `WebM`, and `TS`/`MTS` without creating temporary `.mov` copies. Includes variable playback speed (`0.25×`–`4×`), audio track switching, embedded (`SRT`/`WebVTT`/`ASS`/`PGS`) & external subtitle preview, mute (`M`), jump-to-timecode (`⌘G`), single-frame stepping, and **Original / Edited / Export Preview** modes (`P`) plus a side-by-side **Join Inspector** (`±2 s` loop, frame-by-frame inspection, and Plan Simulation vs Encoded Output comparison). Fallbacks to temporary lossless `.mov` remuxing or frame-by-frame preview remain configurable in Settings (`⌘,`).
- **Dynamic Timeline Editing, Storyboard, Audio Waveform & Disk Cache**: Viewport- and zoom-aware thumbnail strip and multi-resolution audio waveform (`1×`–`32×`), embedded chapter markers, hover frame preview, pinch/button/keyboard zoom (`⌘+` / `⌘-` / `⌘0`), interactive edge-handle dragging with optional Snap to Keyframes (`S`), quick trim (`[` / `]`), split (`C`), toggle (`X`), invert (`I`), a drag-and-drop & keyboard-driven **Visual Storyboard** (`⌘B`, reorder with `⌘[` / `⌘]`), segment labeling & reordering, dashed Stream Copy boundary hints, and a verified LRU disk cache for keyframe indices, waveforms, and thumbnails (configurable in Settings `⌘,`).
- **Projects, Multi-Window & Crash-Safe Persistent Queue**: Save and reopen versioned `.fastcut` project files (`⌥⌘S` / `⌥⌘O`) with relative paths, relinking, and source-change warnings; open independent windows (`⌘N`); persist active and queued export/merge jobs atomically across restarts (`interrupted` recovery with in-place Retry / Retry Anyway / Retry New Name and pre-flight verification for source changes, unmounted volumes, disk space, and destination name collisions), queue multiple exports/merges in the background, and keep recent sessions (`File → Open Recent`) with file size & modification checks.
- **Presets, Batch Processing & Extended Lossless Operations**:
  - **Operation Presets & Profiles**: Save, edit, duplicate, delete, and quick-run export/split/remux profiles with language-matched audio track selection (independent of stream indices) and missing-language policies.
  - **Batch Processing (`⇧⌘B`)**: Drop or pick multiple files to choose between Merge or independent batch processing with head/tail trims, edge black-frame removal, audio language selection, metadata stripping, audio extraction, compatible remuxing, and duration splits—previewing per-file plans, deterministic non-colliding filenames, warnings, and errors before queueing.
  - **Single File** or **Separate Segments** (custom filename templates `{name}_part{index}_{label}`).
  - **Container Remuxing** across `MP4`, `MOV`, `M4V`, `MKV`, and `WebM` with explicit codec compatibility checks.
  - **Lossless Audio Extraction & Audio Conversion**: Extract audio losslessly (`M4A`, `MP3`, `Opus`, `FLAC`, `WAV`, `AC3`, `OGG`, `AIFF`, `MKA`) with multi-track selection, or explicitly opt in to **Convert Audio** (for audio-only files or extracted video audio) across `MP3`, `AAC (M4A)`, `FLAC`, `WAV`, `Opus`, `ALAC (M4A)`, `OGG (Vorbis)`, and `AIFF` with CBR/VBR quality, PCM bit depth (`16`/`24`/`32-bit float`), FLAC compression level (`0`–`8`), sample rate, mono/stereo downmix, cover art & metadata preservation, EBU R128 two-pass loudness normalization (`loudnorm`), and fade-in / fade-out.
  - **Audio-Only Editing & Merging**: Open, play (native `AVPlayer` for `MP3`/`M4A`/`AAC`/`WAV`/`FLAC`/`AIFF`/`AC3` and continuous FFmpeg playback for `OGG`/`OGA`/`Opus`/`MKA`), trim, split, reorder, silence-detect, batch-process, and losslessly merge audio-only files with a dedicated waveform & cover art studio view.
  - **Merge Compatible Videos** (`⇧⌘M` or drop 2+ files) with drag-and-drop reordering, sort by name/recorded date, pre-merge validation, and one-click handoff to Compilation Workspace.
  - **Folder Compilation Workspace** (`⇧⌘O` or drop a folder, toggle sidebar with `⌘1`): Browse, filter (`All` / `In` / `Edited` / `Issues`), sort (Recorded Date, Name, Duration, Manual drag & drop), include/exclude clips (`V`), trim or multi-segment edit each clip non-destructively with per-clip Undo/Redo, preview continuously (`Play Comp`), save/reopen compilations in `.fastcut` v2 projects and export via **Lossless Stream Copy** or opt-in **Normalize & Encode (VideoToolbox)** with Fit/Fill for mixed resolutions/orientations and optional per-clip or per-day chapters.
  - **Lossless Transforms & External Tracks**: Container rotation (`R` / `⇧R`), metadata stripping (GPS/camera tags), external audio mux/replace, and external `.srt`/`.vtt`/`.ass` subtitles.
  - **Selective Silence Removal & Exact Size-Limit Splitting**: FFmpeg `silencedetect` (`Podcast`, `Interview`, `Gameplay`, `Screen Recording` presets, adjustable pre/post speech margins, short-speech protection, unlimited hit list with per-hit checkboxes & audition, real Stream Copy savings preview, single-step Undo), `blackdetect`, `scdet` scene detection, plus splitting by chapters, duration, approximate size, or **Exact Byte-Limit Split** (per-GOP packet byte analysis + container overhead model + on-disk byte verification and automatic boundary rollback).
  - **Snapshots & Cut Lists**: Export current frame (`⇧⌘E`) to PNG/JPEG/HEIC, copy YouTube chapters, import JSON or CSV cut lists, and export JSON, CSV, or CMX 3600 EDL cut lists.
  - **Smart Cut (Experimental)** (opt-in only for verified 8-bit SDR profiles: `H.264` & `HEVC` in `MP4`/`MOV`/`M4V`/`MKV`, `VP9` in `MKV`/`WebM`): re-encodes only partial boundary GOPs with decoupled lossless segment audio copy and open-GOP safety handling while stream-copying the interior body. 10-bit and HDR sources remain strictly lossless Stream Copy.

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
| `Cmd + B` | Toggle visual Storyboard |
| `Cmd + [` / `Cmd + ]` | Move selected segment earlier / later |
| `Esc` | Clear A/B selection |
| `P` | Toggle Original / Edited preview mode |
| `R` / `Shift + R` | Rotate 90° CW / CCW (lossless) |
| `Cmd + +` / `Cmd + -` / `Cmd + 0` | Zoom in / out / reset timeline |
| `Cmd + Z` / `Cmd + Shift + Z` | Undo / Redo |
| `Cmd + O` / `Cmd + N` | Open video file / New window |
| `Cmd + Shift + O` | Open folder as Compilation |
| `Cmd + 1` | Toggle Clips sidebar / browse current folder |
| `Option + ↑` / `Option + ↓` | Previous / Next clip in compilation |
| `V` | Include / Exclude current clip in compilation |
| `Option + Cmd + ↑` / `↓` | Move current clip earlier / later in compilation |
| `Option + Cmd + O` | Open `.fastcut` project |
| `Option + Cmd + S` / `Shift + Option + Cmd + S` | Save / Save As `.fastcut` project |
| `Cmd + S` / `Cmd + Shift + S` | Review plan & export / Quick Export to queue |
| `Cmd + Shift + E` | Save frame snapshot |
| `Cmd + Shift + M` | Merge compatible videos |
| `Cmd + Shift + B` | Batch process multiple videos |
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
  - Video Stream Copy cuts snap to verified keyframes/access points; exact frame-level cuts inside a GOP require explicit opt-in to **Smart Cut (Experimental)**.
  - Compilation Stream Copy waits for verified cut boundaries and preserves compatible video/audio streams, including supported HDR metadata. Normalize & Encode produces 8-bit SDR BT.709 video with stereo AAC. HDR tone mapping requires FFmpeg with color-aware scaling and perceptual intent (available in FFmpeg 8.1). Dolby Vision needs a compatible HDR base layer. Normalization supports mixing or replacing each clip's audio with an external file. External audio requires normalization in compilations, and external subtitles require individual clip export. Unsupported attached tracks block compilation export with an explanatory error.
  - Compressed audio Stream Copy cuts retain complete packets within the chosen ranges, so the resulting ranges can be shorter than the selection. PCM and FLAC audio support sample-level lossless trimming. Use **Convert Audio** for sample-level cuts in other codecs. Normalization analyzes each output track after its requested resampling and channel conversion.
  - Available audio conversion settings depend on the target encoder and installed FFmpeg build. For example, MP3 requires mono or stereo at a supported sample rate, and the native Vorbis encoder requires stereo when libvorbis is unavailable. Ogg Opus always reports a 48 kHz decoding clock.
  - Smart Cut is intentionally restricted to verified 8-bit SDR profiles (`H.264`/`HEVC` in `MP4`/`MOV`/`M4V`/`MKV`, and `VP9` in `MKV`/`WebM`); 10-bit and HDR sources remain strictly lossless Stream Copy.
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
