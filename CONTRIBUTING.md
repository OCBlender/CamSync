# Contributing to CamSync

Thank you for your interest in contributing to CamSync!

## Development Environment

### macOS App & Core Engine (Swift)
- macOS 14 (Sonoma) or later
- Xcode 15.3+ / Swift 5.10+

```bash
swift build
swift test
```

### Docker / NAS Worker (Python)
- Python 3.11+
- `ffmpeg` and `ffprobe`
- `numpy` and `faster-whisper`

```bash
python3 -m py_compile docker/camsync/align.py docker/camsync/watch.py
docker build -f docker/Dockerfile -t camsync:dev .
```

## Project Layout

- `Sources/CamSyncCore/` — Shared Swift library (settings, WAV I/O, alignment DSP, loudness, muxing, NG detection)
- `Sources/CamSync/` — macOS menu bar app (CoreAudio recorder, settings UI, onboarding wizard, Sparkle updater)
- `Sources/camsync-cli/` — Command-line interface
- `Tests/CamSyncCoreTests/` — Unit tests
- `docker/` — Headless NAS/Docker worker (`align.py`, `watch.py`, `Dockerfile`, `entrypoint.sh`, `compose.example.yaml`)
- `Casks/` — Homebrew Cask formula
- `scripts/` — Build, release, and helper scripts
- `docs/` — Architecture and technical documentation

## Pull Request Guidelines

1. Fork the repository and create a feature branch from `main`.
2. Keep changes focused and well-tested:
   - Run `swift build` and `swift test` for Swift changes.
   - Run `python3 -m py_compile docker/camsync/*.py` and test against a synthetic clip for Docker/Python changes.
   - Validate shell scripts with `bash -n` and YAML files with `ruby -ryaml -e 'YAML.safe_load_file(...)'`.
3. Update documentation (`README.md`, `README.en.md`, `docker/README.md`) when adding user-facing options or environment variables.
4. Never commit personal paths, sample media files, or private keys (e.g. Sparkle EdDSA private keys).
5. Open a Pull Request describing the motivation, changes, and verification steps.

## Reporting Issues

Please use the [GitHub Issue templates](https://github.com/OCBlender/CamSync/issues/new/choose) and include your OS version, audio interface, camera model, and relevant logs or `sync_report.csv` rows.
