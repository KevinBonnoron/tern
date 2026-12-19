local api = require("./api")

-- The same tables tern.ui's builders return, without their argument checks: those cost tens of
-- microseconds a node, and the view is rebuilt on every key typed in the search.
local ui = {}

function ui.node(kind: string, props: { [string]: any }?, children: { any }?)
	return { k = kind, p = props, c = children }
end

function ui.span(t: string, s: string?)
	return { t = t, s = s }
end

function ui.button(text: string, props: { [string]: any }?)
	local p = props or {}
	p.text = text
	return { k = "button", p = p }
end

function ui.col(children: { any })
	return { k = "col", p = { gap = "sm" }, c = children }
end

local view = {}

-- Pane widths in cells from which the device and volume sit beside the transport.
local INLINE_COLS = 80
local MEASURE_PX = 680
local MAX_COVER = 560
local MIN_COVER = 120

view.SEARCH_ID = "layer.sheet.search"
view.QUEUE_ID = "layer.sheet.queue"
view.RESULTS_ID = "layer.sheet.results"
view.ALBUM_ID = "layer.sheet.album"

function view.album_track_id(id: string): string
	return view.ALBUM_ID .. ".t_" .. id
end

function view.result_id(kind: string, id: string): string
	return view.RESULTS_ID .. (if kind == "album" then ".a_" else ".t_") .. id
end

local DEVICE_ICONS = {
	browser = "globe",
	mobile = "vibrate",
	desktop = "monitor",
	cli = "terminal",
}

local DEVICE_KINDS = {
	browser = "Browser",
	mobile = "Phone",
	desktop = "Desktop",
	cli = "Terminal",
}

local function host_of(state): string
	local server = state.session and state.session.server or ""
	return server:match("^%a+://([^/]+)") or server
end

local function plural(n: number, one: string, many: string): string
	return n .. " " .. (if n == 1 then one else many)
end

local function cover(state, track, size: number)
	local blob = track and track.album_id and state.covers[track.album_id]
	if blob then
		return ui.node("image", {
			key = "art",
			role = "melody.cover",
			blob = blob,
			alt = track.album or track.title,
			w = size,
			h = size,
		})
	end
	return ui.node("col", { key = "art", role = "melody.nocover", min = { w = size .. "px", h = size .. "px" } }, {
		ui.node("icon", { key = "ic", name = "wave" }),
	})
end

