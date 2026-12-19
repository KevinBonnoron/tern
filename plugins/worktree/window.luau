local lib = require("./lib")
local workspace = require("./workspace")

local glimpses = { }

tern.on("pane_closed", function(ev)
	glimpses[ev.pane] = nil
end)

local function find_console_pane(cx): number?
	local focused = cx.session:focused()
	local tab = focused and cx.session:tab_of(focused)
	if not tab then
		return nil
	end
	for _, info in ipairs(cx.session:panes()) do
		if info.block == "worktree.console" and cx.session:tab_of(info.pane) == tab then
			return info.pane
		end
	end
	return nil
end

local function open_modal(cx, act: string?, value: string?)
	local existing = find_console_pane(cx)
	if existing ~= nil then
		cx.layout:focus(existing)
		if act then
			cx.session:event(existing, { ev = "action", act = act, value = value })
		end
		return
	end
	local args = { cx:window_key(), act, value }
	local pane = cx:new_block("worktree.console", args, "glimpse")
	if pane then
		glimpses[pane] = true
	else
		cx:toast("error", "Could not open the worktrees block")
	end
end

tern.route.link(function(link, cx)
	local encoded_root, encoded_path = link.url:match("^wtomp://[^/]+/([%w_%-]+)/([%w_%-]+)$")
	if not encoded_root then
		return nil
	end
	local source = link.pane or cx.session:focused()
	local ok, err = pcall(function()
		local root = tern.base64.decode(encoded_root)
		local path = tern.base64.decode(encoded_path)
		workspace.open_omp(cx, root, path, source)
		if source and glimpses[source] and cx.session:pane(source) then
			cx.layout:close(source)
			glimpses[source] = nil
		end
	end)
	if not ok then
		cx:toast("error", "Could not open the worktree’s Omp block", tostring(err))
	end
	return { handled = true }
end)

-- The host block reads only the opening window's agent snapshot.
local OMP_OPEN_PUBLISH_MS = 1500
local function publish_omp_open(ctx)
	local key = ctx:window_key()
	local paths = {}
	-- The agent registry, not a program scan: a running agent's pty often
	-- has bash (or a spawned command) in the foreground, so `program`
	-- oscillates and would miss busy agents. `cx.agents:list()` names every
	-- agent pane with its cwd regardless of what it's doing right now.
	for _, a in ipairs(ctx.agents:list()) do
		if type(a.cwd) == "string" and a.cwd ~= "" then
			table.insert(paths, a.cwd)
		end
	end
	tern.kv.set("worktree.ompOpen." .. (key ~= "" and key or "0"),
		{ t = os.time(), paths = paths })
end
local function schedule_publish()
	local ok, err = pcall(function()
		tern.timer(OMP_OPEN_PUBLISH_MS, function(ctx)
			local pok, perr = pcall(publish_omp_open, ctx)
			if not pok then
				tern.log.warn("[worktree] omp open publish failed: " .. tostring(perr))
			end
			schedule_publish()
		end)
	end)
	if not ok then
		tern.log.warn("[worktree] omp open publish timer failed: " .. tostring(err))
	end
end
schedule_publish()

tern.command({
	id = "open",
	title = "Open worktrees panel",
	icon = "tree",
	run = function(cx)
		local pane = cx:new_block("worktree.console", { cx:window_key() })
		if pane == nil then
			cx:toast("error", "Could not open the worktrees block")
		end
	end,
})

tern.command({
	id = "modal",
	title = "Open worktrees",
	icon = "tree",
	keys = { "ctrl+alt+shift+q" },
	run = function(cx)
		open_modal(cx)
	end,
})

tern.command({
	id = "new",
	title = "New worktree...",
	icon = "branch",
	run = function(cx)
		open_modal(cx, "new")
	end,
})

tern.command({
	id = "set-git-root",
	title = "Set git repo root...",
	icon = "folder",
	run = function(cx)
		local current = tern.kv.get("worktree.gitRoot")
		cx:prompt({
			placeholder = "Absolute path to the repo (or any directory in it)",
			value = (type(current) == "string" and current) or nil,
			icon = "folder",
			action = "save root",
		}):next(function(answer, _err, next_cx)
			if not answer or answer == "" or not next_cx then
				return
			end
			local p = answer
			if p == "~" or p:sub(1, 2) == "~/" then
				local home = tern.getenv("HOME")
				if not home then
					next_cx:toast("error", "Could not expand ~", "HOME is not set in the Tern app environment")
					return
				end
				p = p == "~" and home or (home .. p:sub(2))
			end
			local root = p:sub(1, 1) == "/" and tern.fs.exists(p) and lib.find_git_root(p)
			if not root then
				next_cx:toast("error", "Not inside a git working tree", p)
				return
			end
			tern.kv.set("worktree.gitRoot", root)
			next_cx:toast("success", "Git repo root set", root)
		end)
	end,
})

tern.command({
	id = "set-location",
	title = "Set default worktrees location...",
	icon = "folder",
	run = function(cx)
		open_modal(cx, "location", "global")
	end,
})

tern.command({
	id = "set-repo-location",
	title = "Set worktrees location for this repo...",
	icon = "folder",
	run = function(cx)
		open_modal(cx, "location", "repo")
	end,
})

tern.command({
	id = "configure-environments",
	title = "Configure worktree environments...",
	icon = "folder",
	run = function(cx)
		open_modal(cx, "environment")
	end,
})

