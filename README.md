# roblox-additive-audio-v3

Fixed version of `twepro823-beep/roblox-additive-audio` (MR-SMS additive-synthesis audio
player). The original plays silent / quiet / without drums for six measurable reasons —
see [`docs/PATCH-NOTES.md`](docs/PATCH-NOTES.md) for the evidence and before/after numbers.

Short version of what changed:

- **self-describing `.bin`** — 160-byte `MRSA` header (fps, voices, noise bands, gains)
  so converter and player can never desync (the original defaulted to 128 voices while
  the player hardcoded 192).
- **audible noise/percussion bus** — gains calibrated to the real percussive RMS; the
  original bus was ~76 dB below the sine bank.
- **no more silent startup** — server connects its RemoteEvent handlers *before* the
  7.7 MB HTTP fetch; client retries `hello` until `init` arrives.
- **no more gaps** — 0.5 s chunks pulled on demand with a 2 s lookahead instead of a
  7.7 MB blast of RemoteEvents.
- **full-scale assets** — `audio/sine440.wav` (peak 0.90) and `audio/warm_texture.wav`
  (seamless FFT pink noise, rms 0.2243), plus runtime calibration of whatever you upload.
- **no zipper clicks** — exponential smoothing at the original rates instead of the
  `dt*65` clamp that hit 1.0 at 60 fps.

## Files

| path | Roblox location |
|---|---|
| `ReplicatedStorage/AdditiveSynth.luau` | `ReplicatedStorage` → ModuleScript `AdditiveSynth` |
| `ServerScriptService/AudioServer.server.luau` | `ServerScriptService` → Script `AudioServer` |
| `StarterPlayerScripts/AudioClient.client.luau` | `StarterPlayerScripts` → LocalScript `AudioClient` |

`audio/mthw.bin` is the re-converted reference track, served over raw GitHub by
`AudioServer` (`AUDIO_URL`).

## Install (5 minutes)

1. **Upload the two waveform assets.** Creator Dashboard → **Audio** → Upload
   `audio/sine440.wav` and `audio/warm_texture.wav`. Copy each asset's ID
   (the number in `rbxassetid://<id>`).
2. **Paste the two IDs** into `ReplicatedStorage/AdditiveSynth.luau`:
   ```lua
   local SINE_ASSET = "rbxassetid://<sine id>"
   local NOISE_ASSET = "rbxassetid://<pink noise id>"
   ```
   (that is the only edit needed — the client reads the same constants).
   You can also just commit them to this repo and pull them into Studio with Rojo.
3. **Put the three scripts into your place** at the locations in the table above.
4. **Enable HTTP**: Home → Game Settings → Security → **Allow HTTP Requests** = on.
5. **Play** (Studio Play Solo or live). The stream starts ~2 s after the server finishes
   downloading `mthw.bin`; sound plays through the client's `AudioDeviceOutput`.

If you see the console warning `[AdditiveSynth] asset IDs are still placeholders`,
step 2 was skipped or the ID string is wrong.

## Perfect mode — play the original file, not a model of it

Roblox has no API that feeds PCM to the mixer; the only bit-faithful path is playing an
uploaded audio asset. Roblox accepts audio assets under **7 minutes / 20 MB**
(`all life long with kid.mp3` is 4:22, 6.3 MB).

1. Creator Dashboard → **Audio** → Upload the original `.mp3` (or `.ogg`).
2. Put its ID into `ReplicatedStorage/AdditiveSynth.luau`:
   ```lua
   local SONG_ASSET = "rbxassetid://<song asset id>"
   ```
3. Play. `AudioClient` plays the asset directly (one `AudioPlayer` → `AudioDeviceOutput`,
   no synth, no EQ/comp/limiter) and `AudioServer` skips the stream download.
   Set `SONG_ASSET = ""` to fall back to the additive synth.

Note: Roblox auto-moderates audio uploads; a commercial track can be rejected as
copyrighted. That risk is the only reason the synth path exists.

## Converting your own tracks

```bash
pip install librosa numpy scipy soundfile
python converter/mp3_to_rblx.py your_song.mp3 -o audio/your_song.bin   # --voices 192 default
```

Push `audio/your_song.bin` to the repo (or any host reachable by `HttpService:GetAsync`)
and set `AUDIO_URL` in `AudioServer.server.luau` to its raw URL. The bin carries its own
format, so you can convert with `--voices 128` for lighter streams and it still plays
correctly.

## Regenerate / evaluate assets

```bash
python converter/make_assets.py --outdir audio
python converter/eval_v3.py --mp3 mthw.mp3 --new audio/mthw.bin --old old_mthw.bin \
    --new-pink audio/warm_texture.wav --old-pink old_warm_texture.wav
```

## Limits

- Top of the synthesised band is 8.8 kHz (`AudioPlayer.PlaybackSpeed` max 20 × 440 Hz
  sine). Fine for bass-heavy tracks; for bright material add a 4th band on a higher
  base oscillator or rely on the noise bus up to 9.4 kHz.
- Roblox audio assets uploaded by another account (including the original repo's IDs)
  are not usable in your experience — you must upload your own.
