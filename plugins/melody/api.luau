-- Melody Manager HTTP client shared by the host and window halves. The session
-- is the one the `melody` CLI saves after `melody auth login`.

local api = {}

export type Session = { server: string, token: string }
export type Reply = { ok: boolean, status: number, data: any, error: string? }

local function config_dir(): string?
	local xdg = tern.getenv("XDG_CONFIG_HOME")
	if xdg and xdg ~= "" then
		return xdg
	end
	local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
	return if home then home .. "/.config" else nil
end

function api.session_path(): string?
	local dir = config_dir()
	return if dir then dir .. "/melody-manager/session.json" else nil
end

function api.load_session(): Session?
	local path = api.session_path()
	if not path or not tern.fs.exists(path) then
		return nil
	end
	local ok, data = pcall(function()
		return tern.json.decode(tern.fs.read(path, 64 * 1024))
	end)
	if not ok or type(data) ~= "table" then
		return nil
	end
	local server, token = data.server, data.token
	if type(server) ~= "string" or server == "" or type(token) ~= "string" or token == "" then
		return nil
	end
	return { server = (server:gsub("/+$", "")), token = token }
end

function api.encode(text: string): string
	return (text:gsub("[^%w%-%._~]", function(char)
		return string.format("%%%02X", string.byte(char))
	end))
end

function api.request(session: Session, method: string, path: string, body: any?, cb: (Reply, any?) -> ())
	local headers = { Authorization = "Bearer " .. session.token, Accept = "application/json" }
	local payload = nil
	if body ~= nil then
		headers["Content-Type"] = "application/json"
		payload = tern.json.encode(body)
	end
	tern.fetch(session.server .. path, {
		method = method,
		headers = headers,
		body = payload,
		timeout_ms = 15000,
	}, function(r, cx)
		if r.error then
			cb({ ok = false, status = 0, error = r.error }, cx)
			return
		end
		local data = nil
		if r.body ~= "" then
			local decoded, value = pcall(tern.json.decode, r.body)
			if decoded then
				data = value
			end
		end
		if r.status >= 400 then
			local message = type(data) == "table" and type(data.message) == "string" and data.message ~= "" and data.message
				or ("The server answered " .. r.status)
			cb({ ok = false, status = r.status, data = data, error = message }, cx)
			return
		end
		cb({ ok = true, status = r.status, data = data }, cx)
	end)
end

local STREAM_TIMEOUT_MS = 15 * 60 * 1000

-- One server-sent event stream, read until it ends or `live` turns false.
function api.sse(
	session: Session,
	method: string,
	path: string,
	body: any?,
	live: () -> boolean,
	on_event: (name: string, data: string) -> (),
	done: (r: any, status: number) -> ()
)
	local headers = { Accept = "text/event-stream", Authorization = "Bearer " .. session.token }
	local payload = nil
	if body ~= nil then
		headers["Content-Type"] = "application/json"
		payload = tern.json.encode(body)
	end
	local buffer, event, data, status = "", "", {}, 0
	tern.fetch(session.server .. path, {
		method = method,
		headers = headers,
		body = payload,
		timeout_ms = STREAM_TIMEOUT_MS,
		stream = function(chunk, head)
			status = head.status
			if head.status ~= 200 or not live() then
				return false
			end
			buffer ..= chunk
			while true do
				local nl = buffer:find("\n", 1, true)
				if not nl then
					break
				end
				local line = buffer:sub(1, nl - 1)
				buffer = buffer:sub(nl + 1)
				if line:sub(-1) == "\r" then
					line = line:sub(1, -2)
				end
				if line == "" then
					if #data > 0 then
						on_event(event, table.concat(data, "\n"))
					end
					event, data = "", {}
				elseif line:sub(1, 1) ~= ":" then
					local field, value = line:match("^([^:]*):? ?(.*)$")
					if field == "event" then
						event = value
					elseif field == "data" then
						table.insert(data, value)
					end
				end
			end
			return nil
		end,
	}, function(r)
		done(r, status)
	end)
end

local function days_from_civil(y: number, m: number, d: number): number
	y = if m <= 2 then y - 1 else y
	local era = (if y >= 0 then y else y - 399) // 400
	local yoe = y - era * 400
	local doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return era * 146097 + doe - 719468
end

-- Seconds since the epoch of a UTC timestamp, in RFC 3339 or PocketBase's
-- "2006-01-02 15:04:05.000Z" form.
function api.parse_time(value: any): number?
	if type(value) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s, frac = value:match("^(%d+)-(%d+)-(%d+)[T ](%d+):(%d+):(%d+)(%.?%d*)")
	if not y then
		return nil
	end
	local t = days_from_civil(tonumber(y) :: number, tonumber(mo) :: number, tonumber(d) :: number) * 86400
		+ (tonumber(h) :: number) * 3600 + (tonumber(mi) :: number) * 60 + (tonumber(s) :: number)
	if #frac > 1 then
		t += tonumber("0" .. frac) :: number
	end
	return t
end

-- Where the playhead of a player record stands at the record's own `now`.
function api.position_now(player): number
	local position = tonumber(player.position) or 0
	if player.playing and not player.waiting then
		local now, at = api.parse_time(player.now), api.parse_time(player.positionAt)
		if now and at and now > at then
			position += now - at
		end
	end
	return position
end

-- The run a playback record is in, as devices quote it back to the server.
function api.cycle(player): number
	local began = api.parse_time(player.beganAt) or api.parse_time(player.positionAt)
	return if began then math.floor(began * 1000) else 0
end

function api.clock(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	local h, m = s // 3600, (s % 3600) // 60
	if h > 0 then
		return string.format("%d:%02d:%02d", h, m, s % 60)
	end
	return string.format("%d:%02d", m, s % 60)
end

-- A track record with `expand=album,artists`, as the views show it.
function api.track_from(record): any
	local expand = type(record.expand) == "table" and record.expand or {}
	local artists = {}
	for _, artist in ipairs(expand.artists or {}) do
		if type(artist) == "table" and type(artist.name) == "string" then
			table.insert(artists, artist.name)
		end
	end
	local album = type(expand.album) == "table" and expand.album or {}
	return {
		id = record.id,
		title = if type(record.title) == "string" and record.title ~= "" then record.title else "Untitled",
		duration = tonumber(record.duration) or 0,
		album_id = if type(record.album) == "string" and record.album ~= "" then record.album else nil,
		album = if type(album.name) == "string" then album.name else nil,
		artists = table.concat(artists, ", "),
	}
end

function api.has_track(player): boolean
	return player ~= nil and type(player.track) == "string" and player.track ~= ""
end

return api
