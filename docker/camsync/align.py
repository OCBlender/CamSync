#!/usr/bin/env python3
"""CamSync auto-alignment engine (Docker / CLI).

Aligns long-form external WAV recordings to camera video clips using
two-stage audio cross-correlation (envelope coarse search + 48 kHz
sample-accurate fine alignment with clock-drift compensation), applies
linear EBU R128 loudness normalization (default -16 LUFS, 32-bit float),
optionally detects spoken NG phrases at the tail of each clip with
faster-whisper, and muxes into lossless-video .MOV files.
"""
import argparse
import csv
import datetime as dt
import fnmatch
import gc
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import time
import wave
from pathlib import Path

import numpy as np

FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"

SR = 48000                 # Working sample rate
FEAT_SR = 16000            # Coarse envelope decode sample rate
HOP = 80                   # Coarse frame hop (5 ms)
FPS = FEAT_SR / HOP        # 200 frames/sec
BAND = "highpass=f=200,lowpass=f=4000"

COARSE_WIN = 120.0         # Coarse search uses up to first N seconds of clip
FINE_WIN = 20.0            # Fine alignment window length (seconds)
MIN_PEAK = 0.20            # Coarse minimum NCC peak
MIN_RATIO = 1.30           # Coarse minimum peak-to-second-peak ratio
MIN_FINE = 0.10            # Fine minimum NCC correlation
MAX_DRIFT = 300e-6         # Ignore measured clock drift beyond 300 ppm
# A clip that runs past the end of the newest recording is postponed (not muxed with a silent
# tail) while that recording ended less than this many seconds ago — the Mac is probably still
# recording and the next segment hasn't been uploaded yet.
LIVE_GRACE_SEC = float(os.environ.get("LIVE_GRACE_SEC", "900"))
CACHE_MAX_AGE_DAYS = float(os.environ.get("CACHE_MAX_AGE_DAYS", "30"))

# Number of clips postponed by the last process_batch() call (watch.py retries while > 0).
last_deferred = 0

VIDEO_EXT = {".mp4", ".mov", ".mxf"}
SYSTEM_IGNORE_DIRS = {"@eaDir", "#recycle", "@tmp", ".Trashes", ".Spotlight-V100"}
DEFAULT_NG_PHRASES = ("这条作废", "这条不要", "这段作废", "这段不要", "这个作废", "这个不要")


# ---------------------------------------------------------------- utils
def log(msg=""):
    print(msg, flush=True)


def env_bool(name, default=True):
    val = os.environ.get(name)
    if val is None:
        return default
    return val.strip().lower() not in ("0", "false", "no", "off", "")


def next_pow2(n):
    return 1 << (int(n) - 1).bit_length()


def run(cmd):
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode != 0:
        raise RuntimeError(
            f"Command failed: {' '.join(map(str, cmd[:6]))} ...\n"
            f"{r.stderr.decode(errors='ignore')[-800:]}"
        )
    return r.stdout


def file_key(p):
    st = os.stat(p)
    return f"{p}|{st.st_size}|{int(st.st_mtime)}"


def compute_ignore_dirs(video_dir, audio_dir=None, out_dir=None, ng_folder="_ng"):
    """Build directory names to ignore inside video_dir (system dirs + nested audio/output dirs)."""
    ignored = set(SYSTEM_IGNORE_DIRS)
    v_res = Path(video_dir).resolve()
    for d in (audio_dir, out_dir):
        if not d:
            continue
        p_res = Path(d).resolve()
        try:
            rel = p_res.relative_to(v_res)
            if rel.parts:
                ignored.add(rel.parts[0])
        except ValueError:
            pass
    if ng_folder:
        ignored.add(ng_folder)
    return ignored


