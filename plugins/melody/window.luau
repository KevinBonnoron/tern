local api = require("./api")

local function session_or_toast(cx): api.Session?
	local session = api.load_session()
	if not session then
		cx:toast("error", "Not signed in to Melody Manager", "Run melody auth login in a terminal")
	end
	return session
end

local function order(session: api.Session, path: string, label: string)
	api.request(session, "POST", "/api/player/" .. path, {}, function(reply, cx)
		if not reply.ok and cx then
			cx:toast("error", label, reply.error)
		end
	end)
end

tern.command({
	id = "open",
	title = "Open player",
	icon = "wave",
	keys = { "ctrl+alt+m" },
	run = function(cx)
		for _, info in ipairs(cx.session:panes()) do
			if info.block == "melody.player" then
				cx.layout:focus(info.pane)
				return
			end
		end
		local pane = cx:new_block("melody.player")
		if pane == nil then
			cx:toast("error", "Could not open the Melody player")
			return
		end
		local ok, why = cx.layout:float(pane, nil, "br", { size = { 0.3, 0.6 } })
		if not ok then
			tern.log.warn("melody: could not float the player: " .. tostring(why))
		end
	end,
})

tern.command({
	id = "toggle",
	title = "Play or pause",
	icon = "play",
	keys = { "ctrl+alt+space" },
	run = function(cx)
		local session = session_or_toast(cx)
		if not session then
			return
		end
		api.request(session, "GET", "/api/player", nil, function(reply, next_cx)
			if not reply.ok then
				if next_cx then
					next_cx:toast("error", "Could not read what Melody Manager plays", reply.error)
				end
				return
			end
			if not api.has_track(reply.data) then
				if next_cx then
					next_cx:toast("info", "Nothing to play")
				end
				return
			end
			if reply.data.playing then
				order(session, "pause", "Could not pause")
			else
				order(session, "resume", "Could not resume")
			end
		end)
	end,
})

tern.command({
	id = "next",
	title = "Next track",
	icon = "frame-next",
	keys = { "ctrl+alt+n" },
	run = function(cx)
		local session = session_or_toast(cx)
		if session then
			order(session, "next", "Could not skip to the next track")
		end
	end,
})

tern.command({
	id = "previous",
	title = "Previous track",
	icon = "frame-prev",
	keys = { "ctrl+alt+p" },
	run = function(cx)
		local session = session_or_toast(cx)
		if session then
			order(session, "previous", "Could not go back")
		end
	end,
})
