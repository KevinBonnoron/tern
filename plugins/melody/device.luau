-- Tern as a Melody Manager playback device, shared by every open player pane.
-- The server sends it orders on its event stream; mpv makes the sound, driven
-- through its JSON IPC socket, which `nc -U` bridges to a line-based child.

local api = require("./api")

local REPORT_MS = 10000
local RETRY_MAX_MS = 30000
local SOCKET_WAIT_MS = 5000
local RESTART_MS = 2000
local RESUME_SLACK = 2

local device = {
	id = nil :: string?,
	devices = nil :: { any }?,
	problem = nil :: string?,
}

local listeners: { [any]: () -> () } = {}
local session: api.Session? = nil
local identity: string? = nil
local stream_gen = 0
local retry_ms = 1000
local reconcile = false
local clock: { server_ms: number, local_ms: number }? = nil
local engine = nil
local current = nil
local control_gen = 0

local function notify()
	for _, fn in listeners do
		fn()
	end
end

-- Luau's math.random starts from the same seed in every VM.
local function random_hex(): string
	local ok, uuid = pcall(tern.fs.read, "/proc/sys/kernel/random/uuid", 64)
	if ok and type(uuid) == "string" and uuid:match("%x") then
		return (uuid:gsub("[^%x]", ""))
	end
	math.randomseed(math.floor(os.time() + os.clock() * 1e6))
	local out = table.create(16)
	for i = 1, 16 do
		out[i] = string.format("%02x", math.random(0, 255))
	end
	return table.concat(out)
end

-- The same identity across restarts keeps the server's device, so playback
-- that was on this Tern finds it again.
local function stable_identity(): string
	local saved = tern.kv.get("identity")
	if type(saved) == "string" and saved ~= "" then
		return saved
	end
	local fresh = random_hex()
	tern.kv.set("identity", fresh)
	return fresh
end

local function host_name(): string
	local name = tern.getenv("HOSTNAME")
	if not name or name == "" then
		local ok, text = pcall(tern.fs.read, "/proc/sys/kernel/hostname", 256)
		name = if ok and type(text) == "string" then text:gsub("%s+$", "") else nil
	end
	return if name and name ~= "" then "Tern · " .. name else "Tern"
end

local function volume_level(): number
	local level = tern.kv.get("volume")
	return if type(level) == "number" then math.clamp(level, 0, 100) else 100
end

local function server_now(): number?
	return clock and clock.server_ms + (tern.now() - clock.local_ms)
end

-- Milliseconds until a moment of the server's clock; 0 stands for "at once".
local function wait_until(at: number): number
	local now = server_now()
	if at <= 0 or not now then
		return 0
	end
	return at - now
end

local function send(command: { any })
	local e = engine
	if not e then
		return
	end
	local line = tern.json.encode({ command = command }) .. "\n"
	if e.ready then
		e.bridge:write(line)
	else
		table.insert(e.pending, line)
	end
end

local function post(path: string, body: any)
	local s = session
	if not s then
		return
	end
	api.request(s, "POST", path, body, function(reply)
		if not reply.ok then
			tern.log.warn("melody: " .. path .. " failed: " .. tostring(reply.error))
		end
	end)
end

local function schedule(paused: boolean, at: number)
	control_gen += 1
	local gen = control_gen
	local wait = wait_until(at)
	if wait <= 0 then
		send({ "set_property", "pause", paused })
		return
	end
	tern.timer(math.floor(wait), function()
		if gen == control_gen then
			send({ "set_property", "pause", paused })
		end
	end)
end

local function start_track(track: string, position: number, at: number, cycle: number, paused: boolean)
	local s = session
	if not engine or not s then
		return
	end
	local wait = wait_until(at)
	if wait < 0 then
		position -= wait / 1000
		wait = 0
	end
	current = {
		track = track,
		cycle = cycle,
		position = position,
		paused = paused or wait > 0,
		ready = false,
		since = server_now() or 0,
	}
	send({ "set_property", "pause", current.paused })
	send({ "set_property", "start", string.format("%.3f", math.max(position, 0)) })
	send({ "loadfile", s.server .. "/api/tracks/" .. api.encode(track) .. "/stream", "replace" })
	schedule(paused, at)
end

local function stop_local()
	current = nil
	control_gen += 1
	send({ "stop" })
end

local function report()
	local c = current
	if not c or not c.ready or c.paused or c.cycle == 0 then
		return
	end
	if c.reported and tern.now() - c.reported < REPORT_MS then
		return
	end
	c.reported = tern.now()
	post("/api/player/position", { trackId = c.track, position = c.position, cycle = c.cycle })
