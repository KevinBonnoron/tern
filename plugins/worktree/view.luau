local view = { }
local ui = tern.ui
local form = require("./create_form")

local cols = {
	{ id = "branch", head = "Branch", grow = 2, mono = true, truncate = "start", priority = 2 },
	{ id = "path", head = "Path", grow = 1, mono = true, truncate = "middle", priority = 1 },
	{ id = "files", head = "Files", align = "center", priority = 2 },
	{ id = "omp", head = "Omp", align = "center", priority = 2 },
	{ id = "pull", head = "Pull", align = "center", priority = 2 },
	{ id = "del", head = "Delete", align = "center", priority = 3 },
}

local LIST_KEY = "worktrees"

local function row_key(path: string): string
	return (path:gsub("[^%w-]", function(char)
		return ("_%02x"):format(string.byte(char))
	end))
end

function view.row_id(path: string): string
	return "main." .. LIST_KEY .. "." .. row_key(path)
end

function view.branch_id(ref: string): string
	return "layer.new.branches." .. row_key(ref)
end

function view.ordered_ids(projects): { string }
	local ids = { }
	for _, project in ipairs(projects) do
		for _, w in ipairs(project.worktrees) do
			table.insert(ids, view.row_id(w.path))
		end
	end
	return ids
end

function view.find_row(state, id: string?)
	if id == nil or state.projects == nil then
		return nil
	end
	for _, project in ipairs(state.projects) do
		for _, w in ipairs(project.worktrees) do
			if view.row_id(w.path) == id then
				return project, w
			end
		end
	end
	return nil
end

function view.selected_project(state)
	return view.find_row(state, state.selected) or (state.projects and state.projects[1])
end

function view.creation_project(state)
	local root = state.creation.root
	if not root then
		return view.selected_project(state)
	end
	for _, project in ipairs(state.projects or {}) do
		if project.root == root then
			return project
		end
	end
	return nil
end

local function age(t: number?): string?
	if t == nil then
		return nil
	end
	local s = os.time() - t
	if s < 5 then
		return "just now"
	end
	if s < 60 then
		return s .. "s ago"
	end
	local m = math.floor(s / 60)
	if m < 60 then
		return m .. "m ago"
	end
	return math.floor(m / 60) .. "h " .. (m % 60) .. "m ago"
end

local function table_rows(project, state, omp_open_for)
	local out = { }
	for _, w in ipairs(project.worktrees) do
		local id = view.row_id(w.path)
		local dot = nil
		if w.current then
			dot = "success"
		elseif w.gone then
			dot = "warning"
		end
		local cells = {
			{ text = w.branch, dot = dot },
			{ text = w.path },
			{
				button = {
					text = "",
					act = "view-files",
					icon = "folder",
				},
			},
			{
				button = {
					text = "",
					act = "open-omp",
					icon = "app-omp",
					variant = omp_open_for(state, w) and "primary" or nil,
				},
			},
		}
		if not w.gone then
			table.insert(cells, {
				button = {
					text = "",
					act = "pull",
					icon = "pull",
					disabled = state.running,
				},
			})
		else
			table.insert(cells, { text = "—", tone = "muted" })
		end
		if not w.current then
			table.insert(cells, {
				button = {
					text = "",
					act = "remove-worktree",
					icon = "trash",
					variant = "danger",
				},
			})
		else
			table.insert(cells, { text = "—", tone = "muted" })
		end
		table.insert(out, {
			id = id,
			cells = cells,
			title = w.path,
		})
	end
	return out
end

