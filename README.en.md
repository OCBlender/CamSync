<p align="center">
  <img src="assets/logo.png" alt="CamSync Logo" width="128" />
</p>

<h1 align="center">CamSync</h1>

<p align="center">
  <strong>macOS Menu Bar Audio Recorder &amp; Waveform Auto-Aligner for Camera Clips</strong><br/>
  Record from any audio interface, sample-accurately sync to camera footage with drift correction,<br/>
  normalize to -16 LUFS in 32-bit float (clipping-free), and auto-route NG takes by voice.
</p>

<p align="center">
  <a href="README.md">简体中文</a> | English
</p>

<p align="center">
  <a href="https://github.com/OCBlender/CamSync/actions/workflows/ci.yml"><img src="https://github.com/OCBlender/CamSync/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/OCBlender/CamSync/actions/workflows/docker.yml"><img src="https://github.com/OCBlender/CamSync/actions/workflows/docker.yml/badge.svg" alt="Docker" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Sonoma-black.svg" alt="macOS 14+" />
</p>

---

## Overview

If you record clean voiceover on a Mac audio interface while shooting video on a mirrorless camera (e.g. Sony a7 series), manually syncing clips, leveling audio, and sorting bad takes before editing gets old fast.

CamSync automates the entire pipeline:

```mermaid
flowchart LR
    A["Mac Audio Interface<br/>48 kHz / 24-bit WAV<br/>30-min Auto-Segments"] --> B{"Alignment Mode"}
    C["Camera Clips<br/>MP4 / MOV / MXF<br/>(FTP / Card Folder)"] --> D["2-Stage Waveform Sync<br/>Envelope Coarse → 48 kHz Fine<br/>+ Clock Drift Compensation"]
    B -->|"Local Mode<br/>Native Swift, Zero Deps"| D
    B -->|"NAS Mode<br/>Upload WAV → Docker Watcher"| D
    D --> E["EBU R128 Linear Gain<br/>-16 LUFS · 32-bit Float"]
    E --> F{"Tail NG Speech Detection<br/>Apple Speech / faster-whisper"}
    F -->|"Good Take"| G["output/*.MOV<br/>Lossless Video · Timecode Kept<br/>Track 1=Recorder / Track 2=Camera"]
    F -->|"NG Phrase Hit"| H["output/_ng/*.MOV<br/>Auto-Routed Bad Takes"]
```

---

## Features

- **Any Audio Interface & Arbitrary Channels**: CoreAudio capture from any USB/Thunderbolt/virtual interface (e.g. Topping M62 Loopback 1/2, Scarlett, Apollo) with arbitrary L/R or mono channel routing.
- **Crash-Safe Segmented Recording**: 48 kHz / 24-bit WAV split into seamless 30-minute files (`yyyyMMdd_HHmmss.wav`), live menu bar level meters, and overload indicator.
- **Always-On Recording**: Recording starts when CamSync opens, rolls into seamless 5-minute (configurable) segments that are uploaded as they finish, and segments that match no camera clip are cleaned up on quit (kept on the NAS for 7 days so late-arriving clips still sync).
- **Main Window**: A resizable window with a big start/stop button, live meters, Sync Now, folder shortcuts and all settings in a sidebar; the menu bar icon stays as a shortcut.
- **Sample-Accurate Sync & Drift Compensation**: Searches only within the time window around each clip's timestamp (so all-day recordings never match look-alike sounds hours away), runs a 200 fps onset-envelope coarse search, refines with 48 kHz waveform cross-correlation, and measures head/tail clock drift on clips ≥ 60 s.
- **Clipping-Free 32-bit Float Loudness Normalization**: Measures integrated EBU R128 loudness and applies pure linear gain to `-16 LUFS` in 32-bit float PCM — peaks above `0 dBFS` remain 100% recoverable in your NLE.
- **Keeps Sony Shooting Metadata**: Exported `.MOV` files carry the camera's Sony NonRealTimeMeta box (S-Log3 / S-Gamut3.Cine, lens, embedded LUT) so players and NLEs still auto-apply LUTs. Backfill older exports with `camsync-cli sony-meta` or `align.py --backfill-sony-meta`.
- **Voice-Triggered NG Take Routing**: Say a customizable phrase at the end of a ruined take (e.g. `"这条作废"`, `"bad take"`) and CamSync automatically routes it to `_ng/`.
- **Dual Alignment Backends**:
  - **Local (macOS)**: Native Swift engine using Accelerate, AVFoundation, and Apple Speech — **zero external dependencies** (no ffmpeg or Python required).
  - **NAS / Server (Docker)**: Multi-arch (`amd64` / `arm64`) Python + `faster-whisper` container that watches your camera folder and processes clips automatically once transfers stabilize.
