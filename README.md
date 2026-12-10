# FastCut

Minimalist, keyboard-first macOS 14.0+ native video trimmer for fast lossless cuts without re-encoding, built in the spirit of [FastCull](https://github.com/ventus34/FastCull) and Avidemux Copy mode.

## Features (V0.1 MVP)

- **Lossless Stream Copy Export**: Uses FFmpeg (`-c copy`) to trim and remove segments without re-encoding video or audio streams. Never silently falls back to transcoding.
- **Native Playback & Precision Scrubbing**: `AVPlayerLayer` hardware-accelerated preview with coalesced scrubbing, single-frame stepping, and verified access-point navigation.
- **Multi-Cut Timeline**: Mark `A` / `B` ranges, remove multiple middle sections or keep only a selected range, and undo/redo up to 100 steps without modifying the source file.
- **Explicit Boundary Transparency**: Shows exact vs. keyframe-snapped segment boundaries, stream mapping decisions (including multi-track audio and omitted auxiliary streams), and warnings before export.
- **Safe Atomic Output**: Writes to a temporary directory on the destination volume, verifies output streams with `ffprobe`, publishes atomically, and cleans up temporary files on error or cancellation.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / Pause |
| `←` / `→` | Step backward / forward one frame |
| `Shift + ←` / `Shift + →` | Jump ±5 seconds |
| `↑` / `↓` | Jump to previous / next keyframe |
| `A` | Set selection start (Mark A) |
| `B` | Set selection end (Mark B) |
| `D` / `Backspace` | Remove selected range |
| `K` | Keep only selected range |
| `Esc` | Clear A/B selection |
| `Home` / `End` | Jump to start / end |
| `Cmd + Z` / `Cmd + Shift + Z` | Undo / Redo |
| `Cmd + S` | Review plan & export (Stream Copy) |
| `Cmd + O` | Open video file |
| `F` | Toggle full screen |

## Requirements & FFmpeg Notes

- **macOS 14.0+** (Apple Silicon or Intel).
- **FFmpeg & ffprobe**: FastCut locates `ffmpeg` and `ffprobe` via `FASTCUT_FFMPEG_PATH` / `FASTCUT_FFPROBE_PATH`, inside the app bundle (`Contents/Resources/bin`), `/opt/homebrew/bin`, `/usr/local/bin`, or `PATH`.
- Install locally with Homebrew:
  ```bash
  brew install ffmpeg
  ```
- **MVP Scope & Limitations**:
  - Supported containers: `MP4`, `MOV`, `M4V` with `H.264`, `HEVC`, `ProRes`, or `MPEG-4` video streams.
  - Stream Copy cuts snap to verified keyframes/access points; exact frame-level cuts inside a GOP without re-encoding are intentionally refused/snapped rather than silently re-encoded.
  - Note on FFmpeg distribution: If bundling FFmpeg binaries in future releases, review FFmpeg's LGPL/GPL build configuration and license obligations.

## Build & Test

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
