#!/usr/bin/env python3
"""Objective before/after check for the fixed stream, simulating what the player actually outputs.

before = repo's mthw.bin (160-byte-less v2) + repo's AdditiveSynth constants
         (sine asset peak 0.125, noise gains 0.035..0.070, old warm_texture.wav rms 0.1655)
after  = fixed mthw.bin (v3 header) + fixed AdditiveSynth constants
         (sine asset peak 0.900, header noise gains, new warm_texture.wav rms 0.2243)

The master chain (EQ / Compressor / Limiter) is not modelled; numbers are pre-master.
"""
from __future__ import annotations

import argparse
import struct
from pathlib import Path

import librosa
import numpy as np
import scipy.signal as sig

SR = 44100
EVAL_SR = 22050
FPS = 60
HOP = SR // FPS
HEADER_SIZE = 160
OLD_FRAME_BYTES = 592
OLD_VOICES = 192
OLD_NOISE_GAINS = [0.045, 0.045, 0.040, 0.035, 0.035, 0.035, 0.035, 0.040,
                   0.045, 0.050, 0.055, 0.060, 0.065, 0.070, 0.070, 0.065]
OLD_SINE_PEAK = 0.125
OLD_PINK_RMS = 0.1654576
NEW_SINE_PEAK = 0.900
NEW_PINK_RMS = 0.2243
SECTIONS = [("intro", 1200, 300), ("verse", 3600, 300), ("chorus", 6000, 300), ("outro", 10200, 300)]
BANDS = [(145, 2.8), (207, 2.8), (291, 2.8), (407, 2.8), (567, 2.8), (789, 2.8),
         (1091, 3.0), (1497, 3.0), (2028, 3.0), (2699, 3.2), (3543, 3.2), (4589, 3.2),
         (5791, 3.4), (7070, 3.4), (8305, 3.4), (9434, 3.2)]


def bandpass(x, f0, q, sr=SR):
    w0 = 2.0 * np.pi * f0 / sr
    al = np.sin(w0) / (2.0 * q)
    b = np.array([al, 0.0, -al]) / (1.0 + al)
    a = np.array([1.0, -2.0 * np.cos(w0) / (1.0 + al), (1.0 - al) / (1.0 + al)])
    return sig.lfilter(b, a, x)


def decode_v3(path: Path):
    raw = path.read_bytes()
    magic, ver, fps, voices, nbands, flags, nframes, sr, fscale = struct.unpack_from("<4sBBHBBIIH", raw, 0)
    assert magic == b"MRSA" and ver == 3, (magic, ver)
    bands, gains = [], []
    for bi in range(nbands):
        f0, q100, g = struct.unpack_from("<HHf", raw, 32 + bi * 8)
        bands.append((f0, q100 / 100.0))
        gains.append(g)
    stride = voices * 3 + nbands
    assert len(raw) == HEADER_SIZE + nframes * stride, (len(raw), HEADER_SIZE + nframes * stride)
    body = np.frombuffer(raw, dtype=np.uint8, offset=HEADER_SIZE).reshape(nframes, stride)
    v = body[:, : voices * 3].reshape(nframes, voices, 3)
    freq_q = (v[:, :, 0].astype(np.uint16) | (v[:, :, 1].astype(np.uint16) << 8)) * (1.0 / fscale)
    amp = (v[:, :, 2] / 255.0) ** 2
    freq_q[v[:, :, 2] == 0] = 0.0
    noise = body[:, voices * 3:] / 255.0
    return {"fps": fps, "voices": voices, "nbands": nbands, "nframes": nframes,
            "bands": bands, "gains": gains, "freq": freq_q.astype(np.float32),
            "amp": amp.astype(np.float32), "noise": (noise ** 2).astype(np.float32)}


def decode_v2_192(path: Path):
    raw = Path(path).read_bytes()
    nframes = len(raw) // OLD_FRAME_BYTES
    body = np.frombuffer(raw, dtype=np.uint8, count=nframes * OLD_FRAME_BYTES).reshape(nframes, OLD_FRAME_BYTES)
    v = body[:, : OLD_VOICES * 3].reshape(nframes, OLD_VOICES, 3)
    freq = ((v[:, :, 0].astype(np.uint16) | (v[:, :, 1].astype(np.uint16) << 8)) * 0.25).astype(np.float32)
    amp = ((v[:, :, 2] / 255.0) ** 2).astype(np.float32)
    freq[v[:, :, 2] == 0] = 0.0
    nz = body[:, OLD_VOICES * 3:]
    env = np.where(nz < 28, 0.0, ((nz.astype(np.float64) - 28.0) / (255.0 - 28.0)) ** 2).astype(np.float32)
    return {"fps": 60, "voices": OLD_VOICES, "nbands": 16, "nframes": nframes, "bands": BANDS,
            "gains": OLD_NOISE_GAINS, "freq": freq, "amp": amp, "noise": env, "old_encoding": True}


