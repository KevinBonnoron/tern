local api = require("./api")
local speaker = require("./device")
local search = require("./search")
local view = require("./view")

local QUEUE_AHEAD = 50
local TRACK_BATCH = 40
local RETRY_MAX_MS = 30000
local SESSION_POLL_MS = 3000
local RENDER_COALESCE_MS = 30
local RESULTS_DELAY_MS = 50
local COVER_FETCHES = 4
local RESULT_COVERS = 20
local SEEK_STEP = 10
local VOLUME_STEP = 5
local REPEAT_NEXT = { none = "all", all = "one", one = "none" }
local function in_search(state): boolean
	return state.sheet == "search"
end

local function pane_live(pane: number): boolean
	for _, entry in ipairs(tern.pane.list()) do
		if entry.pane == pane then
			return true
		end
	end
	return false
end

local function alive(state): boolean
	return not state.closed and pane_live(state.pane)
end

-- Answers that arrive together (covers, track batches) draw once.
local function render(state)
	if state.render_due or not alive(state) then
		return
	end
	state.render_due = true
	tern.timer(RENDER_COALESCE_MS, function()
		state.render_due = false
		if alive(state) then
			state.cx:render()
		end
	end)
end

local function live_position(state): number
	local p = state.player
	if not p then
		return 0
	end
	local position = state.anchor_pos
	if p.playing and not p.waiting then
		position += (tern.now() - state.anchor_ms) / 1000
	end
	local track = state.tracks[p.track]
	if track and track.duration > 0 then
		position = math.min(position, track.duration)
	end
	return math.max(0, position)
end