# ---------------------------------------------------------------- WAV reader (sample-accurate)
class Wav:
    def __init__(self, path):
        self.path = str(path)
        self.f = open(self.path, "rb")
        riff, _, wav_id = struct.unpack("<4sI4s", self.f.read(12))
        if riff not in (b"RIFF", b"RF64") or wav_id != b"WAVE":
            raise ValueError(f"Not a WAV file: {path}")
        fmt, ds64, data_off, data_size = None, None, None, None
        while True:
            hdr = self.f.read(8)
            if len(hdr) < 8:
                break
            cid, csz = struct.unpack("<4sI", hdr)
            if cid in (b"fmt ", b"ds64"):
                body = self.f.read(csz + (csz & 1))
                if cid == b"ds64":
                    ds64 = struct.unpack("<Q", body[8:16])[0]
                else:
                    tag, nch, sr, _, block, bits = struct.unpack("<HHIIHH", body[:16])
                    if tag == 0xFFFE and csz >= 26:
                        tag = struct.unpack("<H", body[24:26])[0]
                    fmt = (tag, nch, sr, block, bits)
                continue
            if cid == b"data":
                data_off, data_size = self.f.tell(), csz
                break
            self.f.seek(csz + (csz & 1), 1)
        if fmt is None or data_off is None:
            raise ValueError(f"Incomplete WAV header: {path}")
        avail = os.path.getsize(self.path) - data_off
        if riff == b"RF64" and ds64:
            data_size = ds64
        if data_size in (0, 0xFFFFFFFF) or data_size > avail:
            data_size = avail
        self.tag, self.channels, self.sr, self.block, self.bits = fmt
        self.data_off = data_off
        self.frames = data_size // self.block

    def close(self):
        try:
            self.f.close()
        except Exception:
            pass

    def read(self, start, n):
        """Read samples [start, start+n) as float32 array of shape (k, channels)."""
        if start < 0:
            pad = min(n, -start)
            rest = n - pad
            out = np.zeros((n, self.channels), np.float32)
            if rest > 0:
                chunk = self.read(0, rest)
                out[pad : pad + len(chunk)] = chunk
            return out
        if start >= self.frames or n <= 0:
            return np.zeros((0, self.channels), np.float32)
        self.f.seek(self.data_off + start * self.block)
        raw = self.f.read(n * self.block)
        raw = raw[: len(raw) // self.block * self.block]
        if not raw:
            return np.zeros((0, self.channels), np.float32)
        if self.bits == 16:
            x = np.frombuffer(raw, "<i2").astype(np.float32) / 32768.0
        elif self.bits == 24:
            b = np.frombuffer(raw, np.uint8).reshape(-1, 3).astype(np.int32)
            i = b[:, 0] | (b[:, 1] << 8) | (b[:, 2] << 16)
            i = (i << 8) >> 8
            x = i.astype(np.float32) / 8388608.0
        elif self.bits == 32 and self.tag == 3:
            x = np.frombuffer(raw, "<f4").astype(np.float32)
        elif self.bits == 32:
            x = np.frombuffer(raw, "<i4").astype(np.float32) / 2147483648.0
        else:
            raise ValueError(f"Unsupported bit depth: {self.bits}")
        return x.reshape(-1, self.channels)


# ---------------------------------------------------------------- Recording sessions
class Session:
    """Contiguous WAV segments stitched as a single logical recording."""

    def __init__(self):
        self.files = []        # [(Wav, start_sample_in_session)]
        self.start = None      # Session start epoch seconds (from filename)
        self.total = 0

    @property
    def end(self):
        return self.start + self.total / SR

    @property
    def name(self):
        return Path(self.files[0][0].path).name

    def add(self, w):
        self.files.append((w, self.total))
        self.total += w.frames

    def close(self):
        for w, _ in self.files:
            w.close()

    def read(self, start, n):
        """Read [start, start+n) stereo float32 samples; pads out-of-range with silence."""
        out = np.zeros((n, 2), np.float32)
        for w, off in self.files:
            a, b = max(start, off), min(start + n, off + w.frames)
            if a >= b:
                continue
            x = w.read(a - off, b - a)
            if len(x) == 0:
                continue
            if x.shape[1] == 1:
                x = np.repeat(x, 2, axis=1)
            out[a - start : a - start + len(x)] = x[:, :2]
        return out

    def cache_key(self):
        h = hashlib.sha1("\n".join(file_key(w.path) for w, _ in self.files).encode()).hexdigest()
        return h[:16]


def parse_rec_time(name):
    m = re.search(r"(\d{8})_(\d{6})", name)
    if not m:
        return None
    t = dt.datetime.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S")
    return time.mktime(t.timetuple())


def load_sessions(audio_dir, ready_paths=None):
    recs = []
    ad = Path(audio_dir)
    if not ad.exists():
        return []
    for p in sorted(ad.glob("*.wav")):
        if p.name.startswith("."):
            continue
        if ready_paths is not None and str(p) not in ready_paths:
            continue
        t = parse_rec_time(p.name)
        if t is None:
            log(f"  skip (no timestamp in filename): {p.name}")
            continue
        try:
            w = Wav(p)
        except Exception as e:
            log(f"  skip (unreadable WAV): {p.name}: {e}")
            continue
        if w.sr != SR:
            log(f"  skip (sample rate {w.sr}, expected {SR}): {p.name}")
            w.close()
            continue
        recs.append((t, w))
    sessions = []
    for t, w in sorted(recs, key=lambda r: r[0]):
        s = sessions[-1] if sessions else None
        if s and abs(t - s.end) <= 3.0:
            s.add(w)
        else:
            s = Session()
            s.start = t
            s.add(w)
            sessions.append(s)
    return sessions


# ---------------------------------------------------------------- Camera clips
class Clip:
    def __init__(self, path, info):
        self.path = str(path)
        self.name = Path(path).name
        fmt = info.get("format", {})
        streams = info.get("streams", [])
        self.dur = float(fmt.get("duration", 0) or 0)
        ct = fmt.get("tags", {}).get("creation_time")
        self.cam_t = None
        if ct:
            self.cam_t = (
                dt.datetime.strptime(ct[:19], "%Y-%m-%dT%H:%M:%S")
                .replace(tzinfo=dt.timezone.utc)
                .timestamp()
            )
        self.has_audio = any(s.get("codec_type") == "audio" for s in streams)
        v = [s for s in streams if s.get("codec_type") == "video"]
        self.vcodec = v[0].get("codec_name") if v else None
        self.timecode = None
        for s in streams + [fmt]:
            tc = s.get("tags", {}).get("timecode")
            if tc:
                self.timecode = tc
                break


def probe_clips(video_dir, cache, only=None, ready_paths=None, ignore_dirs=None):
    clips = []
    vd = Path(video_dir)
    if not vd.exists():
        return clips
    ignored = ignore_dirs if ignore_dirs is not None else SYSTEM_IGNORE_DIRS
    pc = cache.setdefault("probe", {})
    for p in sorted(vd.iterdir()):
        if p.name.startswith(".") or p.name in ignored or not p.is_file() or p.suffix.lower() not in VIDEO_EXT:
            continue
        if only and not fnmatch.fnmatch(p.name, only):
            continue
        if ready_paths is not None and str(p) not in ready_paths:
            continue
        k = file_key(p)
        if k not in pc:
            try:
                pc[k] = json.loads(
                    run([FFPROBE, "-v", "error", "-print_format", "json",
                         "-show_format", "-show_streams", str(p)])
                )
            except Exception as e:
                log(f"  skip (ffprobe failed): {p.name}: {e}")
                continue
        clips.append(Clip(p, pc[k]))
    return clips


# ---------------------------------------------------------------- Features & cross-correlation
def envelope(inputs):
    """Stream-decode via ffmpeg to 200 Hz band-limited energy envelope."""
    cmd = [
        FFMPEG, "-v", "error", "-nostdin", *inputs,
        "-ac", "1", "-af", BAND, "-ar", str(FEAT_SR), "-f", "f32le", "-",
    ]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    step = HOP * 4
    parts, left = [], b""
    while True:
        data = p.stdout.read(step * 4000)
        if not data:
            break
        buf = left + data
        n = len(buf) // step * step
        x = np.frombuffer(buf[:n], np.float32).reshape(-1, HOP).astype(np.float64)
        parts.append((x * x).mean(axis=1))
        left = buf[n:]
    err = p.stderr.read()
    if p.wait() != 0:
        raise RuntimeError(f"ffmpeg decode failed: {err.decode(errors='ignore')[-500:]}")
    return np.concatenate(parts) if parts else np.zeros(0)


def onset(e):
    """Log-energy positive first difference (level-invariant onset strength)."""
    if len(e) < 2:
        return np.zeros(len(e))
    floor = np.percentile(e, 10) * 0.1 + 1e-14
    f = np.log(e + floor)
    d = np.maximum(0.0, np.diff(f, prepend=f[0]))
    return np.convolve(d, np.ones(3) / 3, mode="same")


def ncc_search(c, s, min_overlap=0.5, top_k=3):
    """Normalized cross-correlation of clip envelope c inside session envelope s."""
    m = len(c)
    pad = int(m * (1 - min_overlap))
    s2 = np.concatenate([np.zeros(pad), s, np.zeros(pad)])
    n = len(s2)
    if n < m or m == 0:
        return [(0, 0.0)], 0.0
    c0 = c - c.mean()
    cn = np.sqrt((c0 ** 2).sum()) + 1e-12
    nfft = next_pow2(n + m)
    corr = np.fft.irfft(np.fft.rfft(s2, nfft) * np.conj(np.fft.rfft(c0, nfft)), nfft)[: n - m + 1]
    cs = np.concatenate([[0.0], np.cumsum(s2)])
    cs2 = np.concatenate([[0.0], np.cumsum(s2 * s2)])
    ws, wq = cs[m:] - cs[:-m], cs2[m:] - cs2[:-m]
    std = np.sqrt(np.maximum(wq - ws * ws / m, 0.0))
    good = std > 1e-3 * (np.median(std[std > 0]) if np.any(std > 0) else 1.0)
    ncc = np.where(good, corr / (cn * std + 1e-12), 0.0)
    excl = int(FPS)  # exclude +/- 1s around each peak
    work = ncc.copy()
    peaks = []
    for _ in range(top_k):
        k = int(np.argmax(work))
        v = float(work[k])
        peaks.append((k - pad, v))
        work[max(0, k - excl) : k + excl] = -1.0
    ratio = peaks[0][1] / max(peaks[1][1] if len(peaks) > 1 else 0.0, 1e-3)
    return peaks, ratio


def bandlimit(x, lo=200.0, hi=4000.0):
    n = len(x)
    if n == 0:
        return x
    nfft = next_pow2(n)
    X = np.fft.rfft(x, nfft)
    f = np.fft.rfftfreq(nfft, 1.0 / SR)
    X[(f < lo) | (f > hi)] = 0
    return np.fft.irfft(X, nfft)[:n]


def fine_lag(c, s):
    """Sample-accurate 48 kHz cross-correlation lag of c inside s."""
    c = bandlimit(c.astype(np.float64))
    s = bandlimit(s.astype(np.float64))
    c -= c.mean()
    m, n = len(c), len(s)
    if m == 0 or n < m:
        return 0, 0.0
    nfft = next_pow2(n + m)
    corr = np.fft.irfft(np.fft.rfft(s, nfft) * np.conj(np.fft.rfft(c, nfft)), nfft)[: n - m + 1]
    cs2 = np.concatenate([[0.0], np.cumsum(s * s)])
    en = np.sqrt(np.maximum(cs2[m:] - cs2[:-m], 1e-20))
    ncc = corr / (np.sqrt((c * c).sum()) * en + 1e-20)
    k = int(np.argmax(np.abs(ncc)))  # abs() handles inverted polarity
    return k, float(ncc[k])


def decode_clip_audio(clip, start, dur):
    cmd = [FFMPEG, "-v", "error", "-nostdin"]
    if start > 0:
        cmd += ["-ss", f"{start:.6f}"]
    cmd += [
        "-t", f"{dur:.6f}", "-i", clip.path, "-map", "0:a:0",
        "-ac", "1", "-ar", str(SR), "-f", "f32le", "-",
    ]
    return np.frombuffer(run(cmd), np.float32)


def file_envelope(path, cache_dir):
    """200 fps envelope of a single WAV, cached on disk per file (path + size + mtime)."""
    key = hashlib.sha1(file_key(path).encode()).hexdigest()
    f = Path(cache_dir) / f"wav_{key}.npy"
    if f.exists():
        try:
            os.utime(f, None)  # mark as recently used for cache pruning
        except OSError:
            pass
        return np.load(f)
    e = envelope(["-i", str(path)])
    np.save(f, e)
    return e


SEAM_FRAMES = 3  # first 15 ms of each follow-on segment are flattened (see session_envelope)


def session_envelope(sess, cache_dir, memo=None):
    """Session envelope assembled from per-file envelopes.

    Each file is analysed once and cached, so an all-day recording that grows by one
    5-minute segment only costs that segment instead of re-decoding the whole day.
    Files are placed at their exact sample offset (rounded per file, never accumulated),
    and the <=1 frame seams are filled with the neighbouring value so they create no onsets.
    """
    if memo is not None and id(sess) in memo:
        return memo[id(sess)]
    hop48 = SR / FPS
    total = int(sess.total // hop48)
    out = np.zeros(total)
    filled = 0
    for w, off in sess.files:
        e = file_envelope(w.path, cache_dir)
        if off > 0 and len(e) > SEAM_FRAMES:
            # Filter start-up transient of a separately decoded file would look like an onset.
            e = e.copy()
            e[:SEAM_FRAMES] = e[SEAM_FRAMES]
        i0 = min(total, int(round(off / hop48)))
        i1 = min(total, i0 + len(e))
        if i0 > filled and filled > 0:
            out[filled:i0] = out[filled - 1]
        if i1 > i0:
            out[i0:i1] = e[: i1 - i0]
        filled = max(filled, i1)
    if 0 < filled < total:
        out[filled:] = out[filled - 1]
    if memo is not None:
        memo[id(sess)] = out
    return out


def search_range(sess, cam_t, clip_dur, window_sec):
    """Envelope index range [lo, hi) of sess that can contain the clip's first COARSE_WIN seconds."""
    total = int(sess.total // (SR / FPS))
    if cam_t is None:
        return 0, total
    win = min(clip_dur, COARSE_WIN)
    lo = int(np.floor((cam_t - window_sec - sess.start) * FPS))
    hi = int(np.ceil((cam_t + window_sec + win - sess.start) * FPS))
    lo = max(0, min(lo, total))
    return lo, max(lo, min(hi, total))


def prune_cache(cache_dir, max_age_days=CACHE_MAX_AGE_DAYS):
    """Delete envelope cache files not used for max_age_days (always-on recording creates many)."""
    cutoff = time.time() - max_age_days * 86400
    for f in list(Path(cache_dir).glob("wav_*.npy")) + list(Path(cache_dir).glob("sess_*")):
        try:
            if f.stat().st_mtime < cutoff:
                f.unlink()
        except OSError:
            pass


# ---------------------------------------------------------------- Loudness & NG detection
def measure_lufs(wav_path):
    """Measure integrated loudness (EBU R128 LUFS) via ffmpeg; returns None if silent/failed."""
    cmd = [
        FFMPEG, "-nostdin", "-hide_banner", "-i", str(wav_path),
        "-af", "ebur128=framelog=quiet", "-f", "null", "-",
    ]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    txt = r.stderr.decode(errors="ignore")
    m = re.findall(r"I:\s*(-?\d+(?:\.\d+)?)\s*LUFS", txt)
    if not m:
        return None
    val = float(m[-1])
    return None if val <= -60.0 else val


class NGDetector:
    """Detect spoken NG phrases at the tail of aligned audio using faster-whisper."""

    def __init__(
        self,
        model_name="base",
        phrases=DEFAULT_NG_PHRASES,
        tail_sec=6.0,
        cache_dir=None,
        threads=2,
        language="zh",
    ):
        self.model_name = model_name
        self.phrases = tuple(p.strip() for p in phrases if p.strip())
        self.tail_sec = tail_sec
        self.cache_dir = str(cache_dir) if cache_dir else None
        self.threads = threads
        self.language = language if language and language.lower() != "auto" else None
        self._model = None

    def _ensure_model(self):
        if self._model is None:
            from faster_whisper import WhisperModel
            log(f"  loading faster-whisper model ({self.model_name}) ...")
            self._model = WhisperModel(
                self.model_name,
                device="cpu",
                compute_type="int8",
                cpu_threads=self.threads,
                download_root=self.cache_dir,
            )
        return self._model

    def unload(self):
        if self._model is not None:
            self._model = None
            gc.collect()

    def check(self, wav_path, dur_sec, tmp_tail):
        start = max(0.0, dur_sec - self.tail_sec)
        cmd = [FFMPEG, "-v", "error", "-nostdin", "-y"]
        if start > 0:
            cmd += ["-ss", f"{start:.3f}"]
        cmd += ["-i", str(wav_path), "-ac", "1", "-ar", "16000", "-af", "dynaudnorm", str(tmp_tail)]
        run(cmd)
        model = self._ensure_model()
        prompt = ", ".join(self.phrases)
        segs, _ = model.transcribe(
            str(tmp_tail),
            language=self.language,
            beam_size=1,
            vad_filter=True,
            initial_prompt=prompt,
        )
        text = "".join(s.text for s in segs).strip()
        clean = re.sub(r"[\s，。！？、,.!?\"'“”‘’\-_]", "", text).lower()
        hit = next(
            (p for p in self.phrases if re.sub(r"[\s，。！？、,.!?\"'“”‘’\-_]", "", p).lower() in clean),
            None,
        )
        return (hit is not None), text, hit


# ---------------------------------------------------------------- Render & mux
def render_audio(sess, A, b, n_out, out_wav, chunk=2 * SR, xf=240):
    """Slice aligned audio (session_time = A + b * clip_time) with 5 ms crossfades for drift correction."""
    A_s = A * SR
    fade_in = np.linspace(0, 1, xf, dtype=np.float32)[:, None]
    fade_out = 1 - fade_in
    with wave.open(str(out_wav), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(SR)
        tail = None
        for o0 in range(0, n_out, chunk):
            n = min(chunk, n_out - o0)
            s0 = int(round(A_s + b * o0))
            seg = sess.read(s0, n + xf)
            if tail is not None:
                seg[:xf] = seg[:xf] * fade_in + tail * fade_out
            tail = seg[n:].copy()
            block = seg[:n]
            i = np.clip(np.round(block * 8388607.0), -8388608, 8388607).astype("<i4")
            w.writeframes(i.view(np.uint8).reshape(-1, 4)[:, :3].tobytes())


# ---------------------------------------------------------------- Sony non-real-time metadata
# Sony cameras append a top-level ISO 'meta' box (handler 'nrtm') to each clip. It holds the
# NonRealTimeMeta XML (CaptureGammaEquation = s-log3-cine, colour primaries, lens, related LUT)
# plus the embedded "Look Control" LUT. Players / NLEs use it to auto-apply LUTs, and ffmpeg
# drops it when re-muxing. Its items are idat-relative, so the box can be copied verbatim to the
# end of the output file without touching any offsets.
NRTM_MAX_BYTES = 64 * 1024 * 1024


def _top_level_boxes(f, file_size):
    pos = 0
    while pos + 8 <= file_size:
        f.seek(pos)
        hdr = f.read(16)
        if len(hdr) < 8:
            return
        size, typ = struct.unpack(">I4s", hdr[:8])
        hl = 8
        if size == 1:
            if len(hdr) < 16:
                return
            size = struct.unpack(">Q", hdr[8:16])[0]
            hl = 16
        elif size == 0:
            size = file_size - pos
        if size < hl:
            return
        yield pos, size, hl, typ
        pos += size


def _find_nrtm_meta(f, file_size):
    for pos, size, hl, typ in _top_level_boxes(f, file_size):
        if typ != b"meta" or size > NRTM_MAX_BYTES:
            continue
        f.seek(pos + hl)
        head = f.read(min(size - hl, 64))
        i = head.find(b"hdlr")
        if i >= 0 and head[i + 12 : i + 16] == b"nrtm":
            return pos, size
    return None


def read_sony_nrt_meta(path):
    """Raw bytes of the clip's Sony 'nrtm' meta box, or None."""
    try:
        with open(path, "rb") as f:
            hit = _find_nrtm_meta(f, os.path.getsize(path))
            if hit:
                f.seek(hit[0])
                return f.read(hit[1])
    except OSError:
        pass
    return None


def append_sony_nrt_meta(src, dst):
    """Append src's Sony shooting metadata box to dst (once). Returns True when written."""
    box = read_sony_nrt_meta(src)
    if not box:
        return False
    with open(dst, "rb") as f:
        if _find_nrtm_meta(f, os.path.getsize(dst)):
            return False
    with open(dst, "ab") as f:
        f.write(box)
    return True


def backfill_sony_meta(video_dir, out_dir, ng_folder="_ng"):
    """Add the Sony metadata box to already exported files that lack it (matched by file stem)."""
    video_dir, out_dir = Path(video_dir), Path(out_dir)
    sources = {}
    for p in video_dir.iterdir():
        if p.is_file() and p.suffix.lower() in VIDEO_EXT and not p.name.startswith("."):
            sources.setdefault(p.stem, p)
    done = skipped = missing = 0
    for d in (out_dir, out_dir / ng_folder):
        if not d.is_dir():
            continue
        for out in sorted(d.glob("*.MOV")):
            if out.name.startswith("."):
                continue
            src = sources.get(out.stem)
            if src is None:
                missing += 1
                continue
            st = out.stat()
            if append_sony_nrt_meta(src, out):
                os.utime(out, (st.st_atime, st.st_mtime))
                done += 1
            else:
                skipped += 1
    log(f"Sony metadata backfill: added {done}, already present / no metadata {skipped}, source missing {missing}")
    return done


def mux(clip, wav_path, out_path, gain_db=0.0, output_format="float32", keep_camera_audio=True):
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_name("." + out_path.stem + ".partial.mov")
    cmd = [
        FFMPEG, "-v", "error", "-nostdin", "-y",
        "-i", clip.path, "-i", str(wav_path),
        "-map", "0:v:0", "-map", "1:a:0",
    ]
    include_cam = bool(clip.has_audio and keep_camera_audio)
    if include_cam:
        cmd += ["-map", "0:a:0"]
    cmd += ["-c:v", "copy"]
    if clip.vcodec == "hevc":
        cmd += ["-tag:v", "hvc1"]
    if abs(gain_db) >= 0.05:
        cmd += ["-filter:a:0", f"volume={gain_db:.2f}dB"]
    codec = "pcm_f32le" if output_format == "float32" else "pcm_s24le"
    cmd += [
        "-c:a:0", codec,
        "-metadata:s:a:0", "title=Recorder",
        "-disposition:a:0", "default",
    ]
    if include_cam:
        cmd += [
            "-c:a:1", "copy",
            "-metadata:s:a:1", "title=Camera",
            "-disposition:a:1", "0",
        ]
    cmd += ["-map_metadata", "0"]
    if clip.timecode:
        cmd += ["-timecode", clip.timecode]
    cmd += ["-f", "mov", str(tmp)]
    run(cmd)
    try:
        os.chmod(tmp, 0o664)
    except OSError:
        pass
    try:
        append_sony_nrt_meta(clip.path, tmp)
    except OSError as e:
        log(f"  warning: could not copy Sony metadata: {e}")
    os.replace(tmp, out_path)
    st = os.stat(clip.path)
    os.utime(out_path, (st.st_atime, st.st_mtime))


# ---------------------------------------------------------------- Alignment pipeline
def align_clip(clip, cands, cache_dir, window_sec=None, memo=None):
    win = min(clip.dur, COARSE_WIN)
    cf = onset(envelope(["-t", f"{win:.3f}", "-i", clip.path, "-map", "0:a:0"]))
    best = None
    for s in cands:
        env = session_envelope(s, cache_dir, memo)
        # Search only around the camera timestamp: all-day sessions stay cheap and far-away
        # look-alike sounds can't produce a false match.
        if window_sec is not None:
            lo, hi = search_range(s, clip.cam_t, clip.dur, window_sec)
        else:
            lo, hi = 0, len(env)
        peaks, ratio = ncc_search(cf, onset(env[lo:hi]))
        peaks = [(k + lo, v) for k, v in peaks]
        if best is None or peaks[0][1] > best[1][0][1]:
            best = (s, peaks, ratio)
    sess, peaks, ratio = best
    k, peak = peaks[0]
    res = dict(session=sess, peak=peak, ratio=ratio, A=k / FPS, b=1.0, fine=None, drift_ppm=0.0)
    coarse_ok = (peak >= MIN_PEAK and ratio >= MIN_RATIO)
    if peak < 0.12:
        res["status"] = "LOW_CONF"
        return res

    # Re-verify ambiguous coarse peaks at 48 kHz
    if not coarse_ok:
        c0 = decode_clip_audio(clip, 0.0, min(clip.dur, 30.0))
        best_f = None
        for pk, pv in peaks:
            if pv < 0.12:
                continue
            R = 0.08
            s0 = int(round((pk / FPS - R) * SR))
            sa = sess.read(s0, len(c0) + int(2 * R * SR)).mean(axis=1)
            lag, v = fine_lag(c0, sa)
            if best_f is None or abs(v) > abs(best_f[2]):
                best_f = (pk, pv, v, (s0 + lag) / SR)
        if not best_f or abs(best_f[2]) < 0.15:
            res["fine"] = abs(best_f[2]) if best_f else 0.0
            res["status"] = "LOW_CONF"
            return res
        res["A"], res["peak"] = best_f[3], best_f[1]

    # Fine alignment windows: head + tail for >=60s clips to measure clock drift
    if clip.dur >= 60:
        wins = [(0.0, FINE_WIN), (clip.dur - FINE_WIN - 0.5, FINE_WIN)]
    else:
        wins = [(0.0, min(clip.dur, 30.0))]
    meas = []
    for ws, L in wins:
        c = decode_clip_audio(clip, ws, L)
        R = 0.06 + MAX_DRIFT * ws
        s0 = int(round((res["A"] + ws - R) * SR))
        s = sess.read(s0, len(c) + int(2 * R * SR)).mean(axis=1)
        lag, v = fine_lag(c, s)
        meas.append((ws, (s0 + lag) / SR, v))
    good = [m for m in meas if abs(m[2]) >= MIN_FINE]
    if len(good) == 2:
        (w1, o1, _), (w2, o2, _) = good
        b = (o2 - o1) / (w2 - w1)
        if abs(b - 1) <= MAX_DRIFT:
            res["b"], res["A"] = b, o1 - b * w1
        else:
            res["A"] = o1 - w1
    elif good:
        res["A"] = good[0][1] - good[0][0]
    res["fine"] = min(abs(m[2]) for m in meas)
    res["drift_ppm"] = (res["b"] - 1) * 1e6
    res["status"] = "OK" if good else ("OK(coarse)" if coarse_ok else "LOW_CONF")
    return res


def process_batch(
    video_dir="/data/camera",
    audio_dir="/data/audio",
    out_dir="/data/output",
    cache_dir="/cache",
    ng_folder="_ng",
    window_min=120.0,
    only=None,
    dry_run=False,
    force=False,
    target_lufs=-16.0,
    max_gain_db=20.0,
    output_format="float32",
    keep_camera_audio=True,
    ng_detector=None,
    ready_videos=None,
    ready_audios=None,
):
    out_dir = Path(out_dir)
    ng_dir = out_dir / ng_folder
    cache_dir = Path(cache_dir)
    cache_dir.mkdir(parents=True, exist_ok=True)
    cache_file = cache_dir / "probe_cache.json"
    cache = json.loads(cache_file.read_text()) if cache_file.exists() else {}

    global last_deferred
    last_deferred = 0
    prune_cache(cache_dir)

    sessions = load_sessions(audio_dir, ready_paths=ready_audios)
    if not sessions:
        return 0, 0
    newest_end = max(s.end for s in sessions)
    env_memo = {}

    ignore_dirs = compute_ignore_dirs(video_dir, audio_dir, out_dir, ng_folder)

    try:
        clips = probe_clips(
            video_dir, cache, only=only, ready_paths=ready_videos, ignore_dirs=ignore_dirs
        )
        cache_file.write_text(json.dumps(cache))
        W = window_min * 60
        todo, skipped_old = [], 0
        for c in clips:
            # If clip has no creation_time metadata, try all sessions
            if c.cam_t is None:
                cands = list(sessions)
            else:
                cands = [s for s in sessions if s.start - W <= c.cam_t <= s.end + W]
            if not cands:
                skipped_old += 1
                continue
            stem = Path(c.name).stem + ".MOV"
            out = out_dir / stem
            out_ng = ng_dir / stem
            if (out.exists() or out_ng.exists()) and not force and not dry_run:
                continue
            todo.append((c, cands, out, out_ng))

        if not todo:
            return 0, 0

        log(f"== Processing {len(todo)} clip(s) (scanned {len(clips)}, skipped {skipped_old} outside window)")
        if not dry_run:
            out_dir.mkdir(parents=True, exist_ok=True)
        report = out_dir / "sync_report.csv"
        rows = []
        for i, (c, cands, out, out_ng) in enumerate(todo, 1):
            t0 = time.time()
            row = dict(clip=c.name, duration=f"{c.dur:.2f}")
            try:
                if not c.has_audio:
                    row["status"] = "NO_AUDIO"
                else:
                    r = align_clip(c, cands, cache_dir, window_sec=W, memo=env_memo)
                    s = r["session"]
                    clip_end = r["A"] + c.dur * r["b"]
                    if (
                        r["status"].startswith("OK")
                        and clip_end > s.total / SR - 0.5
                        and s.end >= newest_end - 1.0
                        and time.time() - s.end < LIVE_GRACE_SEC
                    ):
                        last_deferred += 1
                        log(f"  [{i}/{len(todo)}] {c.name:24s} waiting for the rest of the recording, will retry")
                        continue
                    mac_t = s.start + r["A"]
                    row.update(
                        status=r["status"],
                        session=s.name,
                        offset_s=f"{r['A']:.5f}",
                        rec_time=time.strftime("%H:%M:%S", time.localtime(mac_t)),
                        cam_clock_err=f"{(c.cam_t - mac_t):+.1f}" if c.cam_t else "",
                        peak=f"{r['peak']:.3f}",
                        ratio=f"{r['ratio']:.2f}",
                        fine="" if r["fine"] is None else f"{r['fine']:.3f}",
                        drift_ppm=f"{r['drift_ppm']:+.1f}",
                    )
                    if r["status"].startswith("OK") and not dry_run:
                        tmp_wav = cache_dir / "render.wav"
                        tmp_tail = cache_dir / "tail.wav"
                        render_audio(s, r["A"], r["b"], int(round(c.dur * SR)), tmp_wav)

                        gain_db = 0.0
                        if target_lufs is not None and target_lufs < 0:
                            lufs = measure_lufs(tmp_wav)
                            if lufs is not None:
                                gain_db = max(-12.0, min(max_gain_db, target_lufs - lufs))
                                row["lufs"] = f"{lufs:.1f}"
                                row["gain_db"] = f"{gain_db:+.1f}"

                        dest = out
                        if ng_detector is not None:
                            is_ng, text, hit = ng_detector.check(tmp_wav, c.dur, tmp_tail)
                            tmp_tail.unlink(missing_ok=True)
                            row["ng_text"] = text[:80]
                            if is_ng:
                                dest = out_ng
                                row["status"] = f"NG({hit})"

                        mux(
                            c,
                            tmp_wav,
                            dest,
                            gain_db=gain_db,
                            output_format=output_format,
                            keep_camera_audio=keep_camera_audio,
                        )
                        tmp_wav.unlink(missing_ok=True)
                        row["output"] = str(dest)
            except Exception as e:
                row["status"] = "ERROR"
                row["error"] = str(e)[:300]
            row["seconds"] = f"{time.time() - t0:.1f}"
            rows.append(row)
            extra = ""
            if row.get("gain_db"):
                extra += f"  gain={row['gain_db']}dB"
            if row.get("ng_text"):
                extra += f"  tail='{row['ng_text']}'"
            if row.get("error"):
                extra += f"  err={row['error']}"
            log(
                f"  [{i}/{len(todo)}] {c.name:24s} {row['status']:10s} "
                f"rec={row.get('rec_time', '-'):>8s}  corr={row.get('peak', '-')}/{row.get('fine', '-')}  "
                f"drift={row.get('drift_ppm', '-')}ppm  {row['seconds']}s{extra}"
            )

        if not dry_run and rows:
            fields = [
                "run_at", "clip", "status", "duration", "session", "offset_s", "rec_time",
                "cam_clock_err", "peak", "ratio", "fine", "drift_ppm", "lufs", "gain_db",
                "ng_text", "seconds", "output", "error",
            ]
            new = not report.exists()
            with open(report, "a", newline="", encoding="utf-8-sig") as f:
                w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
                if new:
                    w.writeheader()
                now = time.strftime("%Y-%m-%d %H:%M:%S")
                for r in rows:
                    w.writerow(dict(run_at=now, **r))
            try:
                os.chmod(report, 0o664)
            except OSError:
                pass

        ok = sum(r["status"].startswith(("OK", "NG(")) for r in rows)
        bad = [r["clip"] for r in rows if not r["status"].startswith(("OK", "NG("))]
        log(f"== Batch done: {ok} succeeded" + (f", {len(bad)} need review: {', '.join(bad)}" if bad else ""))
        return ok, len(bad)
    finally:
        for s in sessions:
            s.close()


def main():
    default_fmt = os.environ.get("OUTPUT_FORMAT")
    if not default_fmt:
        default_fmt = "float32" if env_bool("AUDIO_FLOAT32", True) else "pcm24"

    ap = argparse.ArgumentParser(description="CamSync: waveform-align external WAV recordings to camera clips")
    ap.add_argument("--video-dir", default=os.environ.get("VIDEO_DIR", "/data/camera"))
    ap.add_argument("--audio-dir", default=os.environ.get("AUDIO_DIR", "/data/audio"))
    ap.add_argument("--out-dir", default=os.environ.get("OUT_DIR", "/data/output"))
    ap.add_argument("--cache-dir", default=os.environ.get("CACHE_DIR", "/cache"))
    ap.add_argument("--ng-folder", default=os.environ.get("NG_FOLDER", "_ng"))
    ap.add_argument("--window-min", type=float, default=float(os.environ.get("WINDOW_MIN", "120")))
    ap.add_argument("--only", "--camera-glob", dest="only", default=os.environ.get("CAMERA_GLOB") or None)
    ap.add_argument("--dry-run", action="store_true", help="Analyze only without writing output files")
    ap.add_argument("--backfill-sony-meta", action="store_true",
                    help="Only add Sony shooting metadata (S-Log / LUT info) to existing exports, then exit")
    ap.add_argument("--force", action="store_true", help="Re-process clips even if output already exists")
    ap.add_argument("--target-lufs", type=float, default=float(os.environ.get("TARGET_LUFS", "-16.0")),
                    help="Target loudness in LUFS (0 disables normalization)")
    ap.add_argument("--max-gain-db", type=float, default=float(os.environ.get("MAX_GAIN_DB", "20.0")))
    ap.add_argument("--output-format", choices=("float32", "pcm24"), default=default_fmt)
    ap.add_argument("--no-camera-audio", action="store_true",
                    default=not env_bool("KEEP_CAMERA_AUDIO", True),
                    help="Do not include original camera audio as track 2")
    ap.add_argument("--ng", action="store_true", default=env_bool("NG_ENABLE", False),
                    help="Enable spoken NG phrase detection at clip tail")
    ap.add_argument("--ng-model", default=os.environ.get("NG_MODEL", "base"))
    ap.add_argument("--ng-tail", type=float, default=float(os.environ.get("NG_TAIL_SEC", "6.0")))
    ap.add_argument("--ng-phrases", default=os.environ.get("NG_PHRASES", ",".join(DEFAULT_NG_PHRASES)))
    ap.add_argument("--ng-language", default=os.environ.get("NG_LANGUAGE", "zh"))
    ap.add_argument("--ng-threads", type=int, default=int(os.environ.get("NG_THREADS", "2")))
    args = ap.parse_args()

    if args.backfill_sony_meta:
        backfill_sony_meta(args.video_dir, args.out_dir, args.ng_folder)
        return 0

    ng = None
    if args.ng:
        ng = NGDetector(
            model_name=args.ng_model,
            phrases=args.ng_phrases.split(","),
            tail_sec=args.ng_tail,
            cache_dir=Path(args.cache_dir) / "whisper",
            threads=args.ng_threads,
            language=args.ng_language,
        )
    ok, bad = process_batch(
        video_dir=args.video_dir,
        audio_dir=args.audio_dir,
        out_dir=args.out_dir,
        cache_dir=args.cache_dir,
        ng_folder=args.ng_folder,
        window_min=args.window_min,
        only=args.only,
        dry_run=args.dry_run,
        force=args.force,
        target_lufs=None if args.target_lufs == 0 else args.target_lufs,
        max_gain_db=args.max_gain_db,
        output_format=args.output_format,
        keep_camera_audio=not args.no_camera_audio,
        ng_detector=ng,
    )
    if ng:
        ng.unload()
    return 0 if bad == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