local function device_menu(state, d, compact: boolean?)
	local playing = {}
	for _, id in ipairs(state.player and state.player.devices or {}) do
		playing[id] = true
	end
	local items = { { header = "Play on" } }
	local also = {}
	local usable = 0
	for _, device in ipairs(state.devices or {}) do
		local here = playing[device.id] == true
		local off = if device.usable == false then "Unavailable" else nil
		local details = { if device.id == d.self_id then "This Tern" else DEVICE_KINDS[device.type] or "Device" }
		if off then
			table.insert(details, "unavailable")
		elseif here then
			table.insert(details, "playing")
		end
		if type(device.volume) == "number" then
			table.insert(details, device.volume .. "%")
		end
		table.insert(items, {
			id = "on:" .. device.id,
			label = tostring(device.name or device.id),
			icon = DEVICE_ICONS[device.type] or "broadcast",
			detail = table.concat(details, " · "),
			radio = "device",
			checked = here,
			disabled = off,
		})
		if not off then
			usable += 1
			table.insert(also, {
				id = "also:" .. device.id,
				label = tostring(device.name or device.id),
				checked = here,
			})
		end
	end
	if #items == 1 then
		table.insert(items, { id = "none", label = "No device is connected", disabled = true })
	end
	if usable > 1 then
		table.insert(items, "-")
		table.insert(items, { id = "group", label = "Play on several", icon = "layers", items = also })
	end
	if d.problem then
		table.insert(items, "-")
		table.insert(items, { id = "problem", label = d.problem, icon = "warn", disabled = true })
	end

	local names = {}
	local icon = "broadcast"
	for _, device in ipairs(d.active) do
		table.insert(names, tostring(device.name))
		icon = DEVICE_ICONS[device.type] or icon
	end
	return ui.node("menu", {
		key = "devicemenu",
		text = if compact then nil elseif #names > 0 then table.concat(names, ", ") else "Choose a device",
		icon = icon,
		trigger = "quiet",
		size = "sm",
		caret = true,
		title = (if #names > 0 then "Playing on " .. table.concat(names, ", ") else "Where it plays") .. "  D",
		items = items,
		open = state.device_menu == true,
		active = state.device_active,
	})
end

local function notices(state, d)
	local badges = {}
	if d.problem then
		table.insert(badges, ui.node("badge", { key = "device", text = "Tern can't play", tone = "warning", title = d.problem }))
	end
	if state.offline then
		table.insert(badges, ui.node("badge", { key = "offline", text = "Reconnecting", tone = "warning" }))
	end
	if #badges == 0 then
		return nil
	end
	return ui.node("row", { key = "notices", gap = "sm", role = "melody.notices" }, badges)
end

local function volume(d)
	local level = d.volume
	return ui.node("slider", {
		key = "volumebar",
		role = "melody.volume",
		min = 0,
		max = 100,
		step = 1,
		unit = "%",
		value = level or 0,
		title = "Volume  − +",
		disabled = if level then nil else "No device to set the volume of",
	})
end

local function headline(track)
	if not track then
		return { ui.node("skeleton", { key = "title", shape = "text", lines = 2 }) }
	end
	local lines = {
		ui.node("text", { key = "title", role = "melody.title", spans = { ui.span(track.title, "strong") }, title = track.title }),
	}
	local meta = {}
	if track.artists ~= "" then
		table.insert(meta, ui.span(track.artists))
	end
	if track.album then
		table.insert(meta, ui.span((if #meta > 0 then " · " else "") .. track.album, "muted"))
	end
	if #meta > 0 then
		table.insert(lines, ui.node("text", { key = "meta", role = "melody.meta", spans = meta }))
	end
	return lines
end

local function progress(state, d)
	local track = state.tracks[state.player.track]
	local duration = track and track.duration or 0
	return ui.node("row", { key = "progress", gap = "md", align = "center", role = "melody.progress" }, {
		ui.node("text", { key = "at", role = "melody.time", spans = { ui.span(api.clock(d.position), "mono") } }),
		ui.node("col", { key = "bar", grow = 1, basis = 0 }, {
			ui.node("slider", {
				key = "seekbar",
				role = "melody.seek",
				min = 0,
				max = math.max(duration, 1),
				step = 1,
				value = d.position,
				disabled = if duration > 0 then nil else true,
			}),
		}),
		ui.node("text", {
			key = "total",
			role = "melody.time",
			spans = { ui.span(if duration > 0 then api.clock(duration) else "--:--", "mono") },
		}),
	})
end

local function transport(state)
	local p = state.player
	local playable = api.has_track(p)
	local repeat_mode = p["repeat"] or "none"
	return ui.node("row", { key = "buttons", gap = "sm", align = "center", basis = "content", role = "melody.transport" }, {
		ui.button("", {
			key = "shuffle",
			icon = "swap",
			variant = "quiet",
			title = if p.shuffle then "Shuffle on  S" else "Shuffle off  S",
			on = p.shuffle == true,
			actions = { click = "shuffle" },
		}),
		ui.button("", {
			key = "prev",
			icon = "frame-prev",
			variant = "quiet",
			title = "Previous  P",
			disabled = not playable,
			actions = { click = "previous" },
		}),
		ui.button("", {
			key = "play",
			role = "melody.play",
			icon = if p.playing then "pause" else "play",
			variant = "primary",
			title = if p.playing and p.waiting then "Loading" elseif p.playing then "Pause  Space" else "Play  Space",
			busy = p.playing == true and p.waiting == true,
			disabled = not playable,
			actions = { click = "toggle" },
		}),
		ui.button("", {
			key = "next",
			icon = "frame-next",
			variant = "quiet",
			title = "Next  N",
			disabled = not playable,
			actions = { click = "next" },
		}),
		ui.button(if repeat_mode == "one" then "1" else "", {
			key = "repeat",
			icon = "repeat",
			variant = "quiet",
			title = "Repeat " .. (if repeat_mode == "none" then "off" else repeat_mode) .. "  R",
			on = repeat_mode ~= "none",
			actions = { click = "repeat" },
		}),
	})
end

local function panels(d)
	return ui.node("row", { key = "panels", gap = "xs", align = "center", role = "melody.panels" }, {
		ui.button("", { key = "search", icon = "search", variant = "quiet", title = "Search  /", actions = { click = "search" } }),
		ui.button("", {
			key = "queue",
			icon = "list",
			variant = "quiet",
			title = "Up next (" .. #d.upcoming .. ")  Q",
			actions = { click = "queue" },
		}),
	})
end

-- The device picker, the volume and the panel buttons beside the transport, or under it when the row is too narrow.
local function controls(state, d, inline: boolean)
	local right = { panels(d), volume(d) }
	if inline then
		return ui.node("row", { key = "transport", gap = "md", align = "center", role = "melody.controls" }, {
			ui.node("row", { key = "output", grow = 1, basis = 0, min = { w = 0 } }, { device_menu(state, d) }),
			transport(state),
			ui.node("row", { key = "level", gap = "sm", align = "center", grow = 1, basis = 0, justify = "end", min = { w = 0 } }, right),
		})
	end
	return ui.node("col", { key = "transport", gap = "sm", role = "melody.controls" }, {
		transport(state),
		ui.node("row", { key = "extra", gap = "md", align = "center", justify = "between" }, {
			ui.node("row", { key = "output", grow = 1, basis = 0, min = { w = 0 } }, { device_menu(state, d, true) }),
			ui.node("row", { key = "level", gap = "sm", align = "center" }, right),
		}),
	})
end

local function now_playing(state, cx, d)
	local track = state.tracks[state.player.track]
	local cols, rows = cx.cols or 80, cx.rows or 40
	local inline = cols >= INLINE_COLS
	local player = ui.node("col", { key = "player", gap = "sm" }, { progress(state, d), controls(state, d, inline) })
	-- About 16px a row and 8px a column; the title, the controls and the padding take about 260px.
	local size = math.min(rows * 16 - (if inline then 260 else 298), cols * 8 - 48, MEASURE_PX, MAX_COVER)
	if size >= MIN_COVER then
		return ui.node("col", { key = "now", gap = "lg", role = "melody.stack" }, {
			cover(state, track, size),
			ui.node("col", { key = "headline", gap = "xs", align = "center", role = "melody.headline" }, headline(track)),
			player,
		})
	end
	return ui.node("col", { key = "now", gap = "md", role = "melody.now" }, {
		ui.node("row", { key = "top", gap = "md", align = "center" }, {
			cover(state, track, 72),
			ui.node("col", { key = "headline", gap = "xs", grow = 1, basis = 0, role = "melody.headline" }, headline(track)),
		}),
		player,
	})
end

local function art_row(state, album: string?, title, sub: string?)
	local text = { ui.node("text", { key = "t", role = "melody.rowtitle", spans = title }) }
	if sub and sub ~= "" then
		table.insert(text, ui.node("text", { key = "s", role = "melody.rowsub", spans = { ui.span(sub, "muted") } }))
	end
	local blob = album and state.covers[album]
	return ui.node("row", { key = "row", gap = "md", align = "center", role = "melody.row" }, {
		ui.node("avatar", {
			key = "art",
			role = "melody.thumb",
			variant = "square",
			size = "lg",
			icon = "wave",
			seed = album or "melody",
			blob = if blob then blob else nil,
		}),
		ui.node("col", { key = "text", gap = "none", grow = 1, basis = 0, min = { w = 0 } }, text),
	})
end

local function duration_of(track)
	return if track and track.duration > 0 then { ui.span(api.clock(track.duration), "muted") } else nil
end

local function queue(state, d)
	local items = {}
	for _, entry in ipairs(d.upcoming) do
		local track = state.tracks[entry.id]
		local title = if track then track.title else "…"
		table.insert(items, ui.node("item", {
			key = "q" .. entry.pos,
			label = title,
			value = duration_of(track),
			disabled = track ~= nil and track.missing == true,
		}, {
			art_row(state, track and track.album_id, { ui.span(title, if track then nil else "muted") }, track and track.artists),
		}))
	end
	return ui.node("list", {
		key = "queue",
		role = "melody.list",
		max = 1,
		selected = if state.queue_sel then view.QUEUE_ID .. ".q" .. state.queue_sel else nil,
		empty = { ui.span("Nothing is queued after this track", "muted") },
	}, items)
end

local function search_results(state, d)
	local items = {}
	local found = state.results
	local playing = state.player and state.player.track
	if found then
		for _, album in found.albums do
			local sub = { "Album" }
			if album.artists ~= "" then
				table.insert(sub, album.artists)
			end
			if album.year then
				table.insert(sub, tostring(album.year))
			end
			table.insert(items, ui.node("item", { key = "a_" .. album.id, label = album.name, value = { ui.span("›", "muted") } }, {
				art_row(state, album.id, { ui.span(album.name) }, table.concat(sub, " · ")),
			}))
		end
		for _, track in found.tracks do
			local sub = track.artists
			if track.album then
				sub = if sub ~= "" then sub .. " · " .. track.album else track.album
			end
			table.insert(items, ui.node("item", { key = "t_" .. track.id, label = track.title, value = duration_of(track) }, {
				art_row(state, track.album_id, { ui.span(track.title, if track.id == playing then "accent" else nil) }, sub),
			}))
		end
	end
	local empty
	if state.search_error then
		empty = { ui.span(state.search_error, "error") }
	elseif state.searching then
		empty = { ui.span("Loading your library…", "muted") }
	else
		empty = { ui.span("Nothing in the library matches", "muted") }
	end
	return ui.node("list", {
		key = "results",
		role = "melody.list",
		max = 1,
		selected = d.search_sel,
		empty = empty,
	}, items)
end

local function search_field(state)
	return ui.node("input", {
		key = "search",
		text = state.query,
		cursor = state.cursor,
		anchor = state.anchor,
		placeholder = "Search your library",
		icon = "search",
		keys = if state.typing then nil else { "/" },
		clear = state.query ~= "",
	})
end

-- An album opened from the search: its tracks to browse, play from or queue.
local function album_page(state, d)
	local album = state.album
	local tracks = album.tracks
	local sub = {}
	if album.artists ~= "" then
		table.insert(sub, album.artists)
	end
	if album.year then
		table.insert(sub, tostring(album.year))
	end
	if tracks then
		local total = 0
		for _, track in tracks do
			total += track.duration
		end
		table.insert(sub, plural(#tracks, "track", "tracks") .. (if total > 0 then " · " .. api.clock(total) else ""))
	end
	local blob = state.covers[album.id]
	local header = ui.node("row", { key = "albumhead", gap = "md", align = "center", role = "melody.albumhead" }, {
		ui.button("", { key = "back", icon = "back", variant = "quiet", size = "sm", title = "Back to the results  Esc", actions = { click = "album-back" } }),
		ui.node("avatar", {
			key = "art",
			role = "melody.albumart",
			variant = "square",
			size = "lg",
			icon = "layers",
			seed = album.id,
			blob = if blob then blob else nil,
		}),
		ui.node("col", { key = "text", gap = "none", grow = 1, basis = 0, min = { w = 0 } }, {
			ui.node("text", { key = "name", role = "melody.albumname", spans = { ui.span(album.name, "strong") } }),
			ui.node("text", { key = "sub", role = "melody.rowsub", spans = { ui.span(table.concat(sub, " · "), "muted") } }),
		}),
		ui.node("row", { key = "actions", gap = "sm", align = "center", role = "melody.albumactions" }, {
			ui.button("", {
				key = "next",
				icon = "plus",
				variant = "quiet",
				title = "Play next",
				disabled = if tracks and #tracks > 0 then nil else true,
				actions = { click = "album-next" },
			}),
			ui.button("", {
				key = "play",
				icon = "play",
				variant = "primary",
				role = "melody.albumplay",
				title = "Play the album",
				disabled = if tracks and #tracks > 0 then nil else true,
				actions = { click = "album-play" },
			}),
		}),
	})

	local items = {}
	local discs = {}
	for _, track in tracks or {} do
		discs[track.disc or 1] = true
	end
	local several = next(discs, next(discs)) ~= nil
	local playing = state.player and state.player.track
	for i, track in tracks or {} do
		local number = if track.number then tostring(track.number) else tostring(i)
		if several then
			number = (track.disc or 1) .. "·" .. number
		end
		local children = {
			ui.node("text", { key = "n", role = "melody.tracknum", spans = { ui.span(number, "muted") } }),
			ui.node("col", { key = "text", gap = "none", grow = 1, basis = 0, min = { w = 0 } }, {
				ui.node("text", { key = "t", role = "melody.rowtitle", spans = { ui.span(track.title, if track.id == playing then "accent" else nil) } }),
				if track.artists ~= "" and track.artists ~= album.artists
					then ui.node("text", { key = "s", role = "melody.rowsub", spans = { ui.span(track.artists, "muted") } })
					else nil,
			}),
		}
		table.insert(items, ui.node("item", { key = "t_" .. track.id, label = track.title, value = duration_of(track) }, {
			ui.node("row", { key = "row", gap = "md", align = "center", role = "melody.row" }, children),
		}))
	end
	local list = ui.node("list", {
		key = "album",
		role = "melody.list",
		max = 1,
		selected = album.sel or (tracks and tracks[1] and view.album_track_id(tracks[1].id)),
		empty = { ui.span(if album.error then album.error elseif tracks then "This album has no tracks" else "Loading the album…", if album.error then "error" else "muted") },
	}, items)
	return header, list
end

local function sheet(state, d)
	local searching = state.sheet == "search"
	local meta
	if not searching then
		meta = if #d.upcoming > 0 then plural(#d.upcoming, "track", "tracks") else nil
	elseif state.results and not state.searching and not state.album then
		meta = plural(#state.results.albums, "album", "albums") .. " · " .. plural(#state.results.tracks, "track", "tracks")
	end
	local children = {
		ui.button("", {
			key = "close",
			icon = "x",
			variant = "quiet",
			size = "sm",
			title = "Close  Esc",
			actions = { click = "close" },
		}),
	}
	if searching and state.album then
		local header, list = album_page(state, d)
		table.insert(children, header)
		table.insert(children, list)
	elseif searching then
		table.insert(children, search_field(state))
		table.insert(children, search_results(state, d))
	else
		table.insert(children, queue(state, d))
	end
	return ui.node("overlay", {
		key = "sheet",
		role = "melody.sheet",
		head = if searching then "Search" else "Up next",
		icon = if searching then "search" else "list",
		meta = meta,
		size = "full",
		modal = true,
		["end"] = "layer.sheet.close",
		actions = { outside = "close" },
	}, children)
end

local function full(node)
	return { main = ui.col({ node }) }
end

function view.render(state, cx, d)
	if state.phase == "signed_out" then
		return full(ui.node("empty", {
			key = "state",
			grow = 1,
			icon = "log-in",
			title = "Not signed in to Melody Manager",
			text = (state.error and state.error .. " " or "")
				.. "Run melody auth login in a terminal; this pane connects once the session is saved.",
		}, {
			ui.button("Retry", { key = "retry", icon = "repeat", keys = { "r" }, actions = { click = "retry" } }),
		}))
	end
	if state.phase == "error" and not state.player then
		return full(ui.node("empty", {
			key = "state",
			grow = 1,
			tone = "error",
			title = "Couldn't reach " .. host_of(state),
			text = state.error,
		}, {
			ui.button("Retry", { key = "retry", icon = "repeat", keys = { "r" }, actions = { click = "retry" } }),
		}))
	end
	if not state.player then
		return full(ui.node("shimmer", { key = "state", text = "Connecting to " .. host_of(state) .. "…" }))
	end
	local now
	if api.has_track(state.player) then
		now = now_playing(state, cx, d)
	else
		now = ui.node("empty", {
			key = "now",
			icon = "wave",
			title = "Nothing is playing",
			text = "Search your library, or start music from another device.",
		}, {
			ui.button("Search", { key = "find", icon = "search", keys = { "/" }, actions = { click = "search" } }),
		})
	end
	local main = { now }
	local notice = notices(state, d)
	if notice then
		table.insert(main, 1, notice)
	end
	return {
		main = ui.node("col", { gap = "lg", role = "melody.page" }, main),
		layer = if state.sheet then ui.col({ sheet(state, d) }) else nil,
	}
end

return view
