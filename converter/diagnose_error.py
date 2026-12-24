#!/usr/bin/env python3
"""Where does the synth-vs-source mel error actually live?

For one v3 stream and one section: prints melLSD overall, the same after an optimal
static per-mel-bin gain (what a master-EQ fit of the long-term tilt would recover), and
the signed bias per mel band group so you can see which octaves are wrong.

Usage: python diagnose_error.py --mp3 song.mp3 --bin audio/x.bin --pink audio/warm_texture.wav
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import librosa
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import eval_v3 as E  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mp3", type=Path, required=True)
    ap.add_argument("--bin", type=Path, required=True)
    ap.add_argument("--pink", type=Path, required=True)
    ap.add_argument("--section", default="chorus")
    args = ap.parse_args()

    secs = {n: (sf, nf) for n, sf, nf in E.SECTIONS}
    sf, nf = secs[args.section]
    st = E.decode_v3(args.bin)
    pink, _ = librosa.load(str(args.pink), sr=E.SR, mono=True)
    yref, _ = librosa.load(str(args.mp3), sr=E.SR, mono=True)
    _, ymix, ynz = E.synth_section(st, sf, nf, pink, E.NEW_SINE_PEAK, 1.0)
    a, b = sf * E.HOP, (sf + nf) * E.HOP
    yr = librosa.resample(yref[a:b], orig_sr=E.SR, target_sr=E.EVAL_SR)
    ym = librosa.resample(ymix, orig_sr=E.SR, target_sr=E.EVAL_SR)

    R = librosa.feature.melspectrogram(y=yr, sr=E.EVAL_SR, n_mels=64)
    M = librosa.feature.melspectrogram(y=ym, sr=E.EVAL_SR, n_mels=64)
    lr, lm = np.log(R + 1e-7), np.log(M + 1e-7)

    lsd = float(np.sqrt(np.mean((lr - lm) ** 2)))
    diff = lr - lm
    # optimal static per-bin offset (mean over time)
    off = diff.mean(axis=1, keepdims=True)
    lsd_eq = float(np.sqrt(np.mean((diff - off) ** 2)))
    # same, but only for the bins below 8 kHz (where the synth can actually reach)
    mel_f = librosa.mel_frequencies(n_mels=64, fmin=0, fmax=E.EVAL_SR / 2)
    low = mel_f <= 8000
    lsd_low = float(np.sqrt(np.mean(diff[low] ** 2)))
    lsd_low_eq = float(np.sqrt(np.mean((diff[low] - diff[low].mean(axis=1, keepdims=True)) ** 2)))

    print(f"section={args.section}  melLSD={lsd:.3f}  after static EQ={lsd_eq:.3f}")
    print(f"  bins <=8 kHz only: melLSD={lsd_low:.3f}  after static EQ={lsd_low_eq:.3f}")
    hf_share = float(R[~low].sum() / R.sum())
    print(f"  ref energy share above 8 kHz: {hf_share*100:.2f}%")
    print("  group (mel bins)    signed mean dB (ref-synth)   rms diff")
    for g in range(8):
        sl = slice(g * 8, (g + 1) * 8)
        d = diff[sl]
        print(f"  {g*8:2d}-{(g+1)*8-1:2d}  ({mel_f[g*8]:5.0f}-{mel_f[min((g+1)*8-1,63)]:5.0f} Hz)"
              f"   {np.mean(d)*8.686:8.2f} dB          {np.sqrt(np.mean(d**2)):6.2f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
