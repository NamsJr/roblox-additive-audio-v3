--@mthw
--!strict

-- AudioServer v3
-- Fixes over the repo version:
--   * remote handlers are connected BEFORE the multi-MB HTTP fetch, so a player (or Studio
--     Play Solo) that fires "hello" while the stream is still downloading is answered as
--     soon as it lands instead of being silently dropped.
--   * the client pulls chunks on demand (0.5 s / ~18 KB each, 2 s lookahead) instead of the
--     server blasting the whole 7.7 MB song in ~1 s of RemoteEvents.
--   * the whole format (fps, voices, noise bands, frame count, chunk size) comes from the
--     stream header / the fetched buffer, so server and synth can never disagree.

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local AUDIO_URL = "https://raw.githubusercontent.com/NamsJr/roblox-additive-audio-v3/main/audio/all_life_long.bin"
local REMOTE_NAME = "PlayGlobalAudio"

-- Direct mode: when AdditiveSynth.luau sets SONG_ASSET, AudioClient plays the uploaded song
-- asset itself, so the whole stream fetch is skipped.
local AdditiveSynth = require(ReplicatedStorage:WaitForChild("AdditiveSynth") :: ModuleScript)
local SONG_ASSET = tostring((AdditiveSynth :: any).SONG_ASSET or "")
local DIRECT_MODE = string.find(SONG_ASSET, "rbxassetid://", 1, true) ~= nil

local HEADER_BYTES = 160
local HEADER_MAGIC = "MRSA"
local HEADER_VERSION = 3
local CHUNK_SECONDS = 0.5
local START_DELAY = 2.0        -- seconds of lead time before playback starts
local PRELOAD_LIMIT = 8        -- never send a chunk more than this many chunks ahead of the playhead
local RETRY_COOLDOWN = 0.35    -- minimum seconds between sends of the same chunk to one player

type Stream = {
	header: buffer,
	chunks: { buffer },
	chunkFrames: number,
	chunkCount: number,
	totalFrames: number,
	fps: number,
	startTime: number,
}

type Session = {
	sentAt: { [number]: number },
}

local remote = ReplicatedStorage:FindFirstChild(REMOTE_NAME)
if not remote or not remote:IsA("RemoteEvent") then
	local created = Instance.new("RemoteEvent")
	created.Name = REMOTE_NAME
	created.Parent = ReplicatedStorage
	remote = created
end
local remoteEvent = remote :: RemoteEvent

local stream: Stream? = nil
local sessions: { [Player]: Session } = {}

local function currentChunk(s: Stream): number
	local elapsed = math.max(0, workspace:GetServerTimeNow() - s.startTime)
	local chunk = math.floor(elapsed * s.fps / s.chunkFrames) + 1
	return math.clamp(chunk, 1, s.chunkCount)
end

local function loadStream(url: string): Stream
	local ok, body = pcall(function()
		return HttpService:GetAsync(url)
	end)
	if not ok then
		error("audio fetch failed: " .. tostring(body))
	end

	local full = buffer.fromstring(body :: string)
	if buffer.len(full) < HEADER_BYTES then
		error("audio stream shorter than its 160-byte header")
	end
	local header = buffer.create(HEADER_BYTES)
	buffer.copy(header, 0, full, 0, HEADER_BYTES)

	local magic = buffer.readstring(header, 0, 4)
	if magic ~= HEADER_MAGIC then
		error("not an MRSA v3 stream (re-convert with converter/mp3_to_rblx.py)")
	end
	local version = buffer.readu8(header, 4)
	if version ~= HEADER_VERSION then
		error("unsupported stream version " .. tostring(version))
	end

	local fps = buffer.readu8(header, 5)
	local voices = buffer.readu16(header, 6)
	local noiseBands = buffer.readu8(header, 8)
	local frameCount = buffer.readu32(header, 10)
	local stride = voices * 3 + noiseBands
	if stride <= 0 or fps <= 0 then
		error("invalid stream header (stride " .. tostring(stride) .. ", fps " .. tostring(fps) .. ")")
	end

	local payloadFrames = math.floor((buffer.len(full) - HEADER_BYTES) / stride)
	local totalFrames = math.min(frameCount, payloadFrames)

	local chunkFrames = math.max(1, math.floor(fps * CHUNK_SECONDS + 0.5))
	local chunkCount = math.ceil(totalFrames / chunkFrames)
	local chunks: { buffer } = table.create(chunkCount)
	for i = 1, chunkCount do
		local startFrame = (i - 1) * chunkFrames
		local frames = math.min(chunkFrames, totalFrames - startFrame)
		local bytes = frames * stride
		local part = buffer.create(bytes)
		buffer.copy(part, 0, full, HEADER_BYTES + startFrame * stride, bytes)
		chunks[i] = part
	end

	local startTime = workspace:GetServerTimeNow() + START_DELAY
	return {
		header = header,
		chunks = chunks,
		chunkFrames = chunkFrames,
		chunkCount = chunkCount,
		totalFrames = totalFrames,
		fps = fps,
		startTime = startTime,
	}
end

local function sendInit(player: Player, s: Stream)
	local elapsed = workspace:GetServerTimeNow() - s.startTime
	if elapsed >= s.totalFrames / s.fps then
		return -- the stream already finished; nothing to join
	end
	if not sessions[player] then
		sessions[player] = { sentAt = {} }
	end
	remoteEvent:FireClient(player, "init", {
		header = s.header,
		startTime = s.startTime,
		totalFrames = s.totalFrames,
		fps = s.fps,
		chunkFrames = s.chunkFrames,
		chunkCount = s.chunkCount,
	})
end

-- handlers first: a client may say hello before the fetch finishes
remoteEvent.OnServerEvent:Connect(function(player: Player, action: string, arg: any)
	local s = stream
	if not s then
		return -- client keeps retrying "hello" until init arrives
	end
	if action == "hello" then
		sendInit(player, s)
	elseif action == "req" and type(arg) == "number" then
		local idx = math.floor(arg)
		if idx < 1 or idx > s.chunkCount then
			return
		end
		local cur = currentChunk(s)
		if idx < cur or idx > cur + PRELOAD_LIMIT then
			return -- past, or too far ahead
		end
		local sess = sessions[player]
		if not sess then
			sessions[player] = { sentAt = {} }
			sess = sessions[player]
		end
		local now = os.clock()
		local last = sess.sentAt[idx]
		if last and now - last < RETRY_COOLDOWN then
			return
		end
		sess.sentAt[idx] = now
		remoteEvent:FireClient(player, "chunk", {
			chunkIndex = idx,
			startFrame = (idx - 1) * s.chunkFrames,
			data = s.chunks[idx],
		})
	end
end)

Players.PlayerAdded:Connect(function(player: Player)
	local s = stream
	if s then
		sendInit(player, s)
	end
end)

Players.PlayerRemoving:Connect(function(player: Player)
	sessions[player] = nil
end)

if DIRECT_MODE then
	print("[AudioServer] direct song asset mode — stream fetch skipped (" .. SONG_ASSET .. ")")
else
	task.spawn(function()
		local ok, result = pcall(loadStream, AUDIO_URL)
		if not ok then
			warn("[AudioServer] " .. tostring(result))
			return
		end
		stream = result :: Stream
		for _, player in Players:GetPlayers() do
			sendInit(player, result :: Stream)
		end
	end)
end
