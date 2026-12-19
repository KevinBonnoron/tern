-- Host half: repository state, block/lens lifecycle and event handling.

local lib = require("./lib")
local git = require("./git")
local view = require("./view")
local catalog = require("./catalog")
local environment = require("./environment")
local integrations = require("./integrations")
local form = require("./create_form")

local POLL_MS = 10000
local LIVE_TICK_MS = 2000

local registry = { }

local function fresh_state(root: string?)
	return {
		root = root,
		projects = nil,
		errors = { },
		running = false,
		list_token = 0,
		selected = nil,
		confirm = nil,
		loading = false,
		last_sync = nil,
	}
end

local function pane_live(pane: number): boolean
	for _, pane_entry in ipairs(tern.pane.list()) do
		if pane_entry.pane == pane then
			return true
		end
	end
	return false
end

local function rerender(state, cx)
	if state.pane and pane_live(state.pane) then
		cx:render()
	end
end

local function preferred_project(state, projects)
	local best = nil
	for _, project in ipairs(projects) do
		local root = project.root
		local context = state.context or ""
		if root == state.primary_hint or root == state.root then
			return project
		elseif (context == root or context:sub(1, #root + 1) == root .. "/")
				and (not best or #root > #best.root) then
			best = project
		end
	end
	return best or projects[1]
end

local function refresh(state, cx, fetch: boolean?, badges: boolean?)
	if state.loading or state.running then
		return
	end
	local discover = not state.scope_checked or fetch == true
	local scope = state.environment
	if discover then
		scope, state.config_error = environment.discover(state.context, state.primary_hint or state.root)
		state.scope_checked = true
		integrations.clear(state, scope)
	end
	if not state.root and not scope then
		state.projects = nil
		state.selected = nil
		state.errors = state.config_error and { state.config_error } or {}
		rerender(state, cx)
		return
	end
	state.loading = true
	state.fetching = fetch == true
	local token = state.list_token + 1
	state.list_token = token
	rerender(state, cx)
	local function fetch_error(dir, err)
		if token == state.list_token then
			cx:toast("error", "Could not fetch the remotes", if scope then dir .. ": " .. err else err)
		end
	end
	local function listed(projects, errors)
		if token ~= state.list_token then
			return
		end
		if not scope and projects[1] and state.primary_hint ~= projects[1].root then
			state.primary_hint = projects[1].root
			if not state.config_error and state.primary_hint ~= state.root then
				scope, state.config_error = environment.discover(state.context, state.primary_hint)
				if scope then
					integrations.clear(state, scope)
					catalog.load(state.root, scope, fetch == true, fetch_error, listed)
					return
				end
			end
		end
		state.loading = false
		state.fetching = false
		state.last_sync = os.time()
		if state.config_error then
			table.insert(errors, state.config_error)
		end
		state.errors = errors
		state.projects = projects
		if not view.find_row(state, state.selected) then
			local project = preferred_project(state, projects)
			state.selected = project and view.row_id(project.root)
		end
		if (discover or badges) and pane_live(state.pane) then
			integrations.refresh_badges(state, cx, function()
				rerender(state, cx)
			end)
		end
		rerender(state, cx)
	end
	catalog.load(state.root, scope, fetch == true, fetch_error, listed)
end

local function sync_root(state, cx)
	local root = lib.saved_root()
	if not root or root == state.root or state.running then
		return
	end
	state.root = root
	state.primary_hint = nil
	state.scope_checked = false
	state.projects = nil
	state.errors = { }
	state.loading = false
	state.last_sync = nil
	state.selected = nil
	state.confirm = nil
	if state.creation then
		state.creation = nil
		cx:frame({ { "focus", nil } })
	end
	state.list_token = state.list_token + 1
	refresh(state, cx)
end

local function refresh_all()
	for pane, block in pairs(registry) do
		if not pane_live(pane) then
			registry[pane] = nil
		elseif not block.state.running then
			refresh(block.state, block.cx)
		end
	end
end

local function mutation(cx, state, label: string, operation, reload: boolean?, badges: boolean?)
	if state.running then
		return
	end
	state.running = true
	cx:toast("info", label .. "…")
	if state.pane then
		cx:status("working", { msg = label })
	end
	local function done(_, err)
		if not state.running then
			return
		end
		state.running = false
		if state.pane and pane_live(state.pane) then
			cx:status(nil)
		end
		cx:toast(err and "error" or "success", label, err)
		if not state.pane or pane_live(state.pane) then
			if reload ~= false then
				state.loading = false
				refresh(state, cx, false, badges and not err)
			else
				rerender(state, cx)
			end
		end
	end
	local ok, err = pcall(operation, done)
	if not ok then
		done(nil, tostring(err))
	end
end

local function pull_worktree(cx, state, project, w)
	if w.gone then
		return
	end
	mutation(cx, state, "Pulling " .. w.branch, function(cb)
		git.pull(project.root, w, cb)
	end)
end

local function remove_worktree(cx, state, project, w)
	if w.current then
		return
	end
	mutation(cx, state, "Removing " .. w.path, function(cb)
		git.remove(project.root, w, cb)
	end)
end

local function open_path(cx, path: string)
	local ok, err = pcall(function()
		cx:open(path)
	end)
	if not ok then
		cx:toast("error", "Could not open", path)
		tern.log.warn("[worktree] open failed: " .. tostring(err))
	end
end

local function omp_open_for(state, w): boolean?
	local path = git.expand_home(w.path)
	local key = state.window_key or ""
	local open = tern.kv.get("worktree.ompOpen." .. (key ~= "" and key or "0"))
	if type(open) ~= "table" or type(open.paths) ~= "table" then
		return nil
	end
	for _, path_open in ipairs(open.paths) do
		if path_open == path then
			return true
		end
	end
	return nil
end

local function open_omp_worktree(state, cx, project, w)
	local root = project.root
	local path = git.expand_home(w.path)
	local nonce = os.time() .. "-" .. tostring(os.clock())
	local ok, err = pcall(function()
		local url_options = { url = true }
		local repo = tern.base64.encode(git.expand_home(root), url_options)
		local worktree = tern.base64.encode(path, url_options)
		cx:open("wtomp://" .. nonce .. "/" .. repo .. "/" .. worktree)
	end)
	if not ok then
		cx:toast("error", "Could not open an omp for " .. w.path, tostring(err))
		tern.log.warn("[worktree] omp open failed: " .. tostring(err))
	end
end

local function launch_integration(state, cx, entry, target)
	if entry.badge then
		integrations.refresh_badges(state, cx, function()
			rerender(state, cx)
		end)
	elseif target.link then
		local ok, err = pcall(function()
			cx:open(target.link)
		end)
		if not ok then
			cx:toast("error", entry.label, tostring(err))
		elseif entry.refresh then
			refresh(state, cx, false, true)
		end
	else
		mutation(cx, state, entry.label, function(done)
			environment.run(target, done)
		end, entry.refresh, entry.refresh)
	end
end

local function open_confirm_remove(state, project, w)
	if not state.running and not w.current then
		state.confirm = { kind = "remove", project = project, w = w }
	end
end

local function cancel_confirm(state)
	state.confirm = nil
end

local function confirm_remove(state, cx)
	local confirmation = state.confirm
	state.confirm = nil
	if confirmation and confirmation.w then
		remove_worktree(cx, state, confirmation.project, confirmation.w)
	end
end

local function open_new_form(state)
	if state.running or state.creation or not (state.root or state.environment) then
		return
	end
	state.confirm = nil
	local project = view.selected_project(state)
	state.creation = form.open(project and project.root)
end

local function cancel_new_form(state, cx)
	state.creation = nil
	cx:frame({ { "focus", nil } })
end

local function submit_new_form(state, cx)
	if state.running or not state.creation then
		return
	end
	local project = view.creation_project(state)
	local request = form.request(state.creation, project)
	if not request then
		return
	end
	cancel_new_form(state, cx)
	mutation(cx, state, "Creating worktree " .. request.name, function(cb)
		git.create(project.root, request, cb)
	end)
end

local EXAMPLE_BRANCH = "feat/1234-my-change"

local function open_location(state, scope: string?)
	if state.running then
		return
	end
	state.confirm = nil
	if state.creation then
		state.creation.menu = nil
	end
	state.location_edit = { scope = if scope == "repo" then "repo" else "global" }
	local project = if state.creation then view.creation_project(state) else view.selected_project(state)
	state.location_edit.root = project and project.root
end

local function prepare_location(state)
	local edit = state.location_edit
	if not edit then
		return
	end
	local project = if state.creation then view.creation_project(state) else view.selected_project(state)
	edit.root = edit.root or (project and project.root)
	local root = edit.root
	if edit.scope == "repo" and not root then
		edit.text = nil
	elseif edit.text == nil then
		edit.text = lib.location_override(if edit.scope == "repo" then root else nil) or ""
	end
	edit.inherited = if edit.scope == "repo" then (lib.location(nil)) else lib.DEFAULT_LOCATION
	local _, w = view.find_row(state, state.selected)
	local example = (state.creation and form.branch(state.creation))
		or (w and w.branch ~= "" and not w.current and w.branch)
		or EXAMPLE_BRANCH
	edit.vars = {
		name = lib.worktree_name(example),
		branch = example,
		repo = root and (root:match("([^/]+)$") or root),
	}
	edit.preview, edit.error = nil, nil
	if edit.text == nil then
		edit.error = "Waiting for the repository"
		return
	end
	local template = if edit.text == "" then edit.inherited else edit.text
	edit.error = lib.check_location(template)
	if not edit.error and root then
		edit.preview, edit.error = lib.resolve_location(template, root, example)
	end
end

local function close_location(state, cx)
	state.location_edit = nil
	cx:frame({ { "focus", nil } })
end

local function save_location(state, cx)
	prepare_location(state)
	local edit = state.location_edit
	if not edit or edit.text == nil then
		return
	end
	local template = edit.text:match("^%s*(.-)%s*$")
	if template ~= "" and edit.error then
		return
	end
	local root = if edit.scope == "repo" then edit.root else nil
	lib.set_location(root, if template ~= "" then template else nil)
	local label = if root then "Worktrees location for " .. edit.vars.repo else "Default worktrees location"
	cx:toast("success", label .. (if template == "" then " reset" else " saved"), edit.preview or template)
	close_location(state, cx)
end

local function set_location_scope(state, scope: string?)
	local edit = state.location_edit
	if edit and (scope == "global" or (scope == "repo" and edit.root)) then
		edit.scope = scope
		edit.text = nil
	end
end

local function location_key(state, key, cx): boolean
	local edit = state.location_edit
	if key.name == "escape" then
		close_location(state, cx)
	elseif key.name == "enter" then
		save_location(state, cx)
	elseif key.name == "tab" then
		set_location_scope(state, if edit.scope == "repo" then "global" else "repo")
	elseif edit.text == nil or key.ctrl or key.meta then
		return true
	elseif key.name == "backspace" then
		edit.text = edit.text:sub(1, (utf8.offset(edit.text, -1) or 1) - 1)
	elseif key.name == "paste" and type(key.text) == "string" then
		edit.text ..= (key.text:gsub("[\r\n]", ""))
	elseif type(key.text) == "string" and key.text ~= "" then
		edit.text ..= key.text
	end
	return true
end

local function open_menu(state, menu: string?)
	local f = state.creation
	local project = view.creation_project(state)
	f.menu = menu
	f.base_query = ""
	f.menu_active = if menu == "base" then f.base or (project and project.default_base)
		elseif menu == "repo" then project and project.root
		else nil
end

local function choose_repo(state, root: string?)
	for _, project in ipairs(state.projects or {}) do
		if project.root == root then
			local f = state.creation
			if f.root ~= root then
				f.root = root
				f.base = nil
				f.query = ""
				f.ref = nil
			end
			open_menu(state, nil)
			return
		end
	end
end

local function choose_base(state, base: string?)
	if base then
		state.creation.base = base
	end
	open_menu(state, nil)
end

local function edit_text(value: string, key): string
	if key.name == "paste" and type(key.text) == "string" then
		return value .. (key.text:gsub("[\r\n]", ""))
	elseif key.ctrl or key.meta or key.alt then
		return value
	elseif key.name == "backspace" then
		return value:sub(1, (utf8.offset(value, -1) or 1) - 1)
	elseif type(key.text) == "string" then
		return value .. key.text
	end
	return value
end

local function menu_key(state, key)
	local f = state.creation
	if key.name == "escape" or key.name == "tab" then
		open_menu(state, nil)
	elseif key.name == "enter" then
		if f.menu == "repo" then
			choose_repo(state, f.menu_active)
		else
			choose_base(state, f.menu_active)
		end
	elseif key.name == "up" or key.name == "down" then
		local repos = f.menu == "repo"
		local options = if repos then state.projects or {} else form.bases(f, view.creation_project(state))
		if #options == 0 then
			return
		end
		local delta = if key.name == "down" then 1 else -1
		local index = if delta > 0 then 0 else 1
		for i, option in ipairs(options) do
			if (if repos then option.root else option) == f.menu_active then
				index = i
				break
			end
		end
		local option = options[(index - 1 + delta) % #options + 1]
		f.menu_active = if repos then option.root else option
	elseif f.menu == "base" then
		local query = edit_text(f.base_query, key)
		if query ~= f.base_query then
			f.base_query = query
			f.menu_active = form.bases(f, view.creation_project(state))[1]
		end
	end
end

local function set_creation_mode(state, mode: string)
	if mode == "existing" or mode == "new" then
		state.creation.mode = mode
		open_menu(state, nil)
	end
end

local function creation_key(state, key, cx): boolean
	local f = state.creation
	if key.ctrl and (key.name == "left" or key.name == "right") then
		set_creation_mode(state, if key.name == "left" then "existing" else "new")
	elseif key.name == "tab" and key.shift and #(state.projects or {}) > 1 then
		open_menu(state, if f.menu == "repo" then nil else "repo")
	elseif f.menu then
		menu_key(state, key)
	elseif key.name == "enter" then
		submit_new_form(state, cx)
	elseif key.name == "escape" then
		cancel_new_form(state, cx)
	elseif key.name == "tab" then
		if f.mode == "new" and view.creation_project(state) then
			open_menu(state, "base")
		end
	elseif f.mode == "existing" then
		if key.name == "up" or key.name == "down" then
			form.move(f, if key.name == "down" then 1 else -1)
		else
			local query = edit_text(f.query, key)
			if query ~= f.query then
				f.query = query
				f.ref = nil
			end
		end
	else
		f.name = edit_text(f.name, key)
	end
	return true
end

local function creation_event(state, ev): boolean
	local f = state.creation
	if not f then
		return false
	end
	if ev.id == "layer.new.repo" and ev.ev == "toggle" then
		open_menu(state, ev.open == true and "repo" or nil)
	elseif ev.id == "layer.new.repo" and ev.ev == "change" and type(ev.value) == "string" then
		choose_repo(state, ev.value)
	elseif ev.id == "layer.new.mode" and ev.ev == "select" then
		set_creation_mode(state, ev.item)
	elseif f.mode == "existing" and ev.id == "layer.new.branches" and ev.ev == "select" then
		for _, option in ipairs(f.matches or {}) do
			if not option.checkout and view.branch_id(option.ref) == ev.item then
				f.ref = option.ref
				break
			end
		end
	elseif f.mode == "existing" and ev.id == "layer.new.filter" and ev.ev == "action" and ev.act == "clear" then
		f.query = ""
		f.ref = nil
	elseif f.mode == "new" and ev.id == "layer.new.base" and ev.ev == "toggle" then
		open_menu(state, ev.open == true and "base" or nil)
	elseif f.mode == "new" and ev.id == "layer.new.base" and ev.ev == "change" and type(ev.value) == "string" then
		choose_base(state, ev.value)
	else
		return false
	end
	return true
end

tern.block.define("console", {
	font = "sans",

	init = function(cx, args, saved)
		local saved_root = saved and type(saved.root) == "string" and lib.find_git_root(saved.root)
		local root = lib.saved_root() or saved_root or (cx.cwd and lib.find_git_root(cx.cwd))
		local state = fresh_state(root)
		state.context = (saved and type(saved.context) == "string" and saved.context) or cx.cwd
		state.pane = cx.pane
		if type(args) == "table" and #args > 0 and type(args[1]) == "string" and args[1] ~= "" then
			state.window_key = args[1]
		elseif saved and type(saved.window_key) == "string" then
			state.window_key = saved.window_key
		end
		if type(args) == "table" and args[2] == "environment" then
			environment.edit(cx)
		end
		refresh(state, cx)
		if type(args) == "table" and args[2] == "new" then
			open_new_form(state)
		elseif type(args) == "table" and args[2] == "location" then
			open_location(state, args[3])
		end

		local function tick()
			if not pane_live(state.pane) then
				return
			end
			if (state.root or state.environment) and not state.running then
				local ok, err = pcall(refresh, state, cx)
				if not ok then
					tern.log.warn("[worktree] poll failed: " .. tostring(err))
				end
			end
			tern.timer(POLL_MS, tick)
		end
		tern.timer(POLL_MS, tick)

		local function omp_open_key()
			return "worktree.ompOpen." .. ((state.window_key ~= nil and state.window_key ~= "") and state.window_key or "0")
		end
		local function omp_open_sig(value)
			if type(value) ~= "table" or type(value.paths) ~= "table" then
				return nil
			end
			local paths = { }
			for _, path in ipairs(value.paths) do
				table.insert(paths, path)
			end
			table.sort(paths)
			return table.concat(paths, "\0")
		end
		local last_omp_sig = omp_open_sig(tern.kv.get(omp_open_key()))
		local function live_tick()
			if not pane_live(state.pane) then
				registry[state.pane] = nil
				return
			end
			sync_root(state, cx)
			local sig = omp_open_sig(tern.kv.get(omp_open_key()))
			if sig ~= last_omp_sig then
				last_omp_sig = sig
				cx:render()
			end
			tern.timer(LIVE_TICK_MS, live_tick)
		end
		tern.timer(LIVE_TICK_MS, live_tick)

		registry[state.pane] = { state = state, cx = cx }
		return state
	end,

	view = function(state, cx)
		local f = state.creation
		if f then
			form.prepare(f, view.creation_project(state))
		end
		prepare_location(state)
		if state.location_edit then
			cx:frame({ { "focus", "layer.location.input" } })
		elseif f and not f.menu then
			cx:frame({ { "focus", if f.mode == "existing" then "layer.new.filter" else "layer.new.name" } })
		end
		return {
			main = view.main(state, omp_open_for),
			dock = view.dock(state, omp_open_for),
			layer = view.integration_layer(state) or view.location_layer(state)
				or view.new_form_layer(state) or view.confirm_layer(state),
		}
	end,

	title = view.title,

	key = function(state, key, cx)
		if state.integration_review then
			if key.name == "escape" then
				state.integration_review = nil
				return true
			end
			return false
		end
		if state.location_edit then
			return location_key(state, key, cx)
		end
		if state.creation then
			return creation_key(state, key, cx)
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		if state.confirm then
			if key.name == "enter" then
				confirm_remove(state, cx)
			elseif key.name == "escape" then
				cancel_confirm(state)
			end
			return true
		end
		if key.name == "escape" then
			cx:exit(0)
			return true
		end
		if key.name == "n" then
			open_new_form(state)
			return true
		elseif key.name == "r" then
			refresh(state, cx, true)
			return true
		elseif (key.name == "up" or key.name == "down" or key.name == "j" or key.name == "k")
				and state.projects ~= nil then
			local ids = view.ordered_ids(state.projects)
			if #ids > 0 then
				local index = 0
				for i, id in ipairs(ids) do
					if id == state.selected then
						index = i
						break
					end
				end
				local delta = (key.name == "down" or key.name == "j") and 1 or -1
				index = ((index - 1 + delta + #ids) % #ids) + 1
				state.selected = ids[index]
			end
			return true
		elseif key.name == "f" and state.selected then
			local _, w = view.find_row(state, state.selected)
			if w then
				open_path(cx, w.path)
			end
			return true
		elseif key.name == "d" and state.selected then
			local project, w = view.find_row(state, state.selected)
			if project and w then
				open_confirm_remove(state, project, w)
			end
			return true
		elseif key.name == "p" and state.selected then
			local project, w = view.find_row(state, state.selected)
			if project and w then
				pull_worktree(cx, state, project, w)
			end
			return true
		elseif key.name == "o" and state.selected then
			local project, w = view.find_row(state, state.selected)
			if project and w then
				open_omp_worktree(state, cx, project, w)
			end
			return true
		end
		return false
	end,

	event = function(state, ev, cx)
		local function launch(entry, target)
			launch_integration(state, cx, entry, target)
		end
		if state.integration_review then
			if ev.ev == "action" and ev.act == "integration-approve" then
				integrations.confirm(state, cx, launch)
			elseif ev.ev == "action" and ev.act == "integration-cancel" then
				state.integration_review = nil
			end
			return
		end
		if creation_event(state, ev) then
			return
		end
		if ev.ev == "select" then
			state.selected = ev.item
			return
		end
		if ev.ev ~= "action" then
			return
		end
		if ev.act == "environment" then
			environment.edit(cx)
			return
		elseif ev.act == "integration-badge" then
			integrations.begin(state, cx, state.badge_pending, nil, nil, launch)
			return
		elseif ev.act == "location" then
			open_location(state, ev.value)
			return
		elseif ev.act == "location-scope" then
			set_location_scope(state, ev.value)
			return
		elseif ev.act == "location-save" then
			save_location(state, cx)
			return
		elseif ev.act == "location-cancel" then
			close_location(state, cx)
			return
		elseif ev.act == "refresh" then
			refresh(state, cx, true)
			return
		elseif ev.act == "new" then
			open_new_form(state)
			return
		elseif ev.act == "create" then
			submit_new_form(state, cx)
			return
		elseif ev.act == "cancel" then
			cancel_new_form(state, cx)
			return
		elseif ev.act == "confirm-cancel" then
			cancel_confirm(state)
			return
		elseif ev.act == "confirm-remove" then
			confirm_remove(state, cx)
			return
		end
		local project, w = view.find_row(state, ev.item or state.selected)
		if not project or not w then
			return
		end
		if ev.act == "view-files" then
			open_path(cx, w.path)
		elseif ev.act == "pull" then
			pull_worktree(cx, state, project, w)
		elseif ev.act == "open-omp" then
			open_omp_worktree(state, cx, project, w)
		elseif ev.act == "remove-worktree" then
			open_confirm_remove(state, project, w)
		elseif ev.act == "integration-action" and state.environment then
			for _, entry in ipairs(state.environment.actions) do
				if entry.id == ev.value then
					integrations.begin(state, cx, entry, project, w, launch)
					break
				end
			end
		end
	end,

	save = function(state)
		return { root = state.root, context = state.context, window_key = state.window_key }
	end,
})

tern.on("command_finished", function(ev, _cx)
	if ev.line and ev.line:find("worktree", 1, true) then
		refresh_all()
	end
end)

-- EffectCx cannot redraw a lens from a process callback; its next event reads the refreshed list.
tern.lens.define("list", {
	open = function(run, _cx)
		local state = fresh_state(run.cwd)
		state.lines = { }
		return state
	end,

	line = function(state, line)
		table.insert(state.lines, line.text)
	end,

	finish = function(state, status)
		if status == 0 then
			local tree = lib.parse_git_list(table.concat(state.lines, "\n"), { })
			state.projects = tree.projects
			state.errors = tree.errors
			state.root = tree.root or state.root
		end
		state.lines = nil
	end,

	view = function(state)
		if not state.projects then
			return nil
		end
		local nodes = { }
		for _, err in ipairs(state.errors) do
			table.insert(nodes, tern.ui.diagnostic({ severity = "error", message = err }))
		end
		if #state.projects > 0 then
			for _, node in ipairs(view.projects(state, omp_open_for)) do
				table.insert(nodes, node)
			end
		end
		local confirmation = view.confirm_card(state)
		if confirmation then
			table.insert(nodes, confirmation)
		end
		return tern.ui.col(nodes)
	end,

	event = function(state, ev, cx)
		if ev.ev == "select" then
			state.selected = ev.item
			return
		end
		if ev.ev ~= "action" then
			return
		end
		if ev.act == "confirm-cancel" then
			cancel_confirm(state)
			return
		elseif ev.act == "confirm-remove" then
			confirm_remove(state, cx)
			return
		end
		local project, w = view.find_row(state, ev.item or state.selected)
		if not project or not w or not state.root or state.running then
			return
		end
		if ev.act == "view-files" then
			open_path(cx, w.path)
		elseif ev.act == "pull" then
			pull_worktree(cx, state, project, w)
		elseif ev.act == "open-omp" then
			open_omp_worktree(state, cx, project, w)
		elseif ev.act == "remove-worktree" then
			open_confirm_remove(state, project, w)
		end
	end,
})