end

local function on_end(msg)
	local c = current
	if not c or c.entry == nil or msg.playlist_entry_id ~= c.entry then
		return
	end
	if msg.reason == "eof" then
		current = nil
		post("/api/player/ended", { trackId = c.track, cycle = c.cycle })
	elseif msg.reason == "error" then
		current = nil
		device.problem = "mpv could not play the track"
			.. (if type(msg.file_error) == "string" then ": " .. msg.file_error else "")
		notify()
		if device.id then
			post("/api/player/leave", { deviceId = device.id })
		end
	end
end

local function on_mpv(line: string)
	local ok, msg = pcall(tern.json.decode, line)
	if not ok or type(msg) ~= "table" then
		return
	end
	local e = engine
	if e and not e.ready then
		e.ready = true
		for _, pending in e.pending do
			e.bridge:write(pending)
		end
		table.clear(e.pending)
	end
	local c = current
	local event = msg.event
	if event == "property-change" then
		if msg.name == "time-pos" and type(msg.data) == "number" and c then
			c.position = msg.data
			report()
		elseif msg.name == "pause" and c then
			c.paused = msg.data == true
			if c.paused then
				c.reported = nil
			else
				report()
			end
		end
	elseif event == "start-file" then
		if c and c.entry == nil then
			c.entry = msg.playlist_entry_id
		end
	elseif event == "playback-restart" then
		if c then
			c.ready = true
			if device.problem then
				device.problem = nil
				notify()
			end
			report()
		end
	elseif event == "end-file" then
		on_end(msg)
	end
end

local function stop_engine()
	local e = engine
	engine = nil
	current = nil
	control_gen += 1
	if not e then
		return
	end
	if e.bridge then
		pcall(e.bridge.kill, e.bridge)
	end
	pcall(e.mpv.kill, e.mpv)
end

local start_device

local function engine_lost(e, reason: string)
	if engine ~= e then
		return
	end
	stop_engine()
	device.problem = reason
	notify()
	tern.timer(RESTART_MS, function()
		if session and not engine then
			start_device()
		end
	end)
end

local function connect_bridge(e, since: number)
	if engine ~= e then
		return
	end
	if not tern.fs.exists(e.socket) then
		if tern.now() - since > SOCKET_WAIT_MS then
			engine_lost(e, "mpv did not open its control socket")
		else
			tern.timer(50, function()
				connect_bridge(e, since)
			end)
		end
		return
	end
	local ok, bridge = pcall(tern.process.spawn, { "nc", "-U", e.socket }, {
		stdout = function(line)
			if engine == e then
				on_mpv(line)
			end
		end,
		exit = function()
			if engine ~= e then
				return
			end
			e.bridge, e.ready = nil, false
			if tern.now() - since > SOCKET_WAIT_MS then
				engine_lost(e, "Lost the connection to mpv")
			else
				tern.timer(100, function()
					connect_bridge(e, since)
				end)
			end
		end,
	})
	if not ok then
		engine_lost(e, "Install nc (netcat) so Tern can drive mpv")
		return
	end
	e.bridge = bridge
	-- The replies to these mark the socket as answering; orders queue until then.
	bridge:write(tern.json.encode({ command = { "observe_property", 1, "time-pos" } }) .. "\n")
	bridge:write(tern.json.encode({ command = { "observe_property", 2, "pause" } }) .. "\n")
	bridge:write(tern.json.encode({
		command = { "set_property", "http-header-fields", { "Authorization: Bearer " .. (session :: api.Session).token } },
	}) .. "\n")
end

local function start_engine(): boolean
	local dir = tern.getenv("XDG_RUNTIME_DIR")
	if not dir or dir == "" then
		dir = tern.getenv("TMPDIR") or "/tmp"
	end
	local e = { socket = dir .. "/tern-melody-" .. random_hex():sub(1, 12) .. ".sock", pending = {}, ready = false }
	local ok, child = pcall(tern.process.spawn, {
		"mpv",
		"--idle=yes",
		"--no-video",
		"--no-terminal",
		"--audio-display=no",
		"--input-ipc-server=" .. e.socket,
		"--volume=" .. volume_level(),
	}, {
		exit = function(r)
			engine_lost(e, "mpv stopped (status " .. tostring(r.status) .. ")")
		end,
	})
	if not ok then
		device.problem = "Install mpv to play music in Tern"
		return false
	end
	e.mpv = child
	engine = e
	connect_bridge(e, tern.now())
	return true
