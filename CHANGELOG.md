# Changelog

All notable changes to CamSync will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-11-30

### Added
- **macOS Menu Bar App (`CamSync`)**:
  - CoreAudio recorder supporting any audio interface and arbitrary input channel routing (mono or stereo).
  - Crash-safe 48 kHz / 24-bit WAV recording in seamless 30-minute segments (`yyyyMMdd_HHmmss.wav`).
  - Live level meters with peak overload warning, global hotkey (`⌃⌥R`), launch at login, and first-run setup wizard.
  - Bilingual English / Simplified Chinese UI and Sparkle 2 auto-updates.
- **Native Swift Alignment Engine (`CamSyncCore` & `camsync-cli`)**:
  - Zero-dependency two-stage waveform cross-correlation (200 fps onset envelope coarse search + 48 kHz sample-accurate fine alignment).
  - Head/tail clock drift estimation and compensation for long clips (≥ 60 s).
  - EBU R128 integrated loudness normalization with pure linear gain (default `-16 LUFS`) and 32-bit float output (`pcm_f32le`) to prevent clipping.
  - Lossless video `.MOV` muxing preserving original timecode, with recorder audio on track 1 and optional camera audio backup on track 2.
  - On-device Apple Speech tail NG phrase detection with automatic routing to `_ng/`.
- **NAS / Docker Worker (`docker/`)**:
  - Multi-arch (`linux/amd64`, `linux/arm64`) container image (`ghcr.io/OCBlender/camsync`) with `PUID`/`PGID` non-root execution and Docker `HEALTHCHECK`.
  - File stability watcher (`watch.py`), one-shot batch mode (`RUN_ONCE=1`), `faster-whisper` NG detection, and Synology Container Manager guide.
- **Distribution & CI/CD**:
  - Tap-in-repo Homebrew Cask (`Casks/camsync.rb`).
  - GitHub Actions workflows for CI, multi-arch Docker publishing, and automated macOS DMG/ZIP + Sparkle `appcast.xml` releases.
