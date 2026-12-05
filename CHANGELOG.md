# Changelog

All notable changes to CamSync will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.4] - 2026-12-05

### Fixed
- **Input volume guard**: PICO Streaming Service sets the audio interface's system input volume to 0 when streaming starts, so the interface delivered all-zero audio and recordings came out empty. CamSync now watches the locked device's input volume / mute (master and recorded channels) and restores a 0 volume to 100 % / clears mute immediately, with a notification.
- Recordings that are pure digital silence for 20 s now raise a notification and status message instead of going unnoticed.

## [1.1.3] - 2026-12-05

### Fixed
- **Input device lock**: recording no longer follows the system default input. If no device had been picked explicitly, CamSync used the default input, so when PICO streaming switched it to "PICO Virtual Microphone" the headset mic was recorded instead of the audio interface. The device is now locked (auto-locked to the current real interface on first launch); virtual devices are never picked automatically, recording waits while the locked device is disconnected, and it refuses to start on a device that lacks the selected channels.

## [1.1.2] - 2026-12-05

### Fixed
- Microphone / network-volume / folder permissions no longer reset after every update: releases are signed with a stable "CamSync Code Signing" certificate instead of an ad-hoc signature (whose identity changed with every build). Updating to 1.1.2 asks for permissions one last time.
- Update alerts no longer stay hidden: Sparkle deferred background-check alerts until CamSync was next activated, which a menu-bar app rarely is. CamSync now posts a notification and shows an "Install Update" entry in the menu and main window.
- Notifications are shown while a CamSync window is in front.

## [1.1.1] - 2026-12-05

### Fixed
- In-app updates: the appcast is now served from GitHub Pages, and `CFBundleVersion` matches the version in the appcast (it was always `1`, so Sparkle could never consider an install up to date). Local builds embed the Sparkle public key by default.

## [1.1.0] - 2026-12-05

### Added
- **Always-on recording** (on by default): recording starts when CamSync opens; segments default to 5 minutes and are uploaded / aligned as soon as each one finishes. On quit, segments that overlap no camera clip (± time window) are cleaned up — local copies only after an identical copy exists in the upload folder, upload-folder copies after a configurable retention (default 7 days). Nothing is deleted when the camera folder is unreadable or the NAS is unmounted. Leftovers from a crash are handled on next launch.
- Always-on waits for the configured audio interface instead of falling back to another input; if the interface is unplugged mid-recording the take is finalized and uploaded, and recording resumes automatically when it's reconnected (unless you stopped it by hand).
- **Main window**: resizable window with a big start/stop button, live meters, Sync Now (closes the current segment immediately), folder shortcuts, and all settings merged into a sidebar.

### Changed
- Coarse alignment only searches within the time window around each clip's camera timestamp (Swift app/CLI and Docker), avoiding false matches hours away and keeping all-day sessions cheap.
- Segment filenames after the first are derived from the session start plus samples written, so long recordings never split into separate sessions.
- Clips that run past the end of a recording that is still being written are postponed instead of being muxed with a silent tail.
- Docker: per-WAV envelope cache (an all-day session no longer re-decodes every file when a new segment arrives); new `LIVE_GRACE_SEC` and `CACHE_MAX_AGE_DAYS` settings.
- Time window can be set from 1 to 720 minutes.
- Exports keep the Sony shooting metadata box (`meta` / `nrtm`: NonRealTimeMeta XML with gamma & colour space, lens, embedded LUT) that AVFoundation / ffmpeg dropped, so players auto-apply LUTs again. New `camsync-cli sony-meta` and `align.py --backfill-sony-meta` add it to existing exports.

### Fixed
- Uploads to SMB/NAS shares failed with "no permission" because extended attributes were copied (1.0.5).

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