local function upcoming(player): { { pos: number, id: string } }
	local out = {}
	if not player then
		return out
	end
	local list, order = player.list or {}, player.order or {}
	local index = tonumber(player.index) or 0
	for i = index + 2, math.min(#order, index + 1 + QUEUE_AHEAD) do
		local id = list[(order[i] or -1) + 1]
		if type(id) == "string" then
			table.insert(out, { pos = i, id = id })
		end
	end
	return out
end

local watch_session

local function sign_out(state, reason: string?)
	state.rejected_token = state.session and state.session.token
	state.session = nil
	state.phase = "signed_out"
	state.error = reason
	state.stream_gen += 1
	speaker.detach(state)
	watch_session(state)
end

local function failed(state, reply: api.Reply, label: string?)
	if reply.status == 401 then
		sign_out(state, "Melody Manager no longer accepts the saved session.")
	elseif not state.player then
		state.phase = "error"
		state.error = reply.error
	elseif label then
		state.cx:toast("error", label, reply.error)
	end
end

local ensure_covers

local function fetch_tracks(state, ids: { string })
	if not state.session then
		return
	end
	local wanted = {}
	for _, id in ipairs(ids) do
		if not state.tracks[id] and not state.pending_tracks[id] then
			state.pending_tracks[id] = true
			table.insert(wanted, id)
		end
	end
	for first = 1, #wanted, TRACK_BATCH do
		local batch = table.move(wanted, first, math.min(first + TRACK_BATCH - 1, #wanted), 1, {})
		local terms = {}
		for i, id in ipairs(batch) do
			terms[i] = "id='" .. id:gsub("[^%w]", "") .. "'"
		end
		local path = "/api/collections/tracks/records?perPage=" .. TRACK_BATCH
			.. "&expand=album,artists"
			.. "&fields=id,title,duration,album,expand.album.name,expand.artists.name"
			.. "&filter=" .. api.encode(table.concat(terms, "||"))
		api.request(state.session, "GET", path, nil, function(reply)
			for _, id in ipairs(batch) do
				state.pending_tracks[id] = nil
			end
			if not alive(state) then
				return
			end
			if not reply.ok then
				failed(state, reply)
				render(state)
				return
			end
			local found = {}
			for _, record in ipairs(type(reply.data) == "table" and reply.data.items or {}) do
				if type(record) == "table" and type(record.id) == "string" then
					state.tracks[record.id] = api.track_from(record)
					found[record.id] = true
				end
			end
			for _, id in ipairs(batch) do
				if not found[id] then
					state.tracks[id] = { id = id, title = "Unavailable track", duration = 0, artists = "", missing = true }
				end
			end
			ensure_covers(state)
			render(state)
		end)
	end
end

local function fetch_cover(state, album: string)
	state.cover_fetches += 1
	tern.fetch(state.session.server .. "/api/albums/" .. api.encode(album) .. "/cover", { timeout_ms = 15000 }, function(r)
		state.cover_fetches -= 1
		state.pending_covers[album] = nil
		if not alive(state) then
			return
		end
		if not r.error then
			if r.status == 200 and r.body ~= "" then
				state.covers[album] = state.cx:blob(r.body, r.headers["content-type"] or "image/jpeg")
			else
				state.covers[album] = false
			end
			render(state)
		end
		local nxt = table.remove(state.cover_queue, 1)
		if nxt and state.session then
			fetch_cover(state, nxt)
		end
	end)
end

-- At most a few at once: a new search should not wait behind the art of the last one.
local function ensure_cover(state, album: string?)
	if not album or not state.session or state.covers[album] ~= nil or state.pending_covers[album] then
		return
	end
	state.pending_covers[album] = true
	if state.cover_fetches < COVER_FETCHES then
		fetch_cover(state, album)
	else
		table.insert(state.cover_queue, album)
	end
end

-- The art of the playing track, the queue and the search results.
function ensure_covers(state)
	local p = state.player
	local track = p and state.tracks[p.track]
	ensure_cover(state, track and track.album_id)
	for _, entry in upcoming(p) do
		local queued = state.tracks[entry.id]
		ensure_cover(state, queued and queued.album_id)
	end
	local found = state.results
	if found then
		local wanted = {}
		for _, album in found.albums do
			table.insert(wanted, album.id)
		end
		for _, result in found.tracks do
			table.insert(wanted, result.album_id)
		end
		-- The rows on screen first; the queue keeps only what this search shows.
		local queued = {}
		for i = 1, math.min(#wanted, RESULT_COVERS) do
			local album = wanted[i]
			if album and state.covers[album] == nil and not state.pending_covers[album] then
				table.insert(queued, album)
			end
		end
		for _, album in state.cover_queue do
			state.pending_covers[album] = nil
		end
		state.cover_queue = {}
		for _, album in queued do
			ensure_cover(state, album)
		end
	end
end

local function tick(state)
	if state.ticking then
		return
	end
	local p = state.player
	if not (api.has_track(p) and p.playing and not p.waiting) then
		return
	end
	state.ticking = true
	local fraction = live_position(state) % 1
	tern.timer(math.floor((1 - fraction) * 1000) + 20, function()
		state.ticking = false
		if alive(state) then
			state.cx:render()
			tick(state)
		end
	end)
end

local function apply_player(state, player)
	if type(player) ~= "table" then
		return
	end
	speaker.observe(player)
	state.player = player
	state.anchor_pos = api.position_now(player)
	state.anchor_ms = tern.now()
	state.phase = "ready"
	state.error = nil
	local ids = {}
	if api.has_track(player) then
		table.insert(ids, player.track)
	end
	for _, entry in ipairs(upcoming(player)) do
		table.insert(ids, entry.id)
	end
	fetch_tracks(state, ids)
	ensure_covers(state)
	tick(state)
end

local function refresh(state)
	if not state.session then
		return
	end
	if state.refreshing then
		state.refresh_again = true
		return
	end
	state.refreshing = true
	api.request(state.session, "GET", "/api/player", nil, function(reply)
		state.refreshing = false
		if not alive(state) then
			return
		end
		if reply.ok then
			apply_player(state, reply.data)
		else
			failed(state, reply)
		end
		render(state)
		if state.refresh_again then
			state.refresh_again = false
			refresh(state)
		end
	end)
end

-- PocketBase realtime: the stream announces a client id, the subscription is
-- posted separately, and every change of the user's playback record arrives
-- as an event named after the subscription.
local function connect(state)
	local session = state.session
	if not session then
		return
	end
	state.stream_gen += 1
	local gen = state.stream_gen
	local function current(): boolean
		return gen == state.stream_gen and state.session == session and alive(state)
	end

	api.sse(session, "GET", "/api/realtime", nil, current, function(name, payload)
		if name == "PB_CONNECT" then
			local ok, message = pcall(tern.json.decode, payload)
			if not ok or type(message) ~= "table" or type(message.clientId) ~= "string" then
				return
			end
			api.request(session, "POST", "/api/realtime", {
				clientId = message.clientId,
				subscriptions = { "playback_state/*" },
			}, function(reply)
				if not current() then
					return
				end
				if reply.ok then
					state.retry_ms = 1000
					state.offline = false
					refresh(state)
				else
					failed(state, reply)
					render(state)
				end
			end)
		elseif name:sub(1, 15) == "playback_state/" then
			refresh(state)
		end
	end, function(r, status)
		if not current() then
			return
		end
		if status == 401 then
			sign_out(state, "Melody Manager no longer accepts the saved session.")
			render(state)
			return
		end
		if r.error and not r.timed_out then
			if state.player then
				state.offline = true
			else
				state.phase = "error"
				state.error = r.error
			end
			render(state)
		end
		local delay = if r.timed_out then 0 else state.retry_ms
		state.retry_ms = math.min(state.retry_ms * 2, RETRY_MAX_MS)
		tern.timer(delay, function()
			if current() then
				connect(state)
			end
		end)
	end)
end

local start

function watch_session(state)
	if state.watching_session then
		return
	end
	state.watching_session = true
	tern.timer(SESSION_POLL_MS, function()
		state.watching_session = false
		if not alive(state) or state.phase ~= "signed_out" then
			return
		end
		local session = api.load_session()
		if session and session.token ~= state.rejected_token then
			start(state)
			render(state)
		else
			watch_session(state)
		end
	end)
end

local function device_changed(state)
	state.devices = speaker.devices
	render(state)
end

function start(state)
	local session = api.load_session()
	if not session or session.token == state.rejected_token then
		state.session = nil
		state.phase = "signed_out"
		watch_session(state)
		return
	end
	state.session = session
	state.retry_ms = 1000
	state.phase = if state.player then "ready" else "connecting"
	state.error = nil
	connect(state)
	speaker.attach(state, session, function()
		device_changed(state)
	end)
	state.devices = speaker.devices
end

local function order(state, path: string, body: any?, label: string)
	if not state.session then
		return
	end
	api.request(state.session, "POST", "/api/player/" .. path, body or {}, function(reply)
		if not alive(state) then
			return
		end
		if reply.ok then
			apply_player(state, reply.data)
		else
			failed(state, reply, label)
		end
		render(state)
	end)
end

local function toggle(state)
	local p = state.player
	if not api.has_track(p) then
		return
	end
	if p.playing then
		order(state, "pause", nil, "Could not pause")
	else
		order(state, "resume", nil, "Could not resume")
	end
end

local function seek_to(state, position: number)
	local p = state.player
	local track = p and state.tracks[p.track]
	if not track or track.duration <= 0 then
		return
	end
	position = math.clamp(position, 0, track.duration)
	state.anchor_pos = position
	state.anchor_ms = tern.now()
	order(state, "seek", { position = position }, "Could not seek")
end

local function active_devices(state): { any }
	local out = {}
	local active = {}
	for _, id in ipairs(state.player and state.player.devices or {}) do
		active[id] = true
	end
	for _, device in ipairs(state.devices or {}) do
		if active[device.id] then
			table.insert(out, device)
		end
	end
	return out
end

local function volume(state): number?
	for _, device in ipairs(active_devices(state)) do
		if type(device.volume) == "number" then
			return device.volume
		end
	end
	return nil
end

local function set_volume(state, level: number)
	level = math.clamp(math.floor(level + 0.5), 0, 100)
	for _, device in ipairs(active_devices(state)) do
		device.volume = level
		api.request(state.session, "POST", "/api/devices/" .. api.encode(device.id) .. "/volume", { volume = level }, function(reply)
			if alive(state) and not reply.ok then
				failed(state, reply, "Could not set the volume of " .. tostring(device.name))
			end
		end)
	end
end

local function usable_devices(state): { any }
	local out = {}
	for _, device in ipairs(state.devices or {}) do
		if device.usable ~= false then
			table.insert(out, device)
		end
	end
	return out
end

local function playing_on(state, id: string): boolean
	return table.find(state.player and state.player.devices or {}, id) ~= nil
end

local function move_to(state, id: string)
	order(state, "devices", { deviceIds = { id } }, "Could not move playback")
end

local function set_member(state, id: string, member: boolean)
	local name = id
	for _, device in ipairs(state.devices or {}) do
		if device.id == id then
			name = tostring(device.name)
		end
	end
	if member then
		order(state, "join", { deviceId = id }, "Could not add " .. name)
	else
		order(state, "leave", { deviceId = id }, "Could not remove " .. name)
	end
end

local function open_device_menu(state, open: boolean)
	state.device_menu = open
	state.device_active = nil
	if not open then
		return
	end
	local devices = usable_devices(state)
	for _, device in devices do
		if playing_on(state, device.id) then
			state.device_active = "on:" .. device.id
			return
		end
	end
	if devices[1] then
		state.device_active = "on:" .. devices[1].id
	end
end

local function step_device_menu(state, delta: number)
	local devices = usable_devices(state)
	if #devices == 0 then
		return
	end
	local index = 0
	for i, device in devices do
		if "on:" .. device.id == state.device_active then
			index = i
		end
	end
	index = math.clamp(index + delta, 1, #devices)
	state.device_active = "on:" .. devices[index].id
end

local function queue_entry(state, pos: number?): any
	for _, entry in ipairs(upcoming(state.player)) do
		if entry.pos == pos then
			return entry
		end
	end
	return nil
end

local play_result

-- Plays the selected row; false when nothing played (an album result opens instead).
local function activate(state): boolean
	if in_search(state) then
		return play_result(state)
	elseif state.sheet == "queue" then
		local entry = queue_entry(state, state.queue_sel)
		if entry then
			order(state, "skip", { trackId = entry.id }, "Could not skip")
			return true
		end
	end
	return false
end

-- The search results in list order: albums first, then tracks.
local function results(state): { { kind: string, id: string, node: string } }
	local out = {}
	local found = state.results
	if not found then
		return out
	end
	for _, album in found.albums do
		table.insert(out, { kind = "album", id = album.id, node = view.result_id("album", album.id) })
	end
	for _, track in found.tracks do
		table.insert(out, { kind = "track", id = track.id, node = view.result_id("track", track.id) })
	end
	return out
end

-- The rows of the search sheet: the open album's tracks, else the search results.
local function rows(state): { { kind: string, id: string, node: string } }
	local album = state.album
	if not album then
		return results(state)
	end
	local out = {}
	for _, track in album.tracks or {} do
		table.insert(out, { kind = "track", id = track.id, node = view.album_track_id(track.id) })
	end
	return out
end

local function selected_result(state): any
	local list = rows(state)
	local sel = if state.album then state.album.sel else state.search_sel
	for _, entry in list do
		if entry.node == sel then
			return entry
		end
	end
	return list[1]
end

-- Shows an album's tracks in the search sheet without playing anything.
local function open_album(state, album)
	local opened = { id = album.id, name = album.name, artists = album.artists, year = album.year }
	state.album = opened
	ensure_cover(state, album.id)
	search.album_tracks(state.session, album.id, function(tracks, reply)
		if state.album ~= opened or not alive(state) then
			return
		end
		if tracks then
			for _, track in tracks do
				state.tracks[track.id] = state.tracks[track.id] or track
			end
			opened.tracks = tracks
		elseif reply then
			opened.error = reply.error
			failed(state, reply)
		end
		render(state)
	end)
end

local function show_results(state, library: search.Library)
	local found = search.filter(library, state.query)
	for _, track in found.tracks do
		state.tracks[track.id] = state.tracks[track.id] or track
	end
	state.results, state.searching, state.search_error = found, false, nil
	state.search_sel = nil
	ensure_covers(state)
end

-- Filters the library in memory. The library answers at once once loaded; only a load waits.
local function run_search(state)
	if not state.session then
		return
	end
	if state.awaiting_library then
		state.searching = state.query:match("%S") ~= nil
		return
	end
	local answered = false
	state.awaiting_library = true
	search.library(state.session, function(library, reply)
		answered = true
		state.awaiting_library = false
		if not alive(state) then
			return
		end
		if state.query:match("^%s*$") then
			state.results, state.searching, state.search_error = nil, false, nil
		elseif library then
			show_results(state, library)
		else
			state.searching = false
			state.search_error = reply and reply.error
			if reply then
				failed(state, reply)
			end
		end
		render(state)
	end)
	if not answered and state.query:match("%S") then
		state.searching = true
	end
end

-- The field redraws on every key; the results, which remount the list and fetch art, wait for a pause.
local function schedule_search(state)
	state.search_gen = (state.search_gen or 0) + 1
	if state.query:match("^%s*$") then
		run_search(state)
		return
	end
	local gen = state.search_gen
	tern.timer(RESULTS_DELAY_MS, function()
		if gen == state.search_gen and alive(state) then
			run_search(state)
		end
	end)
end

local function utf16_len(text: string): number
	local units = 0
	for _, code in utf8.codes(text) do
		units += if code > 0xFFFF then 2 else 1
	end
	return units
end

-- The byte where UTF-16 offset `units` starts (one past the end at the end).
local function byte_at(text: string, units: number): number
	local seen = 0
	for at, code in utf8.codes(text) do
		if seen >= units then
			return at
		end
		seen += if code > 0xFFFF then 2 else 1
	end
	return #text + 1
end

local function set_query(state, query: string, cursor: number?)
	state.anchor = nil
	state.cursor = math.clamp(cursor or utf16_len(query), 0, utf16_len(query))
	if query == state.query then
		return
	end
	state.query = query
	state.album = nil
	schedule_search(state)
end

-- Replaces UTF-16 range `from`..`to` of the query with `text` and puts the caret at `cursor`.
local function splice_query(state, from: number, to: number, text: string, cursor: number)
	local q = state.query
	set_query(state, q:sub(1, byte_at(q, from) - 1) .. text .. q:sub(byte_at(q, to)), cursor)
end

local function before_caret(state): string
	return state.query:sub(1, byte_at(state.query, state.cursor) - 1)
end

local function after_caret(state): string
	return state.query:sub(byte_at(state.query, state.cursor))
end

local function drop_last_char(text: string): string
	local last = utf8.offset(text, -1)
	return if last then text:sub(1, last - 1) else ""
end

local function first_char(text: string): string
	local second = utf8.offset(text, 2)
	return if second then text:sub(1, second - 1) else text
end

local CARET_KEYS = { left = true, right = true, home = true, ["end"] = true }

-- Edits the query from a key while the field has the focus; false for keys it doesn't take.
-- Shift with the caret keys and ⌃A select; typing or deleting replaces the selection.
local function edit_query(state, key): boolean
	local name = key.name
	local selected = state.anchor ~= nil and state.anchor ~= state.cursor
	local lo = if selected then math.min(state.anchor, state.cursor) else state.cursor
	local hi = if selected then math.max(state.anchor, state.cursor) else state.cursor
	if (key.ctrl or key.meta) and name == "a" then
		state.anchor, state.cursor = 0, utf16_len(state.query)
		return true
	end
	if CARET_KEYS[name] then
		local head, tail = before_caret(state), after_caret(state)
		local target
		if name == "home" then
			target = 0
		elseif name == "end" then
			target = utf16_len(state.query)
		elseif selected and not key.shift then
			target = if name == "left" then lo else hi
		elseif name == "left" then
			target = utf16_len(drop_last_char(head))
		else
			target = state.cursor + utf16_len(first_char(tail))
		end
		if key.shift then
			state.anchor = state.anchor or state.cursor
		else
			state.anchor = nil
		end
		state.cursor = target
		return true
	end
	if name == "backspace" or name == "delete" then
		if selected then
			splice_query(state, lo, hi, "", lo)
			return true
		end
		local head, tail = before_caret(state), after_caret(state)
		if name == "delete" then
			set_query(state, head .. tail:sub(#first_char(tail) + 1), state.cursor)
		else
			head = if key.ctrl or key.alt then head:gsub("%s*[^%s]*$", "") else drop_last_char(head)
			set_query(state, head .. tail, utf16_len(head))
		end
		return true
	end
	local text = if name == "paste" then key.text else (not key.ctrl and not key.alt and not key.meta and key.text)
	if type(text) ~= "string" or text == "" then
		return false
	end
	text = text:gsub("[\r\n\t]+", " ")
	splice_query(state, lo, hi, text, lo + utf16_len(text))
	return true
end

local function focus(state, cx, typing: boolean)
	state.typing = typing
	cx:frame({ { "focus", if typing then view.SEARCH_ID else tern.json.null } })
end

local function open_sheet(state, cx, kind: string?)
	if state.typing and kind ~= "search" then
		focus(state, cx, false)
	end
	state.sheet = kind
	state.album = nil
	if kind == "search" then
		run_search(state)
		-- The field has to be drawn before it can take the focus.
		cx:render()
		focus(state, cx, true)
	end
end

-- Plays `ids` where the music already plays, or on this Tern when it plays nowhere.
local function play_tracks(state, ids: { string })
	if #ids == 0 or not state.session then
		return
	end
	local devices = state.player and state.player.devices or {}
	if #devices > 0 or not speaker.id then
		order(state, "play", { tracks = ids }, "Could not play")
		return
	end
	api.request(state.session, "POST", "/api/player/devices", { deviceIds = { speaker.id } }, function(reply)
		if not alive(state) then
			return
		end
		if reply.ok then
			order(state, "play", { tracks = ids }, "Could not play")
		else
			failed(state, reply, "Could not play on this Tern")
			render(state)
		end
	end)
end

local function ids_of(tracks: { any }): { string }
	local ids = table.create(#tracks)
	for i, track in tracks do
		ids[i] = track.id
	end
	return ids
end

-- Plays the selected track and the rest of its list after it. An album result opens instead;
-- false when nothing played.
function play_result(state): boolean
	local entry = selected_result(state)
	if not entry or not state.session then
		return false
	end
	if entry.kind == "album" then
		for _, album in state.results.albums do
			if album.id == entry.id then
				open_album(state, album)
			end
		end
		return false
	end
	-- From the chosen track on, as the CLI plays a list: the rest of the list follows.
	local tracks = if state.album then state.album.tracks or {} else state.results.tracks
	local ids = {}
	local start = 1
	for i, track in tracks do
		if track.id == entry.id then
			start = i
		end
	end
	for i = start, #tracks do
		table.insert(ids, tracks[i].id)
	end
	for i = 1, start - 1 do
		table.insert(ids, tracks[i].id)
	end
	play_tracks(state, ids)
	return true
end

-- Queues the selection, or the open album with `whole_album`, right after the current track;
-- an album keeps its order.
local function add_result(state, whole_album: boolean?)
	local entry = selected_result(state)
	if not state.session or not (entry or whole_album) then
		return
	end
	local function add_all(ids: { string }, index: number)
		if index < 1 then
			state.cx:toast("success", if #ids == 1 then "Plays next" else #ids .. " tracks play next")
			return
		end
		api.request(state.session, "POST", "/api/player/add", { trackId = ids[index] }, function(reply)
			if not alive(state) then
				return
			end
			if reply.ok then
				apply_player(state, reply.data)
				render(state)
				add_all(ids, index - 1)
			else
				failed(state, reply, "Could not add to the queue")
				render(state)
			end
		end)
	end
	if whole_album then
		local ids = ids_of(state.album.tracks or {})
		if #ids > 0 then
			add_all(ids, #ids)
		end
		return
	end
	if entry.kind == "track" then
		add_all({ entry.id }, 1)
		return
	end
	search.album_tracks(state.session, entry.id, function(tracks, reply)
		if not alive(state) then
			return
		end
		if tracks then
			add_all(ids_of(tracks), #tracks)
		elseif reply then
			failed(state, reply, "Could not open the album")
			render(state)
		end
	end)
end

local function move_selection(state, delta: number)
	if in_search(state) then
		local list = rows(state)
		if #list == 0 then
			return
		end
		local sel = if state.album then state.album.sel else state.search_sel
		local index = 1
		for i, entry in list do
			if entry.node == sel then
				index = i
			end
		end
		local node = list[math.clamp(index + delta, 1, #list)].node
		if state.album then
			state.album.sel = node
		else
			state.search_sel = node
		end
		return
	end
	local entries = upcoming(state.player)
	if #entries == 0 then
		return
	end
	local index = 0
	for i, entry in ipairs(entries) do
		if entry.pos == state.queue_sel then
			index = i
		end
	end
	index = math.clamp(index + delta, 1, #entries)
	state.queue_sel = entries[index].pos
end

tern.block.define("player", {
	font = "sans",
	-- Tern's own selection in the search field: a selection replaced or deleted arrives as one `edit`.
	features = { "edit" },

	init = function(cx, _args, saved)
		local state = {
			pane = cx.pane,
			cx = cx,
			phase = "connecting",
			query = if type(saved) == "table" and type(saved.query) == "string" then saved.query else "",
			typing = false,
			tracks = {},
			pending_tracks = {},
			covers = {},
			pending_covers = {},
			cover_queue = {},
			cover_fetches = 0,
			anchor_pos = 0,
			anchor_ms = 0,
			stream_gen = 0,
			retry_ms = 1000,
		}
		state.cursor = utf16_len(state.query)
		start(state)
		return state
	end,

	unmount = function(state)
		state.closed = true
		state.stream_gen += 1
		speaker.detach(state)
	end,

	view = function(state, cx)
		return view.render(state, cx, {
			position = live_position(state),
			upcoming = upcoming(state.player),
			volume = volume(state),
			active = active_devices(state),
			self_id = speaker.id,
			problem = speaker.problem,
			search_sel = if state.search_sel then state.search_sel else (results(state)[1] or {}).node,
		})
	end,

	title = function(state)
		local p = state.player
		local track = p and state.tracks[p.track]
		if not api.has_track(p) or not track then
			return "Melody"
		end
		return if track.artists ~= "" then track.title .. " — " .. track.artists else track.title
	end,

	key = function(state, key, cx)
		local name = key.name
		if state.typing and state.phase == "ready" then
			if name == "escape" then
				open_sheet(state, cx, nil)
			elseif name == "enter" then
				if activate(state) then
					open_sheet(state, cx, nil)
				elseif state.album then
					focus(state, cx, false)
				end
			elseif name == "up" or name == "down" then
				move_selection(state, if name == "up" then -1 else 1)
			elseif name == "tab" then
				focus(state, cx, false)
			else
				return edit_query(state, key)
			end
			return true
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		if state.phase ~= "ready" then
			if name == "enter" or name == "r" then
				start(state)
				return true
			end
			return false
		end
		if state.device_menu then
			if name == "escape" or name == "d" then
				open_device_menu(state, false)
			elseif name == "up" or name == "k" or name == "down" or name == "j" then
				step_device_menu(state, if name == "up" or name == "k" then -1 else 1)
			elseif name == "enter" then
				local id = state.device_active and state.device_active:match("^on:(.+)$")
				open_device_menu(state, false)
				if id then
					move_to(state, id)
				end
			end
			return true
		end
		if name == "d" then
			open_device_menu(state, true)
		elseif name == "/" or (name == "tab" and in_search(state)) then
			open_sheet(state, cx, "search")
		elseif name == "q" then
			open_sheet(state, cx, if state.sheet == "queue" then nil else "queue")
		elseif state.album and (name == "escape" or name == "backspace") then
			state.album = nil
		elseif name == "escape" and state.sheet then
			open_sheet(state, cx, nil)
		elseif in_search(state) and name == "a" then
			add_result(state)
		elseif name == "space" then
			toggle(state)
		elseif name == "n" then
			order(state, "next", nil, "Could not skip to the next track")
		elseif name == "p" then
			order(state, "previous", nil, "Could not go back")
		elseif name == "left" or name == "right" then
			seek_to(state, live_position(state) + (if name == "left" then -SEEK_STEP else SEEK_STEP))
		elseif name == "+" or name == "=" or name == "-" then
			local level = volume(state)
			if not level then
				return false
			end
			set_volume(state, level + (if name == "-" then -VOLUME_STEP else VOLUME_STEP))
		elseif name == "s" then
			if state.player then
				order(state, "shuffle", { shuffle = not state.player.shuffle }, "Could not change shuffle")
			end
		elseif name == "r" then
			if state.player then
				order(state, "repeat", { ["repeat"] = REPEAT_NEXT[state.player["repeat"]] or "all" }, "Could not change repeat")
			end
		elseif state.sheet and (name == "up" or name == "k") then
			move_selection(state, -1)
		elseif state.sheet and (name == "down" or name == "j") then
			move_selection(state, 1)
		elseif state.sheet and name == "enter" then
			if activate(state) then
				open_sheet(state, cx, nil)
			end
		else
			return false
		end
		return true
	end,

	event = function(state, ev, cx)
		if ev.ev == "change" and type(ev.id) == "string" and type(ev.value) == "number" then
			if ev.id:sub(-8) == ".seekbar" then
				seek_to(state, ev.value)
			elseif ev.id:sub(-10) == ".volumebar" then
				set_volume(state, ev.value)
			end
			return
		end
		if ev.ev == "edit" and ev.id == view.SEARCH_ID then
			if ev.len == utf16_len(state.query) and type(ev.from) == "number" and type(ev.to) == "number" then
				splice_query(state, ev.from, ev.to, if type(ev.text) == "string" then ev.text else "", tonumber(ev.cursor) or ev.from)
			end
			return
		end
		if ev.ev == "focus" and ev.id == view.SEARCH_ID then
			focus(state, cx, true)
			return
		end
		local menu = type(ev.id) == "string" and ev.id:sub(-11) == ".devicemenu"
		if menu and ev.ev == "toggle" then
			open_device_menu(state, ev.open == true)
			return
		end
		if menu and ev.ev == "action" and type(ev.act) == "string" then
			state.device_menu = false
			local kind, id = ev.act:match("^(%a+):(.+)$")
			if kind == "on" then
				move_to(state, id)
			elseif kind == "also" then
				set_member(state, id, ev.checked == true)
			end
			return
		end
		local lists = { [view.QUEUE_ID] = true, [view.RESULTS_ID] = true, [view.ALBUM_ID] = true }
		if (ev.ev == "select" or ev.ev == "activate") and lists[ev.id] then
			if ev.id == view.RESULTS_ID then
				state.search_sel = ev.item
			elseif ev.id == view.ALBUM_ID then
				if state.album then
					state.album.sel = ev.item
				end
			else
				state.queue_sel = tonumber(type(ev.item) == "string" and ev.item:match("%.q(%d+)$"))
			end
			if ev.ev == "activate" then
				if activate(state) then
					open_sheet(state, cx, nil)
				elseif state.typing then
					focus(state, cx, false)
				end
			end
			return
		end
		if ev.ev ~= "action" then
			return
		end
		local act = ev.act
		if act == "clear" then
			set_query(state, "")
			focus(state, cx, true)
		elseif act == "retry" then
			start(state)
		elseif act == "search" then
			open_sheet(state, cx, "search")
		elseif act == "queue" then
			open_sheet(state, cx, "queue")
		elseif act == "close" then
			open_sheet(state, cx, nil)
		elseif act == "album-back" then
			state.album = nil
		elseif act == "album-play" and state.album then
			play_tracks(state, ids_of(state.album.tracks or {}))
			open_sheet(state, cx, nil)
		elseif act == "album-next" and state.album then
			add_result(state, true)
		elseif act == "toggle" then
			toggle(state)
		elseif act == "next" then
			order(state, "next", nil, "Could not skip to the next track")
		elseif act == "previous" then
			order(state, "previous", nil, "Could not go back")
		elseif act == "shuffle" and state.player then
			order(state, "shuffle", { shuffle = not state.player.shuffle }, "Could not change shuffle")
		elseif act == "repeat" and state.player then
			order(state, "repeat", { ["repeat"] = REPEAT_NEXT[state.player["repeat"]] or "all" }, "Could not change repeat")
		end
	end,

	save = function(state)
		return { query = state.query }
	end,
})
