#!/usr/bin/env python3
"""MR-SMS v3 converter: audio -> self-describing additively-synthesised stream.

Changes over the repo's v2 (see README-PATCH.md):
  * 160-byte header carries magic/version/fps/voices/noise-bands/frame-count/freq-scale
    and the 16 noise band {freq, Q, gain} rows. The player reads its whole format from
    the file, so a 128-voice default can never again be played back as 192 voices.
  * exact frame stride = voices*3 + noise_bands; v2 files (real mthw.bin = 192 voices,
    592 B/frame) still decode 1:1.
  * noise bands are now time-domain bandpass RMS envelopes, sqrt-companded, with gains
    calibrated to the real output level of the shipped warm_texture.wav, so percussion is
    audible instead of -76 dB below the sine bank.
  * default --voices 192 (matches README / synth).

Binary layout (little-endian):
  header  160 B:
    0   4s  magic "MRSA"
    4   B   version = 3
    5   B   fps (60)
    6   H   voices (slots per frame)
    8   B   noise band count (16)
    9   B   flags (bit0 = noise envelope sqrt-companded)
    10  I   frame count
    14  I   sample rate (44100)
    18  H   freq scale (freq_hz = freq_q / freq_scale)
    20  12x reserved
    32  16 x { H freq_hz, H q_x100, f gain }   noise band table (8 B each)
  frames  160 + frame*stride:
    voices x { H freq_q, B amp_u8 }      amp_linear = (amp_u8/255)^2
    noise_bands x B                      env = (u8/255)^2   (0 = silent)
"""
from __future__ import annotations

import argparse
import struct
from pathlib import Path

import librosa
import numpy as np
import scipy.signal as sig
from scipy.optimize import linear_sum_assignment

SAMPLE_RATE = 44100          # 44100 / 735 = 60.000000 fps exactly
FPS = 60
HOP = SAMPLE_RATE // FPS     # 735
BYTES_PER_VOICE = 3
FREQ_SCALE = 4.0             # 0.25 Hz per LSB

MAGIC = b"MRSA"
VERSION = 3
HEADER_SIZE = 160
NOISE_BAND_COUNT = 16

# (center_hz, Q) - must match what the player builds as AudioFilter Bandpass.
NOISE_BANDS: tuple[tuple[float, float], ...] = (
    (145, 2.8), (207, 2.8), (291, 2.8), (407, 2.8),
    (567, 2.8), (789, 2.8), (1091, 3.0), (1497, 3.0),
    (2028, 3.0), (2699, 3.2), (3543, 3.2), (4589, 3.2),
    (5791, 3.4), (7070, 3.4), (8305, 3.4), (9434, 3.2),
)
# RMS of each band when the shipped audio/warm_texture.wav (peak 0.90, rms 0.2243) is
# passed through an RBJ bandpass at (center, Q). Used to turn a desired band amplitude
# into an AudioPlayer.Volume. Re-measure with make_assets.py if you change the noise asset.
PINK_BAND_RMS: tuple[float, ...] = (
    0.0489, 0.0491, 0.0491, 0.0490, 0.0490, 0.0489, 0.0473, 0.0472,
    0.0470, 0.0454, 0.0449, 0.0441, 0.0419, 0.0407, 0.0393, 0.0389,
)
NOISE_ENV_GATE_U8 = 6
# All 16 band players loop the same pink asset at the same time, so neighbouring band
# outputs are correlated and sum ~+3 dB above a quadrature sum (measured 1.41x on the
# reference track). Scale the calibrated gain to land on the true percussive RMS.
NOISE_COHERENCE_SCALE = 0.7071

# Multi-resolution harmonic bands @ 44.1 kHz: (lo_hz, hi_hz, n_fft, win_len, min_spacing_hz)
# Top edge is 8800 Hz = 440 Hz asset * PlaybackSpeed max 20 (AudioPlayer.PlaybackSpeed 0..20).
MR_BANDS: tuple[tuple[float, float, int, int, float], ...] = (
    (35.0, 300.0, 16384, 7168, 8.0),
    (300.0, 2400.0, 8192, 3072, 11.0),
    (2400.0, 8800.0, 4096, 1536, 22.0),
)
CONTINUE_FREQ_RATIO = 0.045


