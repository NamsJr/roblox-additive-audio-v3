--@mthw
--!strict
--!native

-- AdditiveSynth v3 — additive synthesis player for self-describing MR-SMS streams.
-- Fixes over the repo version:
--   * format (fps, voices, noise bands, freq scale, per-band gains) is read from the
--     160-byte stream header instead of hardcoded constants -> cannot desync from the converter.
--   * sine/noise assets are calibrated at runtime from the real asset waveform, so a quiet
--     uploaded asset (the repo's sine440.wav is peak 0.125 = -18 dBFS) no longer plays quiet.
--   * time-constant smoothing (1 - exp(-dt/tau)) instead of dt*rate clamps that hit 1.0 at
--     60 fps and turned every volume step into a click.
--   * O(1) chunk lookup, and AudioPlayer property writes are throttled to actual changes.
--   * uses AudioPlayer.Asset (AssetId is deprecated).

local RunService = game:GetService("RunService")
local SoundService = game:GetService("SoundService")

-- >>> EDIT THESE TWO LINES <<<
-- Upload audio/sine440.wav and audio/warm_texture.wav to your own Creator Dashboard
-- (Audio -> Upload), then paste the two asset IDs here. This is the ONLY place to edit.
local SINE_ASSET = "rbxassetid://126913978630173"
local NOISE_ASSET = "rbxassetid://123797978226011"

-- PERFECT MODE (optional): upload the original MP3 itself to Creator Dashboard -> Audio
-- (4:22 is under Roblox's 7-minute / 20 MB audio limit) and paste its ID here as
-- "rbxassetid://<id>". AudioClient then plays that asset directly through one AudioPlayer
-- (no synthesis, no EQ/comp/limiter) and AudioServer skips downloading the stream.
-- Leave "" to use the additive synth as before.
local SONG_ASSET = "rbxassetid://138098052909176"

-- Nominal values the converter calibrated its noise gains against (make_assets.py writes
-- sine440.wav at peak 0.90 and warm_texture.wav at rms 0.2243). Runtime calibration measures
-- the real assets and scales the buses by measured/nominal, so these are only fallbacks.
local SINE_PEAK_NOMINAL = 0.90
local PINK_RMS_NOMINAL = 0.2243

local BASE_FREQ = 440
local BASE_LOG_FREQ = math.log(BASE_FREQ)
local HEADER_BYTES = 160
local HEADER_MAGIC = "MRSA"
local HEADER_VERSION = 3
local NOISE_GATE_U8 = 6
local MAX_SPEED = 20
local MIN_SPEED = 0.05
local MAX_FADER_VOLUME = 10

-- exponential smoothing time constants, seconds. Equal to 1/rate for the repo's original
-- per-second rates (65, 38, 52, 85, 50), so the intended attack/release feel is kept while
-- the per-frame alpha stops hitting the 1.0 clamp at 60 fps.
local TAU_ATTACK = 1 / 65
local TAU_RELEASE = 1 / 38
local TAU_NOISE_ATTACK = 1 / 85
local TAU_NOISE_RELEASE = 1 / 50
local TAU_FREQ = 1 / 52

export type BandRow = { freq: number, q: number, gain: number }

export type StreamFormat = {
	fps: number,
	voices: number,
	noiseBands: number,
	frames: number,
	sampleRate: number,
	freqScale: number,
	bands: { BandRow },
}

export type SynthOptions = {
	sineAssetId: string?,
	noiseAssetId: string?,
	targetPart: BasePart?,
	masterVolume: number?,
	sineMix: number?,
	noiseMix: number?,
	calibrate: boolean?,
}

type Chunk = {
	startFrame: number,
	frameCount: number,
	data: buffer,
}

export type AdditiveSynth = {
	_folder: Folder,
	_sink: Instance,
	_wires: { Wire },
	_sineBus: AudioFader,
	_noiseBus: AudioFader,

	_voices: { AudioPlayer },
	_voiceLogFreq: { number },
	_voiceVol: { number },
	_targetLogFreq: { number },
	_targetVol: { number },
	_voiceWrittenVol: { number },
	_voiceWrittenSpeed: { number },

	_noisePlayers: { AudioPlayer },
	_noiseVol: { number },
	_noiseTargetVol: { number },
	_noiseGain: { number },
	_noiseWrittenVol: { number },

	_emitter: AudioEmitter?,
	_listener: AudioListener?,
	_output: AudioDeviceOutput?,
	_ownsListener: boolean,

	_sineAsset: string,
	_noiseAsset: string,
	_canCalibrate: boolean,
	_sineGain: number,
	_noiseGainScale: number,

	_format: StreamFormat?,
	_stride: number,
	_freqScale: number,
	_chunkFrames: number,
	_chunks: { [number]: Chunk },
	_startTime: number?,
	_totalFrames: number?,
	_fps: number,
	_masterVolume: number,
	_sineMix: number,
	_noiseMix: number,
	_playing: boolean,
	_connection: RBXScriptConnection?,
	_lastFrame: number,

	setStream: (self: AdditiveSynth, header: buffer | string, startTime: number, chunkFrames: number, totalFrames: number?) -> (),
	enqueueChunk: (self: AdditiveSynth, chunkIndex: number, startFrame: number, data: buffer) -> (),
	start: (self: AdditiveSynth) -> (),
	stop: (self: AdditiveSynth) -> (),
	silence: (self: AdditiveSynth) -> (),
	setMasterVolume: (self: AdditiveSynth, volume: number) -> (),
	setSineMix: (self: AdditiveSynth, mix: number) -> (),
	setNoiseMix: (self: AdditiveSynth, mix: number) -> (),
	destroy: (self: AdditiveSynth) -> (),
}

local AdditiveSynth = {}
AdditiveSynth.__index = AdditiveSynth

local function wire(source: Instance, target: Instance, parent: Instance): Wire
	local w = Instance.new("Wire")
	w.SourceInstance = source
	w.TargetInstance = target
	w.Parent = parent
	return w
end

local function parseHeader(buf: buffer): StreamFormat
	if buffer.len(buf) < HEADER_BYTES then
		error("AdditiveSynth: stream header truncated")
	end
	local magic = buffer.readstring(buf, 0, 4)
	if magic ~= HEADER_MAGIC then
		error("AdditiveSynth: not an MRSA stream (old v2 .bin? re-run converter/mp3_to_rblx.py)")
	end
	local version = buffer.readu8(buf, 4)
	if version ~= HEADER_VERSION then
		error("AdditiveSynth: unsupported stream version " .. tostring(version))
	end
	local fps = buffer.readu8(buf, 5)
	local voices = buffer.readu16(buf, 6)
	local noiseBands = buffer.readu8(buf, 8)
	local frames = buffer.readu32(buf, 10)
	local sampleRate = buffer.readu32(buf, 14)
	local freqScale = buffer.readu16(buf, 18)
	if voices < 1 or noiseBands < 1 or fps < 1 or freqScale < 1 then
		error("AdditiveSynth: invalid stream header values")
	end
	local bands: { BandRow } = table.create(noiseBands)
	for i = 1, noiseBands do
		local o = 32 + (i - 1) * 8
		bands[i] = {
			freq = buffer.readu16(buf, o),
			q = buffer.readu16(buf, o + 2) / 100,
			gain = buffer.readf32(buf, o + 4),
		}
	end
	return {
		fps = fps,
		voices = voices,
		noiseBands = noiseBands,
		frames = frames,
		sampleRate = sampleRate,
		freqScale = freqScale,
		bands = bands,
	}
end

local function measureAsset(player: AudioPlayer, samples: number): (number, number)
	-- returns (peak, rms) of the loaded asset, or (0, 0) if it could not be read
	for _ = 1, 200 do
		if player.IsReady then
			break
		end
		task.wait(0.05)
	end
	if not player.IsReady or player.TimeLength <= 0 then
		return 0, 0
	end
	local ok, wf = pcall(function()
		return player:GetWaveformAsync(NumberRange.new(0, player.TimeLength), samples)
	end)
	if not ok or type(wf) ~= "table" or #wf == 0 then
		return 0, 0
	end
	local peak = 0
	local sumSq = 0
	for _, v in wf do
		local a = math.abs(v)
		if a > peak then
			peak = a
		end
		sumSq += v * v
	end
	return peak, math.sqrt(sumSq / #wf)
end

function AdditiveSynth.new(options: SynthOptions?): AdditiveSynth
	local opts: SynthOptions = options or {}
	local sineAsset = opts.sineAssetId or SINE_ASSET
	local noiseAsset = opts.noiseAssetId or NOISE_ASSET
	if string.find(sineAsset, "YOUR_", 1, true) or string.find(noiseAsset, "YOUR_", 1, true) then
		warn(
			"[AdditiveSynth] asset IDs are still placeholders — upload audio/sine440.wav and "
				.. "audio/warm_texture.wav to your Creator Dashboard and set SINE_ASSET / NOISE_ASSET"
		)
	end
	local masterVolume = opts.masterVolume or 1.0
	local sineMix = opts.sineMix or 1.0
	local noiseMix = opts.noiseMix or 1.0
	local targetPart = opts.targetPart

	local folder = Instance.new("Folder")
	folder.Name = "AdditiveSynthPool"
	folder.Parent = SoundService

	local emitter: AudioEmitter? = nil
	local listener: AudioListener? = nil
	local output: AudioDeviceOutput? = nil
	local ownsListener = false
	local wires: { Wire } = {}
	local sink: Instance

	if targetPart then
		local newEmitter = Instance.new("AudioEmitter")
		newEmitter.Name = "AdditiveSynthEmitter"
		newEmitter.Parent = targetPart
		emitter = newEmitter
		sink = newEmitter

		local cam = workspace.CurrentCamera
		if cam then
			local existing = cam:FindFirstChildOfClass("AudioListener")
			if existing then
				listener = existing
			else
				local newListener = Instance.new("AudioListener")
				newListener.Name = "AdditiveSynthListener"
				newListener.Parent = cam
				listener = newListener
				ownsListener = true

				local newOutput = Instance.new("AudioDeviceOutput")
				newOutput.Name = "AdditiveSynthOutput"
				newOutput.Parent = folder
				output = newOutput

				table.insert(wires, wire(newListener, newOutput, folder))
			end
		end
	else
		local newOutput = Instance.new("AudioDeviceOutput")
		newOutput.Name = "AdditiveSynthOutput"
		newOutput.Parent = folder
		output = newOutput
		sink = newOutput
	end

	local sineBus = Instance.new("AudioFader")
	sineBus.Name = "SineBus"
	sineBus.Volume = 1.0
	sineBus.Parent = folder

	local noiseBus = Instance.new("AudioFader")
	noiseBus.Name = "NoiseBus"
	noiseBus.Volume = 1.0
	noiseBus.Parent = folder

	local eq = Instance.new("AudioEqualizer")
	eq.Name = "MasterEQ"
	eq.LowGain = 1.0
	eq.MidGain = 0.5
	eq.HighGain = 1.5
	eq.Parent = folder

	local comp = Instance.new("AudioCompressor")
	comp.Name = "MasterComp"
	comp.Threshold = -16
	comp.Ratio = 2.8
	comp.Attack = 0.012
	comp.Release = 0.12
	comp.MakeupGain = 3.0
	comp.Parent = folder

	local limiter = Instance.new("AudioLimiter")
	limiter.Name = "MasterLimiter"
	limiter.MaxLevel = -0.5
	limiter.Release = 0.04
	limiter.Parent = folder

	table.insert(wires, wire(sineBus, eq, folder))
	table.insert(wires, wire(noiseBus, eq, folder))
	table.insert(wires, wire(eq, comp, folder))
	table.insert(wires, wire(comp, limiter, folder))
	table.insert(wires, wire(limiter, sink, folder))

	local self = setmetatable({
		_folder = folder,
		_sink = sink :: Instance,
		_wires = wires,
		_sineBus = sineBus,
		_noiseBus = noiseBus,

		_voices = {},
		_voiceLogFreq = {},
		_voiceVol = {},
		_targetLogFreq = {},
		_targetVol = {},
		_voiceWrittenVol = {},
		_voiceWrittenSpeed = {},

		_noisePlayers = {},
		_noiseVol = {},
		_noiseTargetVol = {},
		_noiseGain = {},
		_noiseWrittenVol = {},

		_emitter = emitter,
		_listener = listener,
		_output = output,
		_ownsListener = ownsListener,

		_sineAsset = sineAsset,
		_noiseAsset = noiseAsset,
		_canCalibrate = opts.calibrate ~= false,
		_sineGain = 1.0 / SINE_PEAK_NOMINAL,
		_noiseGainScale = 1.0,

		_format = nil,
		_stride = 0,
		_freqScale = 4,
		_chunkFrames = 0,
		_chunks = {},
		_startTime = nil,
		_totalFrames = nil,
		_fps = 60,
		_masterVolume = masterVolume,
		_sineMix = sineMix,
		_noiseMix = noiseMix,
		_playing = false,
		_connection = nil,
		_lastFrame = -1,
	}, AdditiveSynth)

	sineBus.Volume = math.clamp(sineMix * self._sineGain, 0, MAX_FADER_VOLUME)
	noiseBus.Volume = math.clamp(noiseMix * self._noiseGainScale, 0, MAX_FADER_VOLUME)

	return self :: AdditiveSynth
end

local function ensureBank(self: AdditiveSynth, fmt: StreamFormat)
	if self._format then
		return
	end

	local voices = table.create(fmt.voices)
	local voiceLogFreq = table.create(fmt.voices, BASE_LOG_FREQ)
	local voiceVol = table.create(fmt.voices, 0)
	local targetLogFreq = table.create(fmt.voices, BASE_LOG_FREQ)
	local targetVol = table.create(fmt.voices, 0)
	local writtenVol = table.create(fmt.voices, 0)
	local writtenSpeed = table.create(fmt.voices, 1)

	for i = 1, fmt.voices do
		local player = Instance.new("AudioPlayer")
		player.Name = "Voice_" .. tostring(i)
		player.Asset = self._sineAsset
		player.Looping = true
		player.PlaybackSpeed = 1
		player.Volume = 0
		player.Parent = self._folder
		player:Play()
		table.insert(self._wires, wire(player, self._sineBus, self._folder))
		voices[i] = player
	end

	local noisePlayers = table.create(fmt.noiseBands)
	local noiseVol = table.create(fmt.noiseBands, 0)
	local noiseTargetVol = table.create(fmt.noiseBands, 0)
	local noiseGain = table.create(fmt.noiseBands, 0)
	local noiseWritten = table.create(fmt.noiseBands, 0)

	for i = 1, fmt.noiseBands do
		local cfg = fmt.bands[i]
		local player = Instance.new("AudioPlayer")
		player.Name = "Noise_" .. tostring(i)
		player.Asset = self._noiseAsset
		player.Looping = true
		player.PlaybackSpeed = 1
		player.Volume = 0
		player.Parent = self._folder
		player:Play()

		local filter = Instance.new("AudioFilter")
		filter.Name = "Noise_" .. tostring(i) .. "_Filter"
		filter.FilterType = Enum.AudioFilterType.Bandpass
		filter.Frequency = cfg.freq
		filter.Q = cfg.q
		filter.Parent = self._folder

		table.insert(self._wires, wire(player, filter, self._folder))
		table.insert(self._wires, wire(filter, self._noiseBus, self._folder))

		noisePlayers[i] = player
		noiseGain[i] = cfg.gain
	end

	self._voices = voices
	self._voiceLogFreq = voiceLogFreq
	self._voiceVol = voiceVol
	self._targetLogFreq = targetLogFreq
	self._targetVol = targetVol
	self._voiceWrittenVol = writtenVol
	self._voiceWrittenSpeed = writtenSpeed

	self._noisePlayers = noisePlayers
	self._noiseVol = noiseVol
	self._noiseTargetVol = noiseTargetVol
	self._noiseGain = noiseGain
	self._noiseWrittenVol = noiseWritten

	self._format = fmt
	self._stride = fmt.voices * 3 + fmt.noiseBands
	self._freqScale = fmt.freqScale
	self._fps = fmt.fps

	if self._canCalibrate then
		task.spawn(function()
			-- sine asset: compensate its actual peak so the mix is not 18 dB quiet when the
			-- uploaded sine is not full scale.
			local peak = measureAsset(voices[1], 1024)
			if peak > 0.01 then
				self._sineGain = 1.0 / peak
				self._sineBus.Volume = math.clamp(self._sineMix * self._sineGain, 0, MAX_FADER_VOLUME)
			end
			-- pink asset: the stream's noise gains are calibrated against the nominal pink
			-- level; rescale the bus if the uploaded asset differs.
			local _, rms = measureAsset(noisePlayers[1], 1024)
			if rms > 0.005 then
				self._noiseGainScale = PINK_RMS_NOMINAL / rms
				self._noiseBus.Volume = math.clamp(self._noiseMix * self._noiseGainScale, 0, MAX_FADER_VOLUME)
			end
			-- Play() issued before the asset finished loading can be dropped; once every
			-- player reports IsReady, make sure the looping banks are actually running.
			for _, p in self._voices do
				if p.IsReady and not p.IsPlaying then
					p:Play()
				end
			end
			for _, p in self._noisePlayers do
				if p.IsReady and not p.IsPlaying then
					p:Play()
				end
			end
		end)
	end
end

function AdditiveSynth.setStream(
	self: AdditiveSynth,
	header: buffer | string,
	startTime: number,
	chunkFrames: number,
	totalFrames: number?
)
	local buf: buffer
	if type(header) == "string" then
		buf = buffer.fromstring(header)
	else
		buf = header
	end
	local fmt = parseHeader(buf)
	ensureBank(self, fmt)

	table.clear(self._chunks)
	self._chunkFrames = math.max(1, math.floor(chunkFrames))
	self._startTime = startTime
	self._totalFrames = totalFrames or fmt.frames
	self._lastFrame = -1
	self:silence()
end

function AdditiveSynth.enqueueChunk(self: AdditiveSynth, chunkIndex: number, startFrame: number, data: buffer)
	if self._stride == 0 then
		return
	end
	local frameCount = math.floor(buffer.len(data) / self._stride)
	if frameCount <= 0 then
		return
	end
	self._chunks[chunkIndex] = {
		startFrame = startFrame,
		frameCount = frameCount,
		data = data,
	}
end

function AdditiveSynth.silence(self: AdditiveSynth)
	for i = 1, #self._voices do
		self._voiceVol[i] = 0
		self._targetVol[i] = 0
		if self._voiceWrittenVol[i] ~= 0 then
			self._voices[i].Volume = 0
			self._voiceWrittenVol[i] = 0
		end
	end
	for i = 1, #self._noisePlayers do
		self._noiseVol[i] = 0
		self._noiseTargetVol[i] = 0
		if self._noiseWrittenVol[i] ~= 0 then
			self._noisePlayers[i].Volume = 0
			self._noiseWrittenVol[i] = 0
		end
	end
end

function AdditiveSynth.setMasterVolume(self: AdditiveSynth, volume: number)
	self._masterVolume = math.clamp(volume, 0, 3)
end

function AdditiveSynth.setSineMix(self: AdditiveSynth, mix: number)
	self._sineMix = math.clamp(mix, 0, 2)
	self._sineBus.Volume = math.clamp(self._sineMix * self._sineGain, 0, MAX_FADER_VOLUME)
end

function AdditiveSynth.setNoiseMix(self: AdditiveSynth, mix: number)
	self._noiseMix = math.clamp(mix, 0, 2)
	self._noiseBus.Volume = math.clamp(self._noiseMix * self._noiseGainScale, 0, MAX_FADER_VOLUME)
end

local function getChunk(self: AdditiveSynth, frame: number): (Chunk?, number)
	local cf = self._chunkFrames
	if cf > 0 then
		local idx = math.floor(frame / cf) + 1
		local ch = self._chunks[idx]
		if ch and frame >= ch.startFrame and frame < ch.startFrame + ch.frameCount then
			return ch, frame - ch.startFrame
		end
		return nil, 0
	end
	return nil, 0
end

local function loadFrame(self: AdditiveSynth, chunk: Chunk, localFrame: number)
	local buf = chunk.data
	local stride = self._stride
	local offset = localFrame * stride
	local voices = self._format :: StreamFormat
	local voiceLogFreq = self._voiceLogFreq
	local voiceVol = self._voiceVol
	local targetLogFreq = self._targetLogFreq
	local targetVol = self._targetVol
	local master = self._masterVolume
	local invScale = 1.0 / self._freqScale

	local sumAmp = 0
	local sumSq = 0
	local voiceCount = voices.voices

	for i = 1, voiceCount do
		local pos = offset + (i - 1) * 3
		local rawFreq = buffer.readu16(buf, pos)
		local rawAmp = buffer.readu8(buf, pos + 2)
		if rawFreq > 0 and rawAmp > 0 then
			local q = rawAmp / 255
			local amp = q * q
			local logF = math.log(rawFreq * invScale)
			targetVol[i] = amp
			targetLogFreq[i] = logF
			sumAmp += amp
			sumSq += amp * amp
			if voiceVol[i] < 0.004 then
				voiceLogFreq[i] = logF
			end
		else
			targetVol[i] = 0
		end
	end

	local scale = 0
	if sumAmp > 0 then
		local rms = math.sqrt(sumSq)
		scale = math.min(0.82 * master, (2.05 * master) / sumAmp, (0.60 * master) / rms)
	end

	for i = 1, voiceCount do
		local tv = targetVol[i]
		if tv > 0 then
			targetVol[i] = math.clamp(tv * scale, 0, 1)
		end
	end

	local noiseBase = offset + voiceCount * 3
	local noiseTargetVol = self._noiseTargetVol
	local noiseGain = self._noiseGain
	for i = 1, voices.noiseBands do
		local raw = buffer.readu8(buf, noiseBase + (i - 1))
		if raw < NOISE_GATE_U8 then
			noiseTargetVol[i] = 0
		else
			local q = raw / 255
			noiseTargetVol[i] = q * q * noiseGain[i] * master
		end
	end
end

local function step(self: AdditiveSynth, dt: number)
	local voices = self._voices
	local voiceLogFreq = self._voiceLogFreq
	local voiceVol = self._voiceVol
	local targetLogFreq = self._targetLogFreq
	local targetVol = self._targetVol
	local writtenVol = self._voiceWrittenVol
	local writtenSpeed = self._voiceWrittenSpeed

	local attack = 1 - math.exp(-dt / TAU_ATTACK)
	local release = 1 - math.exp(-dt / TAU_RELEASE)
	local freqStep = 1 - math.exp(-dt / TAU_FREQ)

	for i = 1, #voices do
		local curV = voiceVol[i]
		local tgtV = targetVol[i]
		local alpha = if tgtV > curV then attack else release
		local nextV = curV + (tgtV - curV) * alpha
		if nextV < 0.0005 and tgtV == 0 then
			nextV = 0
		end
		voiceVol[i] = nextV

		local curF = voiceLogFreq[i]
		local tgtF = targetLogFreq[i]
		local nextF = if curV < 0.004 then tgtF else curF + (tgtF - curF) * freqStep
		voiceLogFreq[i] = nextF

		local player = voices[i]
		if nextV == 0 then
			if writtenVol[i] ~= 0 then
				player.Volume = 0
				writtenVol[i] = 0
			end
		else
			local speed = math.clamp(math.exp(nextF - BASE_LOG_FREQ), MIN_SPEED, MAX_SPEED)
			local lastSpeed = writtenSpeed[i]
			if math.abs(speed - lastSpeed) > lastSpeed * 0.0004 + 0.0001 then
				player.PlaybackSpeed = speed
				writtenSpeed[i] = speed
			end
			if math.abs(nextV - writtenVol[i]) > 0.0006 then
				player.Volume = nextV
				writtenVol[i] = nextV
			end
		end
	end

	local noisePlayers = self._noisePlayers
	local noiseVol = self._noiseVol
	local noiseTargetVol = self._noiseTargetVol
	local noiseWritten = self._noiseWrittenVol
	local nAttack = 1 - math.exp(-dt / TAU_NOISE_ATTACK)
	local nRelease = 1 - math.exp(-dt / TAU_NOISE_RELEASE)

	for i = 1, #noisePlayers do
		local curN = noiseVol[i]
		local tgtN = noiseTargetVol[i]
		local alpha = if tgtN > curN then nAttack else nRelease
		local nextN = curN + (tgtN - curN) * alpha
		if nextN < 0.0004 and tgtN == 0 then
			nextN = 0
		end
		noiseVol[i] = nextN
		if math.abs(nextN - noiseWritten[i]) > 0.0006 then
			noisePlayers[i].Volume = nextN
			noiseWritten[i] = nextN
		end
	end
end

function AdditiveSynth.start(self: AdditiveSynth)
	if self._playing then
		return
	end
	self._playing = true

	self._connection = RunService.Heartbeat:Connect(function(dt: number)
		local startTime = self._startTime
		if not startTime then
			return
		end

		local elapsed = workspace:GetServerTimeNow() - startTime
		if elapsed < 0 then
			if self._lastFrame ~= -1 then
				self:silence()
				self._lastFrame = -1
			end
			return
		end

		local frame = math.floor(elapsed * self._fps)
		local total = self._totalFrames
		if total and frame >= total then
			self:stop()
			return
		end

		if frame ~= self._lastFrame then
			local chunk, localFrame = getChunk(self, frame)
			self._lastFrame = frame
			if chunk then
				loadFrame(self, chunk, localFrame)
			else
				-- chunk has not arrived yet; decay to silence until the playhead reaches a
				-- frame we do have (the stream is time-locked to the server clock, so a late
				-- chunk's frames are never played late).
				for i = 1, #self._targetVol do
					self._targetVol[i] = 0
				end
				for i = 1, #self._noiseTargetVol do
					self._noiseTargetVol[i] = 0
				end
			end
		end

		step(self, dt)
	end)
end

function AdditiveSynth.stop(self: AdditiveSynth)
	self._playing = false
	if self._connection then
		self._connection:Disconnect()
		self._connection = nil
	end
	self._lastFrame = -1
	self:silence()
end

function AdditiveSynth.destroy(self: AdditiveSynth)
	self:stop()
	for _, player in self._voices do
		player:Stop()
	end
	for _, player in self._noisePlayers do
		player:Stop()
	end
	if self._emitter then
		self._emitter:Destroy()
		self._emitter = nil
	end
	if self._ownsListener and self._listener then
		self._listener:Destroy()
		self._listener = nil
	end
	self._folder:Destroy()
end

AdditiveSynth.SONG_ASSET = SONG_ASSET

return AdditiveSynth
