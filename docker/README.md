# CamSync Docker (NAS / Server Worker)

Run CamSync's alignment, EBU R128 loudness normalization, and spoken NG phrase detection headless on a NAS (Synology, TrueNAS, Unraid) or any Linux/macOS Docker host.

Multi-architecture image (`linux/amd64` and `linux/arm64`) published to:

```text
ghcr.io/OCBlender/camsync:latest
```

---

## Quick Start (Docker Compose)

1. Copy [`compose.example.yaml`](compose.example.yaml) to `compose.yaml` and adjust the volume paths and `PUID`/`PGID` (run `id` on your NAS/server to find your user's UID/GID).
2. Start the container:

```bash
docker compose up -d
docker compose logs -f camsync
```

3. On your Mac, open CamSync → **Settings** → set **Alignment Mode** to **NAS (Docker)** and point **Upload Folder** to the mounted `/data/audio` share. Every time you stop recording, CamSync uploads the WAV segments to the NAS, and this container automatically aligns new camera clips once transfers stabilize.

---

## Synology DSM (Container Manager)

### Option 1: Container Manager → Project (Recommended)

1. Open **Container Manager** → **Project** → **Create**.
2. Choose a project folder (e.g. `/volume1/docker/camsync`).
3. Select **Create docker-compose.yml** and paste the contents of [`compose.example.yaml`](compose.example.yaml).
4. Set `PUID` and `PGID` to your DSM user's UID/GID (usually `1026` and `100` for the first admin user; check via SSH with `id <username>`).
5. Adjust `volumes` to your Synology shared folders, e.g.:
   ```yaml
   volumes:
     - /volume1/camera:/data/camera
     - /volume1/docker/camsync/cache:/cache
   ```
   If audio and output live inside your camera folder, set:
   ```yaml
   environment:
     AUDIO_DIR: /data/camera/_audio
     OUT_DIR: /data/camera/_synced
   ```
   CamSync automatically ignores `AUDIO_DIR` and `OUT_DIR` when scanning `VIDEO_DIR`.
6. Click **Next** → **Done**.

> **Synology Kernel Note:** Do **not** add `cpus:` resource limits in `compose.yaml`. Many Synology DSM kernels do not enable the cgroup CPU CFS quota controller and will fail to start containers with `cpus:` configured. `mem_limit: 2g` is safe and recommended.

### Option 2: CLI over SSH

```bash
mkdir -p /volume1/docker/camsync/cache
cd /volume1/docker/camsync
curl -fsSLO https://raw.githubusercontent.com/OCBlender/CamSync/main/docker/compose.example.yaml
mv compose.example.yaml compose.yaml
# Edit compose.yaml with your paths and PUID/PGID
sudo docker compose up -d
```

---

## One-Shot Run (`RUN_ONCE=1`)

To process a folder once and exit (e.g. via cron or manual batch job):

```bash
docker run --rm \
  -e PUID=$(id -u) -e PGID=$(id -g) \
  -e RUN_ONCE=1 \
  -v /path/to/camera:/data/camera \
  -v /path/to/audio:/data/audio \
  -v /path/to/synced:/data/output \
  -v /path/to/cache:/cache \
  ghcr.io/OCBlender/camsync:latest
```

You can also invoke `align.py` directly with CLI flags (e.g. `--dry-run`, `--force`, `--only`):

```bash
docker run --rm \
  -e PUID=$(id -u) -e PGID=$(id -g) \
  -v /path/to/camera:/data/camera \
  -v /path/to/audio:/data/audio \
  -v /path/to/synced:/data/output \
  -v /path/to/cache:/cache \
  ghcr.io/OCBlender/camsync:latest \
  python3 /app/align.py --dry-run --only "C0*.MP4"
```

---

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `PUID` | `1000` | UID for the non-root worker process |
| `PGID` | `1000` | GID for the non-root worker process |
| `TZ` | `UTC` | Timezone for log timestamps and WAV filename parsing (match your Mac's timezone) |
| `VIDEO_DIR` | `/data/camera` | Folder containing camera clips (`.mp4`, `.mov`, `.mxf`) |
| `AUDIO_DIR` | `/data/audio` | Folder containing CamSync WAV recordings (`yyyyMMdd_HHmmss.wav`) |
| `OUT_DIR` | `/data/output` | Destination folder for synced `.MOV` files and `sync_report.csv` |
| `CACHE_DIR` | `/cache` | Persistent cache for probe metadata, session envelopes, and Whisper models |
| `NG_FOLDER` | `_ng` | Subfolder inside `OUT_DIR` where NG clips are routed |
| `CAMERA_GLOB` | *(empty)* | Optional filename glob filter, e.g. `C*.MP4` |
| `POLL_SEC` | `30` | Poll interval in seconds |
| `STABLE_SEC` | `15` | Seconds a file's size and mtime must remain unchanged before processing |
| `WINDOW_MIN` | `120` | Max clock difference (minutes) between camera metadata and recording timestamps; the coarse search only scans this window around each clip (5–10 recommended when the camera clock matches the Mac) |
| `LIVE_GRACE_SEC` | `900` | A clip that runs past the end of the newest recording is postponed while that recording ended less than this many seconds ago (the Mac is probably still recording); retried every 2 minutes. Keep it above the CamSync segment length |
| `CACHE_MAX_AGE_DAYS` | `30` | Per-WAV envelope cache files unused for this many days are deleted |
| `TARGET_LUFS` | `-16.0` | Target EBU R128 integrated loudness; set `0` to disable gain normalization |
| `MAX_GAIN_DB` | `20.0` | Upper bound on positive linear gain (dB) |
| `OUTPUT_FORMAT` | `float32` | `float32` (32-bit float, no clipping) or `pcm24` (24-bit integer) |
| `KEEP_CAMERA_AUDIO` | `1` | `1` keeps original camera audio as track 2; `0` outputs recorder track only |
| `NG_ENABLE` | `1` | Enable tail speech recognition with `faster-whisper` (`1` / `0`) |
| `NG_MODEL` | `base` | Whisper model size (`tiny`, `base`, `small`) |
| `NG_TAIL_SEC` | `6.0` | Seconds from the end of each clip to transcribe |
| `NG_LANGUAGE` | `zh` | Whisper language code (`zh`, `en`, `auto`) |
| `NG_PHRASES` | `这条作废,...` | Comma-separated phrases that trigger NG routing |
| `NG_THREADS` | `2` | CPU threads allocated to `faster-whisper` |
| `RUN_ONCE` | `0` | `1` runs a single immediate batch and exits |
| `HEALTH_FILE` | `/tmp/camsync.healthy` | Heartbeat file checked by Docker `HEALTHCHECK` |
| `HF_ENDPOINT` | *(unset)* | Optional HuggingFace mirror URL (e.g. `https://hf-mirror.com`) |

---

## Building Locally

From the repository root:

```bash
docker build -f docker/Dockerfile -t camsync:local .
```

---

## Troubleshooting

- **Permission denied on output files:** Ensure `PUID` and `PGID` match the owner/group of your mounted host folders. Output files are written with mode `0664` (`umask 0002`).
- **Whisper model download fails or times out:** Mount a persistent `/cache` volume so the model is only downloaded once, and set `HF_ENDPOINT=https://hf-mirror.com` if HuggingFace is slow in your region.
- **Timezone mismatch / clips skipped as outside window:** Make sure `TZ` matches the timezone of the Mac that recorded the WAV files.
- **Healthcheck status:** Run `docker inspect --format='{{.State.Health.Status}}' camsync`. The daemon refreshes `/tmp/camsync.healthy` on every poll cycle.