def bandpass(x: np.ndarray, f0: float, q: float, sr: int = SAMPLE_RATE) -> np.ndarray:
    """RBJ constant-skirt bandpass (0 dB peak), same response class as AudioFilter Bandpass."""
    w0 = 2.0 * np.pi * f0 / sr
    alpha = np.sin(w0) / (2.0 * q)
    b = np.array([alpha, 0.0, -alpha]) / (1.0 + alpha)
    a = np.array([1.0, -2.0 * np.cos(w0) / (1.0 + alpha), (1.0 - alpha) / (1.0 + alpha)])
    return sig.lfilter(b, a, x)


def _extract_clean_peaks_band(
    mag_frame: np.ndarray,
    *,
    sr: int,
    n_fft: int,
    win_len: int,
    lo_hz: float,
    hi_hz: float,
    min_spacing_hz: float,
    max_peaks: int,
) -> tuple[np.ndarray, np.ndarray]:
    """Iterative peak picking with Hann main-lobe suppression so quiet harmonies aren't masked."""
    work = mag_frame.copy()
    n_bins = work.shape[0]
    min_bin = max(2, int(np.ceil(lo_hz * n_fft / sr)))
    max_bin = min(n_bins - 3, int(np.floor(hi_hz * n_fft / sr)))
    if max_bin <= min_bin:
        return np.empty(0, dtype=np.float32), np.empty(0, dtype=np.float32)

    lobe_hw = max(2, int(np.ceil(1.6 * n_fft / win_len)))
    min_sp_bins = max(2, int(np.round(min_spacing_hz * n_fft / sr)))
    suppress_hw = max(min_sp_bins, lobe_hw)

    band_max = float(np.max(work[min_bin : max_bin + 1]))
    if band_max <= 1e-8:
        return np.empty(0, dtype=np.float32), np.empty(0, dtype=np.float32)
    stop_thresh = band_max * 0.004

    freqs_out: list[float] = []
    mags_out: list[float] = []

    for _ in range(max_peaks):
        sub = work[min_bin : max_bin + 1]
        rel_idx = int(np.argmax(sub))
        pk_val = float(sub[rel_idx])
        if pk_val <= stop_thresh:
            break

        b = min_bin + rel_idx
        alpha = float(np.log(max(mag_frame[b - 1], 1e-12)))
        beta = float(np.log(max(mag_frame[b], 1e-12)))
        gamma = float(np.log(max(mag_frame[b + 1], 1e-12)))

        denom = alpha - 2.0 * beta + gamma
        if abs(denom) > 1e-12:
            delta = float(np.clip(0.5 * (alpha - gamma) / denom, -0.5, 0.5))
        else:
            delta = 0.0

        true_freq = (b + delta) * (sr / n_fft)
        true_mag = float(np.exp(beta - 0.25 * (alpha - gamma) * delta))

        freqs_out.append(true_freq)
        mags_out.append(true_mag)

        s_lo = max(min_bin, b - suppress_hw)
        s_hi = min(max_bin + 1, b + suppress_hw + 1)
        work[s_lo:s_hi] = 0.0

    return np.asarray(freqs_out, dtype=np.float32), np.asarray(mags_out, dtype=np.float32)


