# How CamSync Works

This document explains the signal processing and media pipeline shared by CamSync's native Swift engine (`CamSyncCore`) and Python Docker worker (`docker/camsync/align.py`).

---

## 1. Session Stitching

CamSync records 48 kHz / 24-bit WAV files in 30-minute segments named `yyyyMMdd_HHmmss.wav`. When loading recordings:

- Segments whose start timestamp is within **3 seconds** of the previous segment's end time are stitched into a single logical **Session** without copying audio data on disk.
- For each camera clip, CamSync reads its embedded `creation_time` metadata and selects candidate sessions whose time span overlaps `creation_time ± WINDOW_MIN` (default ±120 minutes). This tolerates camera clock drift and timezone offsets while avoiding unnecessary searches across days of recordings.

---

## 2. Two-Stage Waveform Alignment

### Stage 1: Coarse Envelope Search (200 fps)

Directly cross-correlating hours of 48 kHz audio is slow and sensitive to room acoustics/EQ differences between a close-mic vocal chain and an on-camera scratch mic.

1. Both the camera scratch track (first `min(duration, 120s)`) and the candidate recording session are band-pass filtered to **200 Hz – 4000 Hz** (speech fundamentals and formants, rejecting rumble and hiss) and reduced to a **200 Hz energy envelope** (5 ms hop at 16 kHz).
2. The envelope is converted to a level-invariant **onset strength** curve: positive first difference of `log(energy + floor)`, smoothed with a 3-frame boxcar filter.
3. FFT-based **Normalized Cross-Correlation (NCC)** locates the top 3 candidate peaks separated by at least ±1 second, allowing up to 50% partial overlap at session boundaries.
4. A coarse match is accepted immediately if `peak ≥ 0.20` and `peak / second_peak ≥ 1.30`. Ambiguous peaks (`0.12 ≤ peak < 0.20` or low ratio) are re-verified at 48 kHz before accepting or rejecting as `LOW_CONF`.

### Stage 2: Sample-Accurate 48 kHz Fine Alignment & Drift Estimation

1. Around the coarse offset, CamSync decodes 48 kHz audio from the clip and reads the corresponding window (±60 ms search margin) from the WAV session.
2. Both signals are FFT band-limited to **200 Hz – 4000 Hz** and cross-correlated at full 48 kHz resolution using `argmax(|NCC|)` (taking absolute value handles inverted phase/polarity between devices).
3. **Clock Drift Compensation**:
   - Clips `< 60 s` use a single fine window (`min(duration, 30s)`).
   - Clips `≥ 60 s` measure two 20-second fine windows — one at the head (`t = 0`) and one near the tail (`t = duration - 20.5s`).
   - From the two offsets `(w1, o1)` and `(w2, o2)`, CamSync computes the relative playback rate:
     $$b = \frac{o_2 - o_1}{w_2 - w_1}$$
   - If $|b - 1| \le 300\text{ ppm}$ (typical crystal oscillator mismatch is 5–80 ppm), the audio is sliced in 2-second blocks at $s_0 = \text{round}(A \cdot f_s + b \cdot o_0)$ with 5 ms (240-sample) linear crossfades between blocks. Each step shifts by only a few samples, eliminating long-clip lip-sync drift without audible artifacts or heavy resampling.

---

## 3. EBU R128 Loudness & 32-bit Float Headroom

1. Integrated loudness (`I`, in LUFS) is measured according to **ITU-R BS.1770 / EBU R128**.
2. A single **pure linear gain** is computed:
   $$\Delta G = \text{clamp}(\text{target\_lufs} - I,\ -12\text{ dB},\ +\text{max\_gain\_db})$$
   Default `target_lufs = -16.0 LUFS`, `max_gain_db = +20.0 dB`.
3. No dynamic range compression or brickwall limiting is applied. Instead, the gained audio is written as **32-bit IEEE floating-point PCM (`pcm_f32le`)** inside the `.MOV` container.
4. Peaks exceeding `0 dBFS` are stored faithfully without clipping and can be pulled down losslessly in DaVinci Resolve, Final Cut Pro, or Premiere Pro.

---

## 4. Tail NG Phrase Detection

1. Only the last `NG_TAIL_SEC` seconds (default `6 s`) of the **aligned recorder audio** (not the noisy camera scratch mic) are extracted, resampled to 16 kHz mono, and normalized for speech recognition.
2. **Local macOS engine** uses Apple's on-device `SFSpeechRecognizer`; **Docker engine** uses `faster-whisper` (`int8` on CPU, unloaded after each batch).
3. Punctuation and whitespace are stripped from the transcript and checked against the user's configured phrase list. Matches route the output `.MOV` into `<output>/<NG_FOLDER>/` (default `_ng/`).

---

## 5. Lossless `.MOV` Muxing

- **Video**: Stream-copied untouched (`-c:v copy`; HEVC streams tagged `hvc1` for QuickTime/Final Cut Pro compatibility).
- **Audio Track 1 (default)**: Aligned recorder audio (`pcm_f32le` or `pcm_s24le`, titled `Recorder`).
- **Audio Track 2 (optional)**: Original camera audio stream-copied as a safety backup (titled `Camera`, non-default disposition).
- **Metadata**: Container metadata, original timecode, and filesystem `mtime` are preserved. Files are written to a hidden `.partial.mov` temporary path and atomically renamed into place so downstream tools never observe half-written clips.
