#!/usr/bin/env python3
"""CamSync NAS/Docker watcher daemon.

Monitors VIDEO_DIR and AUDIO_DIR; once incoming files stop changing for
STABLE_SEC seconds, triggers batch alignment, loudness normalization,
optional NG phrase routing, and writes a heartbeat to HEALTH_FILE.
Set RUN_ONCE=1 to run a single immediate pass and exit.
"""
import fnmatch
import os
import signal
import sys
import time
from pathlib import Path

import align

VIDEO_DIR = Path(os.environ.get("VIDEO_DIR", "/data/camera"))
AUDIO_DIR = Path(os.environ.get("AUDIO_DIR", "/data/audio"))
OUT_DIR = Path(os.environ.get("OUT_DIR", "/data/output"))
CACHE_DIR = Path(os.environ.get("CACHE_DIR", "/cache"))
NG_FOLDER = os.environ.get("NG_FOLDER", "_ng")
CAMERA_GLOB = os.environ.get("CAMERA_GLOB") or None

POLL_SEC = float(os.environ.get("POLL_SEC", "30"))
STABLE_SEC = float(os.environ.get("STABLE_SEC", "15"))
WINDOW_MIN = float(os.environ.get("WINDOW_MIN", "120"))

TARGET_LUFS = float(os.environ.get("TARGET_LUFS", "-16.0"))
MAX_GAIN_DB = float(os.environ.get("MAX_GAIN_DB", "20.0"))
KEEP_CAMERA_AUDIO = align.env_bool("KEEP_CAMERA_AUDIO", True)
OUTPUT_FORMAT = os.environ.get("OUTPUT_FORMAT") or (
    "float32" if align.env_bool("AUDIO_FLOAT32", True) else "pcm24"
)
if OUTPUT_FORMAT not in ("float32", "pcm24"):
    align.log(f"[watch] invalid OUTPUT_FORMAT={OUTPUT_FORMAT!r}, falling back to 'float32'")
    OUTPUT_FORMAT = "float32"

NG_ENABLE = align.env_bool("NG_ENABLE", True)
NG_MODEL = os.environ.get("NG_MODEL", "base")
NG_TAIL_SEC = float(os.environ.get("NG_TAIL_SEC", "6.0"))
NG_PHRASES = os.environ.get("NG_PHRASES", ",".join(align.DEFAULT_NG_PHRASES)).split(",")
NG_LANGUAGE = os.environ.get("NG_LANGUAGE", "zh")
NG_THREADS = int(os.environ.get("NG_THREADS", "2"))

RUN_ONCE = align.env_bool("RUN_ONCE", False)
HEALTH_FILE = Path(os.environ.get("HEALTH_FILE", "/tmp/camsync.healthy"))

STOP = False


def on_signal(signum, _frame):
    global STOP
    align.log(f"[watch] received signal {signum}, shutting down...")
    STOP = True


signal.signal(signal.SIGTERM, on_signal)
signal.signal(signal.SIGINT, on_signal)


def touch_health():
    try:
        HEALTH_FILE.write_text(f"{int(time.time())}\n")
    except OSError:
        pass


def scan_dir(folder, exts, ignore_dirs, glob_pattern=None):
    out = {}
    if not folder.exists():
        return out
    for p in folder.iterdir():
        if p.name.startswith(".") or p.name in ignore_dirs or not p.is_file():
            continue
        if p.suffix.lower() not in exts:
            continue
        if glob_pattern and not fnmatch.fnmatch(p.name, glob_pattern):
            continue
        try:
            st = p.stat()
            if st.st_size > 0:
                out[str(p)] = (st.st_size, st.st_mtime_ns)
        except OSError:
            pass
    return out


class StabilityTracker:
    """Marks a file ready only after size and mtime remain unchanged for stable_sec."""

    def __init__(self, stable_sec):
        self.stable_sec = stable_sec
        self.seen = {}  # path -> (sig, first_stable_ts)

    def update(self, current, now):
        ready = set()
        for path, sig in current.items():
            prev = self.seen.get(path)
            if prev is None or prev[0] != sig:
                self.seen[path] = (sig, now)
            else:
                if now - prev[1] >= self.stable_sec:
                    ready.add(path)
        for gone in list(self.seen):
            if gone not in current:
                del self.seen[gone]
        return ready