end

local function on_command(action: string)
	local parts = string.split(action, ":")
	local kind = parts[1]
	if kind == "play" or kind == "resume" then
		local position, at, cycle = tonumber(parts[3]), tonumber(parts[4]), tonumber(parts[5])
		if #parts ~= 5 or not (position and at and cycle) then
			return
		end
		local c = current
		if kind == "resume" and c and c.track == parts[2] and c.ready and math.abs(c.position - position) < RESUME_SLACK then
			c.cycle, c.reported = cycle, nil
			schedule(false, at)
			return
		end
		start_track(parts[2], position, at, cycle, false)
	elseif kind == "pause" then
		local at = tonumber(parts[2])
		if at then
			schedule(true, at)
		end
	elseif kind == "seek" then
		local c = current
		local position, cycle = tonumber(parts[2]), tonumber(parts[3])
		if not c or not position or not cycle then
			return
		end
		if c.ready then
			c.cycle, c.position, c.reported = cycle, position, nil
			send({ "seek", position, "absolute" })
		else
			start_track(c.track, position, 0, cycle, c.paused)
		end
	elseif kind == "stop" then
		stop_local()
	elseif kind == "volume" then
		local level = tonumber(parts[2])
		if level then
			level = math.clamp(level, 0, 100)
			tern.kv.set("volume", level)
			send({ "set_property", "volume", level })
		end
	end
end

local function member(player): boolean
	return device.id ~= nil and table.find(player.devices or {}, device.id) ~= nil
end

-- A playback record from anyone who read one: it sets the server clock, and a
-- device the record no longer plays on goes quiet.
function device.observe(player)
	if type(player) ~= "table" then
		return
	end
	local now = api.parse_time(player.now)
	if now then
		clock = { server_ms = now * 1000, local_ms = tern.now() }
	end
	if not engine or not device.id then
		return
	end
	local inside = member(player)
	local c = current
	if c and not inside and (now or 0) * 1000 >= c.since then
		stop_local()
		return
	end
	if reconcile then
		reconcile = false
		if not inside or not api.has_track(player) then
			return
		end
		if c and c.track == player.track then
			schedule(not player.playing, 0)
		elseif player.playing then
			start_track(player.track, api.position_now(player), 0, api.cycle(player), false)
		end
	end
end

local function open_stream()
	local s = session
	if not s then
		return
	end
	stream_gen += 1
	local gen = stream_gen
	local function live(): boolean
		return gen == stream_gen and session == s
	end
	local body = if engine
		then { type = "desktop", session = identity, name = host_name(), volume = volume_level() }
		else nil
	api.sse(s, "POST", "/api/events", body, live, function(name, data)
		local ok, msg = pcall(tern.json.decode, data)
		if not ok then
			return
		end
		if name == "registered" and type(msg) == "table" and type(msg.id) == "string" then
			device.id = msg.id
			retry_ms = 1000
			reconcile = true
			notify()
			api.request(s, "GET", "/api/player", nil, function(reply)
				if live() and reply.ok then
					device.observe(reply.data)
				end
			end)
		elseif name == "devices" and type(msg) == "table" then
			device.devices = msg
			retry_ms = 1000
			notify()
		elseif name == "command" and type(msg) == "table" and device.id and msg.deviceId == device.id then
			if type(msg.action) == "string" then
				on_command(msg.action)
			end
		end
	end, function(r, status)
		if not live() then
			return
		end
		if status == 401 then
			return
		end
		local delay = if r.timed_out then 0 else retry_ms
		retry_ms = math.min(retry_ms * 2, RETRY_MAX_MS)
		tern.timer(delay, function()
			if live() then
				open_stream()
			end
		end)
	end)
end

function start_device()
	stop_engine()
	device.problem = nil
	identity = identity or stable_identity()
	start_engine()
	open_stream()
	notify()
end

-- Keeps the device up while at least one pane holds it; `changed` runs when
-- the device, its problem or the device list changes.
function device.attach(key: any, s: api.Session, changed: () -> ())
	listeners[key] = changed
	if not session or session.token ~= s.token or session.server ~= s.server then
		session = s
		start_device()
	end
end

function device.detach(key: any)
	if listeners[key] == nil then
		return
	end
	listeners[key] = nil
	if next(listeners) ~= nil then
		return
	end
	stream_gen += 1
	session, identity, clock = nil, nil, nil
	stop_engine()
	device.id, device.devices, device.problem = nil, nil, nil
end

tern.on("unload", stop_engine)

return device
