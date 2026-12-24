#!/usr/bin/env python3
"""Generate the two small looping waveform assets the synth needs.

Why: the repo's original audio/sine440.wav is written at peak 0.125 (-18 dBFS) while
AdditiveSynth computes voice volumes as if the asset were a unit-amplitude sine, so the
whole mix played ~18 dB too quiet. This writes both WAVs at a known, full-scale-safe
level (peak 0.90) and both loop seamlessly (exact periodic synthesis, integer cycles).

Outputs (upload BOTH to your own Creator Dashboard -> Audio):
  sine440.wav    1.000 s, 44.1 kHz, mono 16-bit, 440 cycles (exactly seamless)
  warm_texture.wav 1.000 s, 44.1 kHz, mono 16-bit, -3 dB/oct, FFT-synthesised periodic
                 (exactly seamless: every bin is an integer number of cycles)

Usage: python make_assets.py --outdir audio
"""
from __future__ import annotations

import argparse
import wave
from pathlib import Path

import numpy as np

SR = 44100
PEAK = 0.90
FREQ = 440.0
SEED = 20261223


def write_wav(path: Path, x: np.ndarray) -> None:
    pcm = np.clip(np.rint(x * 32767.0), -32768, 32767).astype("<i2")
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())


def make_sine() -> np.ndarray:
    n = np.arange(SR, dtype=np.float64)
    # 440 cycles over exactly 44100 samples -> phase at n=44100 == phase at n=0
    return PEAK * np.sin(2.0 * np.pi * FREQ * n / SR)


def make_pink() -> np.ndarray:
    rng = np.random.default_rng(SEED)
    freqs = np.fft.rfftfreq(SR, 1.0 / SR)            # bin k == k Hz for a 1 s buffer
    amp = np.zeros_like(freqs)
    amp[1:] = 1.0 / np.sqrt(freqs[1:])               # pink: power ~ 1/f  -> amplitude ~ 1/sqrt(f)
    phase = rng.uniform(0.0, 2.0 * np.pi, freqs.size)
    x = np.fft.irfft(amp * np.exp(1j * phase), n=SR)
    x -= x.mean()
    x *= PEAK / np.max(np.abs(x))
    return x


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--outdir", type=Path, default=Path("audio"))
    args = ap.parse_args()
    args.outdir.mkdir(parents=True, exist_ok=True)

    sine = make_sine()
    pink = make_pink()
    write_wav(args.outdir / "sine440.wav", sine)
    write_wav(args.outdir / "warm_texture.wav", pink)

    for name, x in (("sine440.wav", sine), ("warm_texture.wav", pink)):
        print(f"{name}: frames={x.size} peak={np.max(np.abs(x)):.4f} rms={np.sqrt(np.mean(x*x)):.4f} "
              f"seam_jump={abs(x[0]-x[-1]):.6f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