- **Polished macOS UX**: First-run setup wizard, global hotkey (`⌃⌥R`), launch at login, English / 中文 UI, and Sparkle auto-updates.

---

## Installation

### Option 1: Homebrew (Recommended)

```bash
brew tap OCBlender/camsync https://github.com/OCBlender/CamSync
brew install --cask camsync
```

### Option 2: Direct Download (DMG)

Download the latest `CamSync-x.y.z.dmg` from [GitHub Releases](https://github.com/OCBlender/CamSync/releases/latest) and drag `CamSync.app` into `/Applications`.

> **macOS Gatekeeper Note**  
> CamSync is currently distributed without Apple notarization. If macOS reports that the app is damaged or from an unidentified developer, clear the quarantine flag once:
> ```bash
> xattr -dr com.apple.quarantine /Applications/CamSync.app
> ```

---

## Quick Start

1. **Run the Setup Wizard**: Launch CamSync and pick your audio interface, input channels, local recording folder, and alignment mode (**Local**, **NAS**, or **Manual**).
2. **Start Recording**: Click the menu bar icon or press **`⌃⌥R`** (customizable in Settings). Check the live level meters.
3. **Shoot Normally**: No clapboard needed. If a take goes wrong, say your NG phrase before stopping the camera.
4. **Stop & Sync**: Press **`⌃⌥R`** again:
   - **Local Mode**: Scans your camera folder, aligns new clips, and writes `.MOV` outputs immediately.
   - **NAS Mode**: Uploads the WAV segments to your NAS audio folder so the Docker worker processes them automatically.

---

## Gain Staging & 32-bit Float Rescue

CamSync intentionally avoids compression or brickwall limiting during normalization:

1. It measures integrated loudness (EBU R128 LUFS) on the aligned voice track and computes a **pure linear gain** toward `-16 LUFS` (capped at `+20 dB` by default).
2. It encodes the output track as **32-bit floating-point PCM (`pcm_f32le`)**.

Because 32-bit float has virtually unlimited headroom above `0 dBFS`, brief loud transients (laughs, desk bumps, plosives) never hard-clip. When you drop the `.MOV` into **DaVinci Resolve, Final Cut Pro, or Premiere Pro**, lowering clip gain or adding a limiter recovers every peak losslessly while preserving natural dynamics.

Need 24-bit integer PCM instead? Switch **Output Format** to `24-bit PCM` in Settings (or `OUTPUT_FORMAT=pcm24` in Docker).

---

## Folder Layout & Output Format

```text
camera_folder/
├── C0001.MP4                  # Original camera clips (.MP4 / .MOV / .MXF)
├── C0002.MP4
├── _audio/                    # Segmented WAV recordings (can also live elsewhere)
│   ├── 20261130_140000.wav
│   └── 20261130_143000.wav
└── _synced/                   # Synced output folder
    ├── C0001.MOV              # Good take
    ├── sync_report.csv        # Per-clip alignment metrics (offset, corr, drift, LUFS, NG text)
    └── _ng/
        └── C0002.MOV          # Routed NG take
```

**Output `.MOV` specification:**
- **Video**: Lossless stream copy (zero re-encoding), preserving original timecode and file modification time.
- **Audio Track 1 (default)**: Aligned recorder audio (48 kHz, 32-bit float or 24-bit PCM).
- **Audio Track 2 (optional backup)**: Original camera audio (stream copy); disable via Settings or `KEEP_CAMERA_AUDIO=0`.

---

## Spoken NG Phrase Detection

CamSync transcribes only the **last N seconds** (default `6s`) of the already-aligned clean recorder audio:

- Default phrases: `这条作废`, `这条不要`, `这段作废`, `这段不要`, `这个作废`, `这个不要` — fully customizable in Settings or `NG_PHRASES` (e.g. `NG_LANGUAGE=en`, `NG_PHRASES="bad take,cut this,delete this"`).
- **Local Mode**: Uses macOS on-device **Apple Speech**.
- **NAS / Docker Mode**: Uses **faster-whisper** (`base` int8 by default) and unloads the model between batches to keep memory low.

---

## NAS / Docker Deployment

Run CamSync headlessly on Synology DSM, TrueNAS, Unraid, or any Linux host using the multi-arch image:

```text
ghcr.io/OCBlender/camsync:latest
```

See the full guide for Synology Container Manager setup, `PUID`/`PGID` permissions, environment variables, Synology `cpus:` kernel caveats, and `RUN_ONCE=1` batch runs:

- **[Docker / NAS Deployment Guide](docker/README.md)**
- **[compose.example.yaml](docker/compose.example.yaml)**

---

## CLI Usage

### Swift CLI (`camsync-cli`)

Shares `~/Library/Application Support/CamSync/settings.json` with the menu bar app:

```bash
swift run camsync-cli --help
```

### Python / Docker CLI (`docker/camsync/align.py`)

```bash
python3 docker/camsync/align.py \
  --video-dir /path/to/camera \
  --audio-dir /path/to/audio \
  --out-dir /path/to/synced \
  --target-lufs -16 \
  --ng
```

Supports `--dry-run`, `--force`, `--only "C0*.MP4"`, `--output-format pcm24`, `--no-camera-audio`, `--ng-language en`, and more.

---

## FAQ

**Q: What if my camera clock is off by several minutes or a timezone?**  
A: CamSync matches any recording session within `±120 minutes` by default (configurable via Settings or `WINDOW_MIN`) and relies on audio waveform correlation for exact sync. The window also bounds the search range and decides which segments always-on cleanup keeps; if your camera clock is within seconds of the Mac, 5–10 minutes avoids false matches. In Docker, set `TZ` to match your Mac's timezone.

**Q: Does always-on recording drift over many hours?**  
A: No. Every clip is located in the recording independently, so total recording length doesn't matter; only the clock difference within a single clip needs compensation (see below). Segment names are derived from the first segment's start plus samples written, so long recordings never accumulate timestamp error.

**Q: Will long clips (30–60+ minutes) drift out of sync?**  
A: No. For clips ≥ 60 seconds, CamSync runs fine 48 kHz correlation at both the head and tail, measures the relative clock drift (ppm), and applies smooth crossfaded sample compensation. See [docs/how-it-works.md](docs/how-it-works.md).

**Q: Which cameras and audio interfaces are supported?**  
A: Any camera producing `.MP4`, `.MOV`, or `.MXF` with an internal scratch audio track (Sony, Canon, Nikon, Panasonic, Fujifilm, DJI, etc.), and any macOS CoreAudio input device.

---

## Privacy

- **100% Local & Self-Hosted**: All audio capture, alignment, and speech recognition run locally on your Mac or NAS. No media or telemetry is ever sent to third-party servers.
- **Network Access**: Limited strictly to optional Sparkle update checks (`appcast.xml` on GitHub Pages) and, in Docker mode, one-time `faster-whisper` model download from HuggingFace cached in `/cache`.

---

## Building from Source

Requires **macOS 14 (Sonoma)+** and **Xcode 15.3+ / Swift 5.10+**.

```bash
git clone https://github.com/OCBlender/CamSync.git
cd CamSync

swift build
swift test

# Package CamSync.app, ZIP, and DMG into dist/
VERSION=1.0.0 scripts/build_app.sh
```

See [docs/how-it-works.md](docs/how-it-works.md) for algorithm details and [CONTRIBUTING.md](CONTRIBUTING.md) to get involved.

---

## License

Licensed under the [MIT License](LICENSE).
