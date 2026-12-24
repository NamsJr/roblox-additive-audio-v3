--@mthw
--!strict

-- AudioClient v3
-- Fixes over the repo version:
--   * keeps saying "hello" until the server answers with "init" (the old script fired
--     "ready" once, into the void, whenever the server was still downloading the stream).
--   * pulls chunks 0.5 s at a time with a 2 s lookahead and retries missing ones, instead
--     of receiving a 7.7 MB burst the network cannot deliver in time.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local SoundService = game:GetService("SoundService")

local AdditiveSynth = require(ReplicatedStorage:WaitForChild("AdditiveSynth") :: ModuleScript)
local remote = ReplicatedStorage:WaitForChild("PlayGlobalAudio") :: RemoteEvent

-- Direct mode: when ReplicatedStorage/AdditiveSynth.luau sets SONG_ASSET to an uploaded
-- audio asset ID, play that asset as-is through one AudioPlayer and never start the synth.
local SONG_ASSET = (AdditiveSynth :: any).SONG_ASSET
if type(SONG_ASSET) == "string" and string.find(SONG_ASSET, "rbxassetid://", 1, true) then
	local folder = Instance.new("Folder")
	folder.Name = "DirectSong"
	folder.Parent = SoundService

	local output = Instance.new("AudioDeviceOutput")
	output.Name = "DirectSongOutput"
	output.Parent = folder

	local player = Instance.new("AudioPlayer")
	player.Name = "DirectSong"
	player.Asset = SONG_ASSET
	player.Volume = 1
	player.Looping = false
	player.Parent = folder

	local w = Instance.new("Wire")
	w.SourceInstance = player
	w.TargetInstance = output
	w.Parent = folder

	-- Play() issued before the asset finishes loading can be dropped; retry until it runs.
	task.spawn(function()
		for _ = 1, 1200 do
			if player.IsPlaying then
				return
			end
			if player.IsReady then
				pcall(function()
					player:Play()
				end)
			end
			task.wait(0.05)
		end
		warn("[AudioClient] direct song asset never started: " .. SONG_ASSET)
	end)

	script.Destroying:Connect(function()
		folder:Destroy()
	end)

	return
end

local PRELOAD_CHUNKS = 4       -- 4 x 0.5 s = 2 s buffered ahead of the playhead
local HELLO_INTERVAL = 0.5     -- retry "hello" this often until init arrives
local RETRY_INTERVAL = 0.6     -- re-request a chunk that has not arrived after this long

-- The two asset IDs live in ONE place: SINE_ASSET / NOISE_ASSET at the top of
-- ReplicatedStorage/AdditiveSynth.luau. Nothing to edit here.
local synth = AdditiveSynth.new({
	masterVolume = 1.0,
	sineMix = 1.0,
	noiseMix = 1.0,
})

type InitData = {
	header: buffer | string,
	startTime: number,
	totalFrames: number,
	fps: number,
	chunkFrames: number,
	chunkCount: number,
}

type ChunkData = {
	chunkIndex: number,
	startFrame: number,
	data: buffer,
}

type Session = {
	startTime: number,
	fps: number,
	chunkFrames: number,
	chunkCount: number,
	totalFrames: number,
	have: { [number]: boolean },
	askedAt: { [number]: number },
}

local session: Session? = nil
local lastHello = -math.huge
local alive = true

local function currentChunk(s: Session, now: number): number
	local elapsed = math.max(0, now - s.startTime)
	return math.floor(elapsed * s.fps / s.chunkFrames) + 1
end

remote.OnClientEvent:Connect(function(action: string, payload: any)
	if action == "init" then
		local d = payload :: InitData
		local s: Session = {
			startTime = d.startTime,
			fps = d.fps,
			chunkFrames = d.chunkFrames,
			chunkCount = d.chunkCount,
			totalFrames = d.totalFrames,
			have = {},
			askedAt = {},
		}
		session = s
		synth:setStream(d.header, d.startTime, d.chunkFrames, d.totalFrames)
		synth:start()
	elseif action == "chunk" then
		local s = session
		if not s then
			return
		end
		local c = payload :: ChunkData
		if not s.have[c.chunkIndex] then
			s.have[c.chunkIndex] = true
			synth:enqueueChunk(c.chunkIndex, c.startFrame, c.data)
		end
	end
end)

RunService.Heartbeat:Connect(function()
	if not alive then
		return
	end
	local clock = os.clock()
	local s = session
	if not s then
		if clock - lastHello > HELLO_INTERVAL then
			lastHello = clock
			remote:FireServer("hello")
		end
		return
	end

	local now = workspace:GetServerTimeNow()
	local cur = currentChunk(s, now)
	if cur > s.chunkCount then
		return
	end
	local last = math.min(s.chunkCount, cur + PRELOAD_CHUNKS - 1)
	for idx = cur, last do
		if not s.have[idx] then
			local asked = s.askedAt[idx]
			if not asked or clock - asked > RETRY_INTERVAL then
				s.askedAt[idx] = clock
				remote:FireServer("req", idx)
			end
		end
	end
end)

remote:FireServer("hello")
lastHello = os.clock()

script.Destroying:Connect(function()
	alive = false
	synth:destroy()
end)
