# MR-SMS v3 — "fully hearable audio" patch

Drop-in replacement for the four runtime files + two converter scripts in
`twepro823-beep/roblox-additive-audio`. Everything below was measured on the repo's own
`mthw.mp3` / `mthw.bin`, not guessed.

## Why the repo plays silent, quiet, or gapped

| # | Fault | Evidence | Effect |
|---|-------|----------|--------|
| 1 | Server connects `remote.OnServerEvent` **after** `HttpService:GetAsync` of the 7.7 MB `.bin` | `AudioServer.server.luau`: `loadAudio(AUDIO_URL)` runs before the listener connect, and `PlayerAdded` is wired after it too | Client's one-shot `FireServer("ready")` lands while nobody is listening (always in Studio Play Solo, often live) → **total silence**. Players already in the place never get `init`. |
| 2 | Converter default `--voices 128` (stride 400) vs synth hardcoded `VOICES = 192` / `FRAME_BYTES = 592` | `mp3_to_rblx.py` `--voices` default 128; `AdditiveSynth.luau` constants 192/592; `.bin` has no header | Converting per the README produces a stream the player reads at the wrong stride → **garbled / noise**. `mthw.bin` in the data repo is 192 voices (7,742,768 = 13,079 × 592), so only that one file was ever usable. |
| 3 | Noise/percussion bank is **~76 dB below** the sine bank | Calibrated against the shipped `warm_texture.wav` (rms 0.1655) through the same RBJ bandpasses: bank output rms median 0.0001 vs sine bank 0.335 | All drums/transients — 11.5% of the track's energy, `y_perc` rms 0.141 — are **inaudible**. `eval_audio.py`: MixCorr == SinCorr to 4 digits (noise adds nothing). |
| 4 | Shipped `sine440.wav` is peak **0.125** (~−18 dBFS) while `AdditiveSynth` treats the asset as unit-amplitude | Measured: sine rms 0.0884, peak 0.125 | Whole output **~18 dB quiet** before the master chain. Also both assets are repo-author IDs (`rbxassetid://125290196063877`, `…105789790269299`) — private audio you cannot load. |
| 5 | Server blast-sends every 600-frame (355 KB) chunk with `SEND_WAIT = 0.05` | ~22 RemoteEvents, 7.7 MB in ~1.1 s; natural rate is 35.5 KB/s | Network queue saturation, late joiners never catch up → **gaps / drop-outs**. |
| 6 | Attack alpha `math.clamp(dt * 65, 0, 1)` at 60 fps is `1.08 → 1.0` | `orig_synth.luau:403` | Instant volume jumps every frame → **clicks / zipper noise** in the additive bank. |
| 7 | `AudioPlayer.AssetId` (deprecated), `Play()` before `IsReady`, `findChunk` linear scan, 2×192 property writes per Heartbeat | Docs: `AssetId` deprecated → `Asset` | Wasted writes, occasional unstarted players. |

## What this patch does

- **`converter/mp3_to_rblx.py`** — v3 stream with a 160-byte header (`MRSA`, version,
  fps, voices, noise bands, frame count, sample rate, freq scale, and the 16
  `{freq, Q, gain}` noise rows). Default `--voices 192`. The player reads its format
  from the file, so a 128-voice stream is simply *played correctly as 128 voices*.
  Noise envelopes are time-domain bandpass RMS per frame, sqrt-companded, with gains
  calibrated so the noise bank's output rms equals the source's percussive rms
  (including a ×0.7071 coherence correction because all 16 band players loop the same
  pink asset in phase).
- **`converter/make_assets.py`** — regenerates both loop assets at peak 0.90, exactly
  periodic (integer cycles → seamless looping): `sine440.wav` (rms 0.6364) and
  `warm_texture.wav` (rms 0.2243, −3 dB/oct FFT synthesis). Upload these to your own
  Creator Dashboard → Audio, then put their IDs in the two `rbxassetid://` constants.