def main():
    try:
        os.nice(10)
    except OSError:
        pass

    ignore_dirs = align.compute_ignore_dirs(VIDEO_DIR, AUDIO_DIR, OUT_DIR, NG_FOLDER)

    align.log(
        f"[watch] CamSync started | video={VIDEO_DIR} audio={AUDIO_DIR} out={OUT_DIR} "
        f"| lufs={TARGET_LUFS} fmt={OUTPUT_FORMAT} keep_cam={KEEP_CAMERA_AUDIO} "
        f"| ng={NG_ENABLE}({NG_MODEL}, tail={NG_TAIL_SEC}s, lang={NG_LANGUAGE}, dir={NG_FOLDER})"
        + (f" | glob={CAMERA_GLOB}" if CAMERA_GLOB else "")
        + (" | RUN_ONCE=1" if RUN_ONCE else "")
    )

    ng = (
        align.NGDetector(
            model_name=NG_MODEL,
            phrases=NG_PHRASES,
            tail_sec=NG_TAIL_SEC,
            cache_dir=CACHE_DIR / "whisper",
            threads=NG_THREADS,
            language=NG_LANGUAGE,
        )
        if NG_ENABLE
        else None
    )

    touch_health()

    if RUN_ONCE:
        try:
            ok, bad = align.process_batch(
                video_dir=VIDEO_DIR,
                audio_dir=AUDIO_DIR,
                out_dir=OUT_DIR,
                cache_dir=CACHE_DIR,
                ng_folder=NG_FOLDER,
                window_min=WINDOW_MIN,
                only=CAMERA_GLOB,
                target_lufs=None if TARGET_LUFS == 0 else TARGET_LUFS,
                max_gain_db=MAX_GAIN_DB,
                output_format=OUTPUT_FORMAT,
                keep_camera_audio=KEEP_CAMERA_AUDIO,
                ng_detector=ng,
            )
            return 0 if bad == 0 else 2
        finally:
            if ng is not None:
                ng.unload()

    v_track = StabilityTracker(STABLE_SEC)
    a_track = StabilityTracker(STABLE_SEC)
    last_state = None
    retry_at = None

    while not STOP:
        touch_health()
        now = time.monotonic()
        v_ready = v_track.update(scan_dir(VIDEO_DIR, align.VIDEO_EXT, ignore_dirs, CAMERA_GLOB), now)
        a_ready = a_track.update(scan_dir(AUDIO_DIR, {".wav"}, align.SYSTEM_IGNORE_DIRS), now)

        # Trigger batch only when the set of stable files changes
        state = (frozenset(v_ready), frozenset(a_ready))
        # ...or periodically while clips are waiting for the next recording segment
        retry_due = retry_at is not None and now >= retry_at
        if a_ready and (state != last_state or retry_due):
            last_state = state
            retry_at = None
            try:
                align.process_batch(
                    video_dir=VIDEO_DIR,
                    audio_dir=AUDIO_DIR,
                    out_dir=OUT_DIR,
                    cache_dir=CACHE_DIR,
                    ng_folder=NG_FOLDER,
                    window_min=WINDOW_MIN,
                    only=CAMERA_GLOB,
                    target_lufs=None if TARGET_LUFS == 0 else TARGET_LUFS,
                    max_gain_db=MAX_GAIN_DB,
                    output_format=OUTPUT_FORMAT,
                    keep_camera_audio=KEEP_CAMERA_AUDIO,
                    ng_detector=ng,
                    ready_videos=v_ready,
                    ready_audios=a_ready,
                )
                if align.last_deferred:
                    retry_at = time.monotonic() + 120
            except Exception as e:
                align.log(f"[watch] batch error: {e}")
            finally:
                if ng is not None:
                    ng.unload()
                touch_health()

        end = time.monotonic() + POLL_SEC
        while not STOP and time.monotonic() < end:
            time.sleep(min(1.0, max(0.1, end - time.monotonic())))

    align.log("[watch] exited cleanly")
    return 0


if __name__ == "__main__":
    sys.exit(main())