def _track_partials_hungarian(
    frame_peaks: list[tuple[np.ndarray, np.ndarray]],
    voices: int,
) -> tuple[np.ndarray, np.ndarray, float]:
    """Global minimum-cost Hungarian assignment of peaks into persistent voice slots."""
    n_frames = len(frame_peaks)
    slot_freqs = np.zeros((n_frames, voices), dtype=np.float32)
    slot_mags = np.zeros((n_frames, voices), dtype=np.float32)

    prev_freq = np.zeros(voices, dtype=np.float32)
    prev_mag = np.zeros(voices, dtype=np.float32)
    idle_age = np.full(voices, 1000, dtype=np.int32)

    continued = 0
    total_active_prev = 0
    BIG = 1e6

    for fi in range(n_frames):
        freqs, mags = frame_peaks[fi]
        n_p = freqs.size
        used_peak = np.zeros(n_p, dtype=bool)
        used_slot = np.zeros(voices, dtype=bool)

        active_slots = np.nonzero(prev_mag > 0.0)[0]
        total_active_prev += active_slots.size

        if active_slots.size > 0 and n_p > 0:
            sf = prev_freq[active_slots][:, None]
            pf = freqs[None, :]
            rel_diff = np.abs(pf - sf) / np.maximum(sf, 1.0)
            cost = np.where(rel_diff <= CONTINUE_FREQ_RATIO, rel_diff, BIG)

            valid_rows = np.any(cost < BIG, axis=1)
            valid_cols = np.any(cost < BIG, axis=0)
            vr_idx = np.nonzero(valid_rows)[0]
            vc_idx = np.nonzero(valid_cols)[0]

            if vr_idx.size > 0 and vc_idx.size > 0:
                sub_cost = cost[np.ix_(vr_idx, vc_idx)]
                r_ind, c_ind = linear_sum_assignment(sub_cost)
                for ri, ci in zip(r_ind, c_ind):
                    if sub_cost[ri, ci] < BIG:
                        s = int(active_slots[vr_idx[ri]])
                        p = int(vc_idx[ci])
                        used_slot[s] = True
                        used_peak[p] = True
                        slot_freqs[fi, s] = freqs[p]
                        slot_mags[fi, s] = mags[p]
                        idle_age[s] = 0
                        continued += 1

        free_slots = np.nonzero(~used_slot)[0]
        if free_slots.size > 0 and n_p > 0:
            free_order = free_slots[np.argsort(-idle_age[free_slots])]
            free_idx = 0
            for p in range(n_p):
                if used_peak[p]:
                    continue
                if free_idx >= free_order.size:
                    break
                s = int(free_order[free_idx])
                free_idx += 1
                used_slot[s] = True
                slot_freqs[fi, s] = freqs[p]
                slot_mags[fi, s] = mags[p]
                idle_age[s] = 0

        idle_age[~used_slot] += 1
        prev_freq = slot_freqs[fi]
        prev_mag = slot_mags[fi]

    cont_rate = (continued / total_active_prev * 100.0) if total_active_prev > 0 else 0.0
    return slot_freqs, slot_mags, cont_rate


def encode_noise_envelopes(y_perc: np.ndarray, n_frames: int) -> tuple[np.ndarray, list[float]]:
    """Time-domain band RMS per frame per band -> sqrt-companded u8 + calibrated gain."""
    seg = y_perc[: n_frames * HOP]
    if seg.size < n_frames * HOP:
        seg = np.pad(seg, (0, n_frames * HOP - seg.size))
    frames = seg.reshape(n_frames, HOP)
    u8 = np.zeros((n_frames, NOISE_BAND_COUNT), dtype=np.uint8)
    gains: list[float] = []
    for bi, (f0, q) in enumerate(NOISE_BANDS):
        band = bandpass(y_perc, f0, q)
        bf = band[: n_frames * HOP]
        if bf.size < n_frames * HOP:
            bf = np.pad(bf, (0, n_frames * HOP - bf.size))
        col = np.sqrt(np.mean(bf.reshape(n_frames, HOP) ** 2, axis=1))
        nz = col[col > 0.0]
        ref = float(np.percentile(nz, 99.0)) if nz.size else 0.0
        if ref <= 1e-9:
            gains.append(0.0)
            continue
        gains.append(NOISE_COHERENCE_SCALE * ref / PINK_BAND_RMS[bi])   # Volume at env==1
        qv = np.clip(np.rint(255.0 * np.sqrt(np.clip(col / ref, 0.0, 1.0))), 0, 255).astype(np.uint8)
        qv[qv < NOISE_ENV_GATE_U8] = 0
        u8[:, bi] = qv
    _ = frames
    return u8, gains


def build_header(*, fps: int, voices: int, n_frames: int, gains: list[float]) -> bytes:
    head = struct.pack(
        "<4sBBHBBIIH12x",
        MAGIC, VERSION, fps, voices, NOISE_BAND_COUNT, 0x01,
        n_frames, SAMPLE_RATE, int(FREQ_SCALE),
    )
    rows = bytearray()
    for bi, (f0, q) in enumerate(NOISE_BANDS):
        rows += struct.pack("<HHf", int(round(f0)), int(round(q * 100)), float(gains[bi]))
    blob = head + bytes(rows)
    assert len(blob) == HEADER_SIZE, len(blob)
    return blob