function view.projects(state, omp_open_for)
	local nodes = { }
	local any_worktrees = false
	for _, project in ipairs(state.projects) do
		if #project.worktrees > 0 then
			any_worktrees = true
		end
		local spans = { ui.span(project.name, "title") }
		if #project.worktrees == 0 then
			table.insert(spans, ui.span("  no worktrees", "muted"))
		else
			table.insert(spans, ui.span("  " .. #project.worktrees, "success"))
			for _, w in ipairs(project.worktrees) do
				if w.gone then
					table.insert(spans, ui.span("  ·  remote missing", "warning"))
					break
				end
			end
		end
		local group = { ui.node("row", { key = "title", role = "proj" }, { ui.text(spans) }) }
		if #project.worktrees > 0 then
			table.insert(group, ui.table(cols, table_rows(project, state, omp_open_for), {
				key = "wt-" .. project.name,
				selectable = true,
				selected = state.selected,
			}))
		end
		table.insert(nodes, ui.node("col", { key = "proj-" .. project.name, gap = "sm" }, group))
	end
	return nodes, any_worktrees
end

local function short_path(path: string, root: string?, home: string?): string
	if root and path ~= root then
		local prefix = root == "/" and "/" or root .. "/"
		if path:sub(1, #prefix) == prefix then
			return path:sub(#prefix + 1)
		end
	end
	if home and (path == home or path:sub(1, #home + 1) == home .. "/") then
		return "~" .. path:sub(#home + 1)
	end
	return path
end

local function repo_heading(root: string, name: string, count: number?)
	local spans = { ui.span(name, "title") }
	if count then
		table.insert(spans, ui.span("  ·  " .. count, "muted"))
	end
	return ui.node("text", {
		key = "repo-" .. row_key(root),
		role = "worktree.repo",
		title = root,
		spans = spans,
	})
end

local function loading_items(scope)
	if not scope then
		return { ui.node("skeleton", { key = "rows", shape = "rows", rows = 4, aria = "Loading worktrees" }) }
	end
	local items = {}
	for _, root in ipairs(scope.repos) do
		table.insert(items, repo_heading(root, root:match("([^/]+)$") or root))
		table.insert(items, ui.node("skeleton", {
			key = "rows-" .. row_key(root),
			shape = "rows",
			rows = 1,
			aria = "Loading worktrees",
		}))
	end
	return items
end

local function worktree_items(state, omp_open_for)
	local items, count = {}, 0
	local home = tern.getenv("HOME")
	for _, project in ipairs(state.projects or { }) do
		if state.environment then
			table.insert(items, repo_heading(project.root, project.name, #project.worktrees))
		end
		for _, w in ipairs(project.worktrees) do
			local status = { }
			if w.current then
				table.insert(status, ui.span("Primary checkout", "muted"))
			end
			if omp_open_for(state, w) then
				if #status > 0 then
					table.insert(status, ui.span(" · ", "muted"))
				end
				table.insert(status, ui.span("Omp open", "accent"))
			end
			if w.gone then
				if #status > 0 then
					table.insert(status, ui.span(" · ", "muted"))
				end
				table.insert(status, ui.span("Upstream gone", "warning"))
			end
			if state.environment then
				for _, badge in ipairs(state.environment.badges) do
					local paths = state.badge_paths[badge.id]
					if paths and paths[w.path] then
						if #status > 0 then
							table.insert(status, ui.span(" · ", "muted"))
						end
						table.insert(status, ui.span(badge.label, badge.tone))
					end
				end
			end
			count += 1
			table.insert(items, ui.node("item", {
				key = row_key(w.path),
				label = w.branch == "" and "No branch" or w.branch,
				detail = short_path(w.path, project.root, home),
				value = #status > 0 and status or nil,
				title = w.path,
			}))
		end
	end
	return items, count
end

local function head_row(state, count: number)
	local project = state.projects and state.projects[1]
	local root = if state.environment then state.environment.root else (project and project.root or state.root)
	local repo = root and (root:match("([^/]+)$") or root)
	local spans = { ui.span(repo or "Worktrees", "title") }
	if state.projects and count > 0 then
		table.insert(spans, ui.span("  ·  " .. count .. (count == 1 and " worktree" or " worktrees"), "muted"))
	end
	local summary = { ui.node("text", { key = "name", role = "worktree.heading", spans = spans, title = root }) }
	if state.running or state.loading then
		local status = if state.running then "Working" elseif state.fetching then "Fetching" else "Updating"
		table.insert(summary, ui.node("badge", { key = "status", text = status, tone = "info" }))
	end
	local right = {}
	if state.badge_pending then
		table.insert(right, ui.button("Review badge…", {
			key = "badge",
			title = "Review badge: " .. state.badge_pending.label,
			variant = "quiet",
			disabled = state.loading or state.running,
			actions = { click = "integration-badge" },
		}))
	end
	if state.root or state.environment then
		table.insert(right, ui.button("New worktree", {
			icon = "plus",
			variant = "primary",
			keys = { "n" },
			disabled = state.running or (state.environment ~= nil and #(state.projects or {}) == 0),
			actions = { click = "new" },
		}))
		local updated = age(state.last_sync)
		table.insert(right, ui.button("", {
			key = "refresh",
			icon = "repeat",
			title = updated and ("Refresh · updated " .. updated) or "Refresh",
			aria = "Refresh",
			variant = "quiet",
			keys = { "r" },
			busy = state.loading or state.running,
			actions = { click = "refresh" },
		}))
	end
	return ui.node("row", {
		key = "heading", role = "worktree.header", justify = "between", align = "center", gap = "sm", wrap = true,
	}, {
		ui.node("row", { key = "summary", gap = "sm", align = "center", wrap = true }, summary),
		ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, right),
	})
end

function view.main(state, omp_open_for)
	local no_repo = state.root == nil and state.environment == nil
	local items, count = worktree_items(state, omp_open_for)
	local nodes = { head_row(state, count) }
	for _, e in ipairs(state.errors) do
		table.insert(nodes, ui.diagnostic({ severity = "error", message = e }))
	end
	if count > 0 then
		table.insert(nodes, ui.node("list", {
			key = LIST_KEY,
			role = "worktree.list",
			aria = "Worktrees",
			selected = state.selected,
			max = 1,
		}, items))
	elseif state.loading then
		table.insert(nodes, ui.node("col", {
			key = LIST_KEY,
			role = "worktree.list",
			max = { h = 1 },
		}, loading_items(state.environment)))
	else
		table.insert(nodes, ui.node("empty", {
			key = "worktrees",
			icon = "tree",
			grow = no_repo and 1 or nil,
			title = no_repo and "No git repo" or "No worktrees",
			text = no_repo
				and "Focus a pane in a repo, or run “Worktrees: Set git repo root” from the command palette."
				or "Create one with “New worktree” (git worktree add).",
		}))
	end
	return ui.node("col", { role = "worktree.panel", gap = "sm" }, nodes)
end

function view.confirm_card(state)
	local c = state.confirm
	if not (c and c.kind == "remove" and c.w) then
		return nil
	end
	return ui.node("card", {
		key = "confirm",
		tone = "error",
		icon = "trash",
		head = "Remove worktree " .. c.w.branch .. "?",
		meta = c.project.name,
		["end"] = "main.confirm.end",
	}, {
		ui.node("row", { key = "end", gap = "sm" }, {
			ui.button("Cancel", { variant = "quiet", keys = { "esc" }, actions = { click = "confirm-cancel" } }),
			ui.button("Remove", {
				variant = "danger",
				keys = { "enter" },
				busy = state.running,
				actions = { click = "confirm-remove" },
			}),
		}),
		ui.text({
			ui.span("Removes ", "muted"),
			ui.span(c.w.path, "mono"),
			ui.span(" and deletes the local branch ", "muted"),
			ui.span(c.w.branch, "mono"),
			ui.span(" (kept if not fully merged). git refuses first if the checkout has uncommitted changes.", "muted"),
		}),
	})
end

function view.confirm_layer(state)
	local c = state.confirm
	if not (c and c.kind == "remove" and c.w) then
		return nil
	end
	return ui.col({
		ui.node("overlay", {
			key = "confirm",
			icon = "trash",
			head = "Remove worktree " .. c.w.branch .. "?",
			meta = c.project.name,
			size = "md",
			modal = true,
			actions = { outside = "confirm-cancel" },
			foot = "layer.confirm.foot",
		}, {
			ui.text({
				ui.span("Removes ", "muted"),
				ui.span(c.w.path, "mono"),
				ui.span(" and deletes the local branch ", "muted"),
				ui.span(c.w.branch, "mono"),
				ui.span(" (kept if not fully merged). git refuses first if the checkout has uncommitted changes.", "muted"),
			}),
			ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
				ui.button("Cancel", { variant = "quiet", keys = { "esc" }, actions = { click = "confirm-cancel" } }),
				ui.button("Remove", {
					variant = "danger",
					keys = { "enter" },
					busy = state.running,
					actions = { click = "confirm-remove" },
				}),
			}),
		}),
	})
end

local function existing_fields(children, f, root: string?)
	table.insert(children, ui.node("input", {
		key = "filter",
		text = f.query,
		aria = "Filter branches",
		placeholder = "Filter local and remote branches…",
		icon = "search",
		clear = true,
	}))
	local items = {}
	local home = tern.getenv("HOME")
	for _, option in ipairs(f.matches) do
		local checkout = option.checkout
		table.insert(items, ui.node("item", {
			key = row_key(option.ref),
			label = option.label,
			detail = if checkout then short_path(checkout, root, home) elseif option.remote then "Remote branch" else "Local branch",
			title = checkout and (option.label .. " · checked out at " .. checkout) or option.label,
			value = checkout and { ui.span("In use", "warning") } or nil,
			disabled = checkout ~= nil,
		}))
	end
	table.insert(children, ui.node("list", {
		key = "branches",
		role = "worktree.branches",
		aria = "Existing branches",
		max = { lines = 6 },
		selected = f.selection and view.branch_id(f.selection.ref),
		filter = f.query,
		empty = if not root then "Waiting for the repository" elseif f.query ~= "" then "No matching branch" else "No branches found",
	}, items))
	if f.match_count > #items then
		table.insert(children, ui.node("text", { key = "match-count", spans = {
			ui.span(("Showing %d of %d branches · refine your filter"):format(#items, f.match_count), "muted"),
		} }))
	end
	local selected = f.selection
	if selected then
		table.insert(children, ui.node("text", {
			key = "selection",
			truncate = "middle",
			title = selected.label,
			spans = { ui.span(selected.remote and "Tracks  " or "Branch  ", "muted"), ui.span(selected.label, "mono") },
		}))
	end
end

local function new_branch_fields(children, f, project)
	local options, total = form.bases(f, project)
	table.insert(children, ui.node("select", {
		key = "base",
		role = "worktree.base",
		label = "Start from",
		value = f.base or (project and project.default_base),
		options = options,
		open = f.menu == "base",
		active = f.menu_active,
		search = true,
		query = f.base_query,
		total = total,
		placeholder = "Search bases…",
		empty = "No matching base",
		disabled = not project,
		title = "Branch to start from · Tab",
	}))
	table.insert(children, ui.node("text", {
		key = "name-label",
		spans = { ui.span("New branch name", "title") },
	}))
	table.insert(children, ui.node("input", {
		key = "name",
		text = f.name,
		aria = "New branch name",
		placeholder = "e.g. feat/my-change",
	}))
	if f.error then
		table.insert(children, ui.node("text", { key = "name-error", spans = { ui.span(f.error, "error") } }))
	end
end

function view.new_form_layer(state)
	local f = state.creation
	if not f then
		return nil
	end
	local project = view.creation_project(state)
	local root = project and project.root
	local sources = { repo = "this repo", global = "default", default = "built-in default" }
	local children = {}
	local projects = state.projects or {}
	if #projects > 1 or (not project and #projects > 0) then
		local options = {}
		for _, option in ipairs(projects) do
			table.insert(options, {
				value = option.root,
				label = option.name,
				detail = short_path(option.root, state.environment and state.environment.root, tern.getenv("HOME")),
			})
		end
		table.insert(children, ui.node("select", {
			key = "repo",
			role = "worktree.base",
			label = "Repository",
			value = root,
			options = options,
			open = f.menu == "repo",
			active = f.menu_active,
			title = "Repository · Shift+Tab",
		}))
	end
	table.insert(children, ui.node("tabs", {
		key = "mode",
		variant = "segmented",
		active = f.mode,
		aria = "Worktree creation mode",
		title = "Switch mode · Ctrl+← / →",
		items = {
			{ id = "existing", label = "Existing branch" },
			{ id = "new", label = "New branch" },
		},
	}))
	local existing = f.mode == "existing"
	if existing then
		existing_fields(children, f, root)
	else
		new_branch_fields(children, f, project)
	end
	local location = { ui.span("Path  ", "muted") }
	if f.path then
		table.insert(location, ui.span(short_path(f.path, nil, tern.getenv("HOME")), "path"))
	end
	if f.path_error then
		table.insert(location, ui.span((f.path and "  ·  " or "") .. f.path_error, "error"))
	elseif not root then
		table.insert(location, ui.span("Waiting for the repository", "muted"))
	end
	table.insert(children, ui.node("text", { key = "location", truncate = "middle", spans = location, title = f.path }))
	table.insert(children,
		ui.node("row", { key = "foot", gap = "sm", wrap = true }, {
			ui.button("Location…", {
				key = "location",
				icon = "folder",
				variant = "quiet",
				actions = { click = "location=" .. (if f.source == "repo" then "repo" else "global") },
			}),
			ui.node("row", { key = "spacer", grow = 1 }, { }),
			ui.button("Cancel", { variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }),
			ui.button(if existing then "Create worktree" else "Create branch and worktree", {
				variant = "primary",
				keys = { "enter" },
				busy = state.running,
				disabled = state.running or not f.path or f.path_error ~= nil or f.error ~= nil or form.branch(f) == nil,
				actions = { click = "create" },
			}),
		}))
	return ui.col({
		ui.node("overlay", {
			key = "new",
			icon = "branch",
			head = "New worktree",
			meta = f.template and (f.template .. "  ·  " .. sources[f.source]) or nil,
			size = "md",
			modal = true,
			actions = { outside = "cancel" },
			foot = "layer.new.foot",
		}, children),
	})
end

function view.location_layer(state)
	local edit = state.location_edit
	if not edit then
		return nil
	end
	local vars = edit.vars or { }
	local repo = vars.repo
	local home = tern.getenv("HOME")
	local preview = { ui.span("Example  ", "muted") }
	if edit.preview then
		table.insert(preview, ui.span(short_path(edit.preview, nil, home), "path"))
	elseif edit.error then
		table.insert(preview, ui.span(edit.error, "error"))
	else
		table.insert(preview, ui.span("Open a repository to preview the path", "muted"))
	end
	if edit.preview and edit.error then
		table.insert(preview, ui.span("  ·  " .. edit.error, "error"))
	end
	local inherited = if edit.scope == "repo" then "Empty inherits the default: " else "Empty uses the built-in "
	local variables = ui.kv({
		{ "{name}", vars.name or "" },
		{ "{branch}", vars.branch or "" },
		{ "{repo}", repo or "—" },
	})
	local variables_props = variables.p or { }
	variables_props.key = "vars"
	variables.p = variables_props
	local children = {
		ui.node("row", { key = "scope", gap = "xs" }, {
			ui.button("Default", {
				key = "global",
				size = "sm",
				variant = if edit.scope == "global" then "primary" else "quiet",
				actions = { click = "location-scope=global" },
			}),
			ui.button(if repo then "This repo · " .. repo else "This repo", {
				key = "repo",
				size = "sm",
				variant = if edit.scope == "repo" then "primary" else "quiet",
				disabled = if edit.root then false else "No repository loaded",
				actions = { click = "location-scope=repo" },
			}),
		}),
		ui.node("input", {
			key = "input",
			text = edit.text or "",
			cursor = #(edit.text or ""),
			placeholder = edit.inherited,
			mono = true,
		}),
		ui.node("text", { key = "hint", spans = {
			ui.span(inherited, "muted"),
			ui.span(edit.inherited or "", "mono"),
			ui.span(".  Relative paths start at the repository; ~/… and /… are absolute.", "muted"),
		} }),
		variables,
		ui.node("text", { key = "preview", truncate = "middle", spans = preview }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", { variant = "quiet", keys = { "esc" }, actions = { click = "location-cancel" } }),
			ui.button("Save", {
				variant = "primary",
				keys = { "enter" },
				disabled = edit.text == nil or (edit.text:match("%S") ~= nil and edit.error ~= nil),
				actions = { click = "location-save" },
			}),
		}),
	}
	return ui.col({
		ui.node("overlay", {
			key = "location",
			icon = "folder",
			head = "Worktrees location",
			meta = "Tab switches scope",
			size = "md",
			modal = true,
			actions = { outside = "location-cancel" },
			foot = "layer.location.foot",
		}, children),
	})
end

function view.integration_layer(state)
	local review = state.integration_review
	if not review then
		return nil
	end
	local entry, target = review.entry, review.target
	local rows = { { "Configuration", review.source } }
	if target.link then
		table.insert(rows, { "URL", target.link })
	else
		table.insert(rows, { "Directory", target.cwd })
		table.insert(rows, { "Arguments", tern.json.encode(target.argv) })
	end
	return ui.col({
		ui.node("overlay", {
			key = "integration",
			icon = "warning",
			head = "Authorize " .. entry.label .. "?",
			size = "lg",
			modal = true,
			actions = { outside = "integration-cancel" },
			foot = "layer.integration.foot",
		}, {
			ui.text(if entry.badge then "Runs automatically when opening or refreshing this environment. Only approve programs you trust to keep running even if their files change."
				elseif target.link then "Sends this URL to Tern. Approval applies to this action for every worktree in the environment."
				else "Runs on the host. Approval applies to all worktrees in this environment, even if the program’s files change."),
			ui.kv(rows),
			ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
				ui.button("Cancel", { variant = "quiet", keys = { "esc" }, actions = { click = "integration-cancel" } }),
				ui.button("Authorize and run", { variant = "primary", actions = { click = "integration-approve" } }),
			}),
		}),
	})
end

local function dock_bar(chips, last)
	return ui.col({
		ui.node("row", { key = "actions", role = "worktree.dock", justify = "between", align = "center", wrap = true, gap = "sm" }, {
			ui.node("row", { key = "work", gap = "xs", wrap = true }, chips),
			last,
		}),
	})
end

local function action_placeholder(key: string, width: string)
	return ui.node("skeleton", { key = key, role = "worktree.action-placeholder", shape = "block", min = { w = width } })
end

function view.dock(state, omp_open_for)
	local _, w = view.find_row(state, state.selected)
	if not w then
		if state.loading then
			return dock_bar({
				action_placeholder("omp", "14ch"),
				action_placeholder("files", "9ch"),
				action_placeholder("pull", "9ch"),
			}, action_placeholder("delete", "11ch"))
		end
		return nil
	end
	local chips = {
		ui.button(omp_open_for(state, w) and "Focus Omp" or "Open Omp", {
			icon = "app-omp",
			variant = "primary",
			keys = { "o" },
			actions = { click = "open-omp" },
		}),
		ui.button("Files", {
			icon = "folder",
			variant = "quiet",
			keys = { "f" },
			actions = { click = "view-files" },
		}),
		ui.button("Pull", {
			icon = "pull",
			variant = "quiet",
			keys = { "p" },
			disabled = w.gone and "Upstream is gone" or state.running,
			actions = { click = "pull" },
		}),
	}
	if state.environment then
		for _, entry in ipairs(state.environment.actions) do
			table.insert(chips, ui.button(entry.label, {
				key = "custom-" .. entry.id,
				icon = entry.icon,
				variant = "quiet",
				disabled = state.loading or state.running,
				actions = { click = "integration-action=" .. entry.id },
			}))
		end
	end
	return dock_bar(chips, ui.button("Delete…", {
		icon = "trash",
		keys = { "d" },
		variant = "danger",
		disabled = w.current and "The primary checkout cannot be removed" or state.running,
		actions = { click = "remove-worktree" },
	}))
end

function view.title(state): string
	if state.projects == nil then
		return "Worktrees"
	end
	local parts = { }
	for _, project in ipairs(state.projects) do
		for _, w in ipairs(project.worktrees) do
			if w.current then
				table.insert(parts, project.name .. ": " .. w.branch)
			end
		end
	end
	if #parts == 0 then
		return "Worktrees"
	end
	return table.concat(parts, " · ")
end

return view