- **`ReplicatedStorage/AdditiveSynth.luau`** — parses the header; builds exactly the
  number of voice/noise players the stream needs; `AudioPlayer.Asset`; exponential
  smoothing `1 - exp(-dt/τ)` with τ = 1/original-rate (keeps the intended feel, removes
  the 60 fps clamp); O(1) chunk lookup; property writes only when the value actually
  changed; runtime calibration of the two assets via `AudioPlayer:GetWaveformAsync` so a
  quiet asset is auto-compensated (`sineGain = 1/peak`, `noiseGainScale = 0.2243/rms`);
  re-`Play()` any player that is `IsReady` but not playing.
- **`ServerScriptService/AudioServer.server.luau`** — handlers connected *before* the
  fetch; `PlayerAdded`/`PlayerRemoving` wired synchronously; chunks split at source
  (0.5 s = ~17.8 KB each) and sent on request; per-player retry cooldown; clients get
  `init` as soon as the stream lands, including players already in the place.
- **`StarterPlayerScripts/AudioClient.client.luau`** — retries `hello` every 0.5 s until
  `init`; pulls chunks with a 2 s lookahead, re-requests anything missing after 0.6 s;
  `init` carries `startTime` so late joiners lock onto the server clock.

## Measured before/after (`converter/eval_v3.py`, pre-master synthesis only)

```
section          melCorr   melLSD  rms dBFS  ref rms  noise rms  ref perc
BEFORE   intro      0.9308   3.9226     -27.1    -11.5     0.0009    0.0679
BEFORE   verse      0.8325   4.9105     -26.6     -7.2     0.0016    0.1434
BEFORE   chorus     0.9115   5.3542     -28.3     -6.3     0.0015    0.1635
BEFORE   outro      0.9108   4.7106     -26.7     -7.7     0.0013    0.1283
AFTER    intro      0.9486   1.6404      -9.3    -11.5     0.0794    0.0679
AFTER    verse      0.9140   1.4207      -8.6     -7.2     0.1432    0.1434
AFTER    chorus     0.9297   1.2485      -9.2     -6.3     0.1786    0.1635
AFTER    outro      0.9498   1.3242      -8.7     -7.7     0.1168    0.1283
```

`noise rms` now tracks `ref perc` in every section (0.1432 vs 0.1434 in the verse,
0.1786 vs 0.1635 in the chorus — the shipped bin's header gains are 1.73..3.39).
LSD drops from ~4.7 to ~1.4, melCorr rises in every section, and pre-master output
sits at −9 dBFS where the reference sits at −6..−8 (the repo's master compressor +
makeup + limiter carries it the rest of the way).

Reproduce:
`python converter/eval_v3.py --mp3 mthw.mp3 --new audio/mthw.bin --old mthw.bin --new-pink audio/warm_texture.wav --old-pink warm_texture.wav`

## Install

1. `python converter/make_assets.py --outdir audio`
2. Upload `audio/sine440.wav` and `audio/warm_texture.wav` to your Creator Dashboard
   (Audio → Upload), copy the two asset IDs into `SINE_ID` / `NOISE_ID` in
   `AudioClient.client.luau` and `SINE_ASSET` / `NOISE_ASSET` in `AdditiveSynth.luau`.
3. `python converter/mp3_to_rblx.py your.mp3 -o audio/your.bin` (default 192 voices;
   keep the file under 1 GB and host it where `HttpService:GetAsync` can reach it).
4. Put `AudioServer.server.luau` in `ServerScriptService`, `AdditiveSynth.luau` in
   `ReplicatedStorage`, `AudioClient.client.luau` in `StarterPlayerScripts`, set
   `AUDIO_URL` in the server script, enable **Allow HTTP Requests** (Game Settings →
   Security).
5. Do not change `--voices` per-track unless you want fewer voices; the header carries it.
