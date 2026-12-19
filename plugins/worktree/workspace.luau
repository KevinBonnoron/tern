local workspace = { }

local function active_session(cx)
	for _, session in ipairs(cx.sessions:list()) do
		if session.current then
			return session
		end
	end
	error("No active Tern session")
end

local function is_omp(command): boolean
	if type(command) ~= "string" then
		return false
	end
	local executable = command:match("^%s*(%S+)")
	return executable ~= nil and executable:match("[^/]+$") == "omp"
end

local function existing_omp(cx, tabs, path: string): number?
	local agents = { }
	for _, agent in ipairs(cx.agents:list()) do
		if agent.cwd == path and agent.state ~= "exited" and is_omp(agent.command) then
			agents[agent.pane] = true
		end
	end
	for _, pane in ipairs(cx.session:panes()) do
		local tab = cx.session:tab_of(pane.pane)
		if (not tab or tabs[tab]) and not pane.exited and pane.cwd == path
				and (agents[pane.pane] or (pane.kind == "agent" and is_omp(pane.program))) then
			return pane.pane
		end
	end
	return nil
end

local function first_leaf(tree): number?
	while tree and not tree.pane do
		tree = tree[1]
	end
	return tree and tree.pane
end

function workspace.open_omp(cx, root: string, path: string, source: number?)
	local session = active_session(cx)
	local scope = tostring(session.host) .. "\0" .. tostring(session.id) .. "\0"
	local key = "worktree.project." .. tern.base64.encode(scope .. root, { url = true })
	local tab_key_prefix = "worktree.projectTab." .. tern.base64.encode(scope, { url = true }) .. "."
	local project = tern.kv.get(key)
	if type(project) ~= "table" or type(project.panes) ~= "table" then
		project = { panes = { } }
	end

	local tabs = { }
	for _, tab in ipairs(cx.session:tabs()) do
		if tab.session == session.id then
			tabs[tab.id] = tab
		end
	end
	for cwd, id in pairs(project.panes) do
		local info = cx.session:pane(id)
		if not info or info.exited or (info.cwd ~= "" and info.cwd ~= cwd) then
			project.panes[cwd] = nil
		end
	end

	local pane = project.panes[path] or existing_omp(cx, tabs, path)
	local tab = project.tab
	local layout = tabs[tab] and cx.session:layout(tab)
	local registered = layout ~= nil and layout ~= false
	if not layout then
		local origin = source and cx.session:tab_of(source)
		if origin and tabs[origin] then
			local owner = tern.kv.get(tab_key_prefix .. tostring(origin))
			local other = type(owner) == "string" and owner ~= key and tern.kv.get(owner)
			if type(other) ~= "table" or other.tab ~= origin then
				tab = origin
				layout = cx.session:layout(tab)
			end
		end
	end
	if layout then
		if not pane then
			local target = first_leaf(layout.root)
			pane = target and cx.layout:split(target, "right", { command = "omp", cwd = path }, { focus = true })
		elseif cx.session:tab_of(pane) ~= tab then
			local moved, err = cx.layout:move_to_tab(pane, tab, { focus = true })
			if not moved then
				error(err or "Could not move the Omp block into the project tab")
			end
		else
			cx.layout:focus(pane)
		end
	elseif pane then
		local old_tab = cx.session:tab_of(pane)
		local old_layout = tabs[old_tab] and cx.session:layout(old_tab)
		if old_layout and old_layout.root and old_layout.root.pane == pane then
			tab = old_tab
			cx.layout:focus(pane)
		else
			local moved, err = cx.layout:move_to_new_tab(pane, session.id, { focus = true })
			if not moved then
				error(err or "Could not create a project tab for the Omp block")
			end
			tab = cx.session:tab_of(pane)
		end
	else
		pane = cx.layout:new_tab({ command = "omp", cwd = path })
		tab = pane and cx.session:tab_of(pane)
	end

	if not pane or not tab then
		error("Could not open the project tab")
	end
	local name = tabs[tab] and tabs[tab].name
	if not registered and (type(name) ~= "string" or name == "") then
		cx.layout:name_tab(tab, root:match("([^/]+)$") or root)
	end
	project.tab = tab
	project.panes[path] = pane
	tern.kv.set(key, project)
	tern.kv.set(tab_key_prefix .. tostring(tab), key)
end

return workspace