def synth_section(stream, sf, nf, pink, sine_peak, noise_scale=1.0):
    n = nf * HOP
    y = np.zeros(n, dtype=np.float64)
    phases = np.zeros(stream["voices"], dtype=np.float64)
    t = np.arange(HOP, dtype=np.float64)
    gains = np.asarray(stream["gains"], dtype=np.float64)
    bands = stream["bands"]
    noise_src = np.tile(pink, int(np.ceil(n / len(pink))) + 1)[:n]
    noise_out = np.zeros(n, dtype=np.float64)
    nz_rms_by_band = []

    for k in range(nf):
        fi = sf + k
        f = stream["freq"][fi]
        a = stream["amp"][fi]
        sum_a = float(a.sum())
        rms_a = float(np.sqrt((a * a).sum()))
        scale = 0.0
        if sum_a > 0:
            scale = min(0.82, 2.05 / sum_a, 0.60 / rms_a)
        g = a * scale
        block = np.zeros(HOP, dtype=np.float64)
        inc = 2.0 * np.pi * f / SR
        active = g > 0.0
        if active.any():
            # phase-continuous per-voice sine (same as looping AudioPlayer at fixed PlaybackSpeed)
            block = (g[active, None] * np.sin(phases[active, None] + inc[active, None] * t[None, :])).sum(axis=0)
            phases[active] = (phases[active] + inc[active] * HOP) % (2.0 * np.pi)
        y[k * HOP:(k + 1) * HOP] = block * sine_peak

    for bi, (f0, q) in enumerate(bands):
        band = bandpass(noise_src, f0, q)
        env = np.repeat(stream["noise"][sf:sf + nf, bi].astype(np.float64), HOP)[:n]
        noise_out += band * env * gains[bi] * noise_scale
        nz_rms_by_band.append(float(np.sqrt(np.mean(band * band))))
    # noise_scale maps the asset's real rms onto the calibration rms
    return y, y + noise_out, noise_out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mp3", type=Path, required=True)
    ap.add_argument("--new", type=Path, required=True)
    ap.add_argument("--old", type=Path, required=True)
    ap.add_argument("--new-pink", type=Path, required=True)
    ap.add_argument("--old-pink", type=Path, required=True)
    args = ap.parse_args()

    new = decode_v3(args.new)
    old = decode_v2_192(args.old)
    pink_new, _ = librosa.load(str(args.new_pink), sr=SR, mono=True)
    pink_old, _ = librosa.load(str(args.old_pink), sr=SR, mono=True)
    ref_full, _ = librosa.load(str(args.mp3), sr=SR, mono=True)
    ref = librosa.resample(ref_full, orig_sr=SR, target_sr=EVAL_SR)
    yh, yp = librosa.effects.hpss(ref_full, margin=(1.0, 1.0))

    print(f"new stream: {new['nframes']} frames, {new['voices']} voices, {new['nbands']} bands, gains {min(new['gains']):.2f}..{max(new['gains']):.2f}")
    print(f"old stream: {old['nframes']} frames, {old['voices']} voices")
    print(f"{'section':8s} {'':>6s} {'melCorr':>8s} {'melLSD':>8s} {'rms dBFS':>9s} {'ref rms':>8s} {'noise rms':>10s} {'ref perc':>9s}")

    for label, stream, pink, speak, nscale in (
        ("BEFORE", old, pink_old, OLD_SINE_PEAK, 1.0),
        ("AFTER", new, pink_new, NEW_SINE_PEAK, 1.0),
    ):
        for name, sf, nf in SECTIONS:
            if sf + nf > stream["nframes"]:
                continue
            ysin, ymix, ynz = synth_section(stream, sf, nf, pink, speak, nscale)
            a = sf * HOP
            b = (sf + nf) * HOP
            yref = ref_full[a:b]
            yr_22 = librosa.resample(yref, orig_sr=SR, target_sr=EVAL_SR)
            ym_22 = librosa.resample(ymix, orig_sr=SR, target_sr=EVAL_SR)
            mr = np.log(librosa.feature.melspectrogram(y=yr_22, sr=EVAL_SR, n_mels=64) + 1e-7).ravel()
            mm = np.log(librosa.feature.melspectrogram(y=ym_22, sr=EVAL_SR, n_mels=64) + 1e-7).ravel()
            corr = float(np.corrcoef(mr, mm)[0, 1])
            lsd = float(np.sqrt(np.mean((mr - mm) ** 2)))
            rms = float(np.sqrt(np.mean(ymix ** 2)))
            rrms = float(np.sqrt(np.mean(yref ** 2)))
            nrms = float(np.sqrt(np.mean(ynz ** 2)))
            prms = float(np.sqrt(np.mean(yp[a:b] ** 2)))
            print(f"{label:8s} {name:8s} {corr:8.4f} {lsd:8.4f} {20*np.log10(rms+1e-12):9.1f} {20*np.log10(rrms+1e-12):8.1f} {nrms:10.4f} {prms:9.4f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
