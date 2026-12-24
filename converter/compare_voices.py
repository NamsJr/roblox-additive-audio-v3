#!/usr/bin/env python3
"""Compare two v3 streams (e.g. 192 vs 320 voices) against the source MP3.

Reuses eval_v3's header decoder and the same pre-master synthesis model.
Usage: python compare_voices.py --mp3 song.mp3 --pink audio/warm_texture.wav bin192.bin bin320.bin ...
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import librosa
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import eval_v3 as E  # noqa: E402

SECTIONS = [("intro", 600, 300), ("verse", 3600, 300), ("chorus", 7200, 300), ("outro", 13500, 300)]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mp3", type=Path, required=True)
    ap.add_argument("--pink", type=Path, required=True)
    ap.add_argument("bins", type=Path, nargs="+")
    args = ap.parse_args()

    pink, _ = librosa.load(str(args.pink), sr=E.SR, mono=True)
    yref, _ = librosa.load(str(args.mp3), sr=E.SR, mono=True)
    streams = [(p.name, E.decode_v3(p)) for p in args.bins]

    print(f"{'stream':28s} {'voices':>6s} {'section':8s} {'melCorr':>8s} {'melLSD':>8s} {'rms dBFS':>9s}")
    for name, st in streams:
        for label, sf, nf in SECTIONS:
            if sf + nf > st["nframes"]:
                continue
            _, ymix, _ = E.synth_section(st, sf, nf, pink, E.NEW_SINE_PEAK, 1.0)
            a, b = sf * E.HOP, (sf + nf) * E.HOP
            yr = librosa.resample(yref[a:b], orig_sr=E.SR, target_sr=E.EVAL_SR)
            ym = librosa.resample(ymix, orig_sr=E.SR, target_sr=E.EVAL_SR)
            mr = np.log(librosa.feature.melspectrogram(y=yr, sr=E.EVAL_SR, n_mels=64) + 1e-7).ravel()
            mm = np.log(librosa.feature.melspectrogram(y=ym, sr=E.EVAL_SR, n_mels=64) + 1e-7).ravel()
            corr = float(np.corrcoef(mr, mm)[0, 1])
            lsd = float(np.sqrt(np.mean((mr - mm) ** 2)))
            rms = float(np.sqrt(np.mean(ymix ** 2)))
            print(f"{name:28s} {st['voices']:6d} {label:8s} {corr:8.4f} {lsd:8.4f} {20*np.log10(rms+1e-12):9.1f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