def convert_v3(
    input_path: Path,
    output_path: Path,
    *,
    voices: int = 192,
    fps: int = FPS,
    sample_rate: int = SAMPLE_RATE,
) -> dict[str, float | int | list[float]]:
    hop_length = max(1, round(sample_rate / fps))
    print(f"Loading {input_path} (mono, {sample_rate} Hz)...")
    y, sr = librosa.load(str(input_path), sr=sample_rate, mono=True)

    print("Running HPSS (margin=1.0)...")
    y_harm, y_perc = librosa.effects.hpss(y, margin=(1.0, 1.0))

    print("Running 3-window multi-resolution STFTs...")
    mr_data = []
    n_frames = 0
    for lo_hz, hi_hz, n_fft, win_len, min_sp_hz in MR_BANDS:
        win = np.hanning(win_len)
        amp_scale = 2.0 / float(np.sum(win))
        mag = np.abs(
            librosa.stft(y_harm, n_fft=n_fft, win_length=win_len, hop_length=hop_length, window="hann")
        ) * amp_scale
        n_frames = mag.shape[1] if n_frames == 0 else min(n_frames, mag.shape[1])
        mr_data.append((mag, lo_hz, hi_hz, n_fft, win_len, min_sp_hz))

    print(f"Extracting peaks (top {voices}/frame) + {NOISE_BAND_COUNT} band noise envelopes...")
    frame_peaks: list[tuple[np.ndarray, np.ndarray]] = []
    for fi in range(n_frames):
        f_parts, m_parts = [], []
        for mag, lo_hz, hi_hz, n_fft, win_len, min_sp_hz in mr_data:
            pf, pm = _extract_clean_peaks_band(
                mag[:, fi], sr=sr, n_fft=n_fft, win_len=win_len,
                lo_hz=lo_hz, hi_hz=hi_hz, min_spacing_hz=min_sp_hz, max_peaks=voices,
            )
            if pf.size > 0:
                f_parts.append(pf)
                m_parts.append(pm)
        if f_parts:
            all_f = np.concatenate(f_parts)
            all_m = np.concatenate(m_parts)
            if all_m.size > voices:
                top_idx = np.argsort(-all_m)[:voices]
                all_f = all_f[top_idx]
                all_m = all_m[top_idx]
            frame_peaks.append((all_f, all_m))
        else:
            frame_peaks.append((np.empty(0, dtype=np.float32), np.empty(0, dtype=np.float32)))

    print(f"Tracking partials (Hungarian, {voices} persistent slots)...")
    slot_freqs, slot_mags, cont_rate = _track_partials_hungarian(frame_peaks, voices)
    print(f"Hungarian continuity: {cont_rate:.1f}%")

    active_mags = slot_mags[slot_mags > 0.0]
    norm_ref = float(np.percentile(active_mags, 99.6)) if active_mags.size > 0 else 1.0
    lin = np.clip(slot_mags / max(norm_ref, 1e-12), 0.0, 1.0)
    top_amps = np.clip(np.rint(np.sqrt(lin) * 255.0), 0, 255).astype(np.uint8)
    top_amps[top_amps < 6] = 0

    noise_u8, gains = encode_noise_envelopes(y_perc, n_frames)

    freq_q = np.clip(np.rint(slot_freqs * FREQ_SCALE), 0, 65535).astype(np.uint16)
    freq_q[top_amps == 0] = 0

    output_path.parent.mkdir(parents=True, exist_ok=True)
    voice_packer = struct.Struct("<HB")
    noise_packer = struct.Struct(f"<{NOISE_BAND_COUNT}B")
    stride = voices * BYTES_PER_VOICE + NOISE_BAND_COUNT
    header = build_header(fps=fps, voices=voices, n_frames=n_frames, gains=gains)

    packed = bytearray(len(header) + n_frames * stride)
    packed[0:len(header)] = header
    offset = len(header)
    for fi in range(n_frames):
        fr = freq_q[fi]
        ar = top_amps[fi]
        for v in range(voices):
            voice_packer.pack_into(packed, offset, int(fr[v]), int(ar[v]))
            offset += BYTES_PER_VOICE
        noise_packer.pack_into(packed, offset, *(int(x) for x in noise_u8[fi]))
        offset += NOISE_BAND_COUNT

    output_path.write_bytes(packed)
    return {
        "frames": n_frames,
        "voices": voices,
        "bytes": len(packed),
        "stride": stride,
        "continuity_pct": round(cont_rate, 1),
        "noise_gain_min": round(min(gains), 3),
        "noise_gain_max": round(max(gains), 3),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="MR-SMS v3 converter (self-describing .bin)")
    ap.add_argument("input", type=Path)
    ap.add_argument("-o", "--output", type=Path, required=True)
    ap.add_argument("--voices", type=int, default=192)
    args = ap.parse_args()
    stats = convert_v3(args.input, args.output, voices=args.voices)
    print(f"Wrote {args.output}: {stats}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
