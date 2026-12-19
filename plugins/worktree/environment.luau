local lib = require("./lib")

local environment = {}
local USER_FILE = tern.plugin.data .. "/environments.json"
local REPO_FILE = "worktrees.json"
local MAX_BYTES = 64 * 1024
local TONES = { neutral = true, accent = true, info = true, success = true, warning = true, error = true, muted = true }
local ROW_VARS = { path = true, branch = true, name = true, repo = true, root = true }

local function path_join(root: string, name: string): string
	return (root == "/" and "" or root) .. "/" .. name
end

local function is_array(value): boolean
	if type(value) ~= "table" then
		return false
	end
	if next(value) == nil then
		return tern.json.encode(value) == "[]"
	end
	for key in pairs(value) do
		if type(key) ~= "number" or key < 1 or key > #value then
			return false
		end
	end
	return true
end

local function read_object(path: string)
	local value = tern.json.decode(tern.fs.read(path, MAX_BYTES))
	assert(type(value) == "table" and not is_array(value), "Expected a JSON object")
	return value
end

local function array(value, field: string, limit: number)
	assert(is_array(value) and #value <= limit,
		field .. " must be an array of at most " .. limit .. " items")
	return value
end

local function text(value, field: string): string
	assert(type(value) == "string" and value:match("%S") and not value:find("%c"), field .. " must be nonempty text")
	return value
end

local function check_vars(template: string, badge: boolean)
	for var in template:gmatch("{([^{}]*)}") do
		assert(var == "workspace" or (not badge and ROW_VARS[var]), "Unknown variable {" .. var .. "}")
	end
end

local function entries(list, field: string, scope, badge: boolean)
	local out, ids = {}, {}
	for i, entry in ipairs(array(list, field, 16)) do
		local label = field .. "[" .. i .. "]"
		assert(type(entry) == "table", label .. " must be an object")
		local id = text(entry.id, label .. ".id")
		assert(id:match("^[%w_%-]+$") and not ids[id], label .. ".id must be unique and use letters, digits, _ or -")
		ids[id] = true
		local spec = { id = id, label = text(entry.label, label .. ".label"), badge = badge }
		if badge then
			spec.tone = entry.tone or "success"
			assert(TONES[spec.tone], label .. ".tone is invalid")
		else
			assert(entry.refresh == nil or type(entry.refresh) == "boolean", label .. ".refresh must be a boolean")
			spec.refresh = entry.refresh == true
			spec.icon = entry.icon ~= nil and text(entry.icon, label .. ".icon") or nil
		end
		if entry.command ~= nil and entry.link == nil then
			local command = array(entry.command, label .. ".command", 64)
			local executable = text(command[1], label .. ".command[1]")
			assert(not executable:find("[{}]"), label .. ".command[1] must be a literal executable")
			spec.command = command
			for j = 2, #command do
				local arg = command[j]
				assert(type(arg) == "string" and not arg:find("%z"), label .. ".command arguments must be strings without NUL")
				check_vars(arg, badge)
			end
			spec.cwd = entry.cwd or "workspace"
			assert(spec.cwd == "workspace" or (not badge and (spec.cwd == "repo" or spec.cwd == "worktree")),
				label .. ".cwd must name an available directory")
		elseif not badge and entry.command == nil and entry.link ~= nil then
			local link = text(entry.link, label .. ".link")
			local scheme = link:match("^(%a[%w+%.%-]*)://")
			assert(scheme and not ({ javascript = true, data = true, file = true })[scheme:lower()] and not link:find("%s"),
				label .. ".link must be a URL with a literal scheme")
			check_vars(link, false)
			spec.link = link
		else
			error(label .. (badge and " requires a command" or " requires exactly one of command or link"))
		end
		spec.key = "worktree.integration." .. tern.sha256(scope.source .. "\0" .. scope.root) .. "." .. field .. "." .. id
		spec.signature = tern.sha256(tern.json.encode({ scope.repos, spec.label, spec.icon or "", spec.tone or "",
			spec.refresh == true, spec.cwd or "", spec.link or "", spec.command or "" }))
		table.insert(out, spec)
	end
	return out
end

local function parse(value, root: string, source: string)
	assert(type(value) == "table", "Expected an environment object")
	local scope = { root = root, source = source, repos = {} }
	local seen = {}
	for i, entry in ipairs(array(value.repos, "repos", 32)) do
		local folder = text(entry, "repos[" .. i .. "]")
		assert(folder:sub(1, 1) ~= "/" and not folder:find("\\", 1, true), "Repository paths must be relative to the environment")
		local parts = {}
		for part in folder:gmatch("[^/]+") do
			assert(part ~= "..", "Repository paths must stay inside the environment")
			if part ~= "." then
				table.insert(parts, part)
			end
		end
		local path = #parts == 0 and root or path_join(root, table.concat(parts, "/"))
		assert(not seen[path], "Duplicate repository: " .. folder)
		seen[path] = true
		table.insert(scope.repos, path)
	end
	assert(#scope.repos > 0, "List at least one repository in repos")
	scope.actions = value.actions == nil and {} or entries(value.actions, "actions", scope, false)
	scope.badges = value.badges == nil and {} or entries(value.badges, "badges", scope, true)
	return scope
end

local function discover(context: string?, primary: string?)
	local candidates, seen = {}, {}
	for _, start in ipairs({ context or "", primary or "" }) do
		local dir = start:gsub("/+$", "")
		if start:sub(1, 1) == "/" then
			repeat
				local path = dir == "" and "/" or dir
				if not seen[path] then
					seen[path] = true
					table.insert(candidates, path)
				end
				dir = dir:match("^(.*)/[^/]+$")
			until dir == nil
		end
	end
	if tern.fs.exists(USER_FILE) then
		local user = read_object(USER_FILE).environments
		assert(type(user) == "table" and not is_array(user), USER_FILE .. ": expected an environments object")
		local home = tern.getenv("HOME")
		for _, dir in ipairs(candidates) do
			local entry = user[dir]
			if entry == nil and home and (dir == home or dir:sub(1, #home + 1) == home .. "/") then
				entry = user["~" .. dir:sub(#home + 1)]
			end
			if entry ~= nil then
				return entry ~= false and parse(entry, dir, USER_FILE) or nil
			end
		end
	end
	for _, dir in ipairs(candidates) do
		local file = path_join(dir, REPO_FILE)
		if tern.fs.exists(file) then
			return parse(read_object(file), dir, file)
		end
	end
	return nil
end

function environment.discover(context: string?, primary: string?)
	local ok, result = pcall(discover, context, primary)
	if not ok then
		return nil, "Worktree environments: " .. tostring(result)
	end
	return result, nil
end

function environment.edit(cx)
	local ok, err = pcall(function()
		if not tern.fs.exists(USER_FILE) then
			tern.fs.mkdir(tern.plugin.data)
			tern.fs.write(USER_FILE, '{\n  "environments": {}\n}\n')
		end
		cx:open(USER_FILE)
	end)
	if not ok then
		cx:toast("error", "Could not open worktree environments", tostring(err))
	end
end

local function url_encode(value: string): string
	return (value:gsub("[^%w%.%-%_~]", function(char)
		return ("%%%02X"):format(char:byte())
	end))
end

function environment.resolve(scope, entry, project, w)
	local vars = { workspace = scope.root }
	if project and w then
		vars.root = project.root
		vars.repo = project.name
		vars.path = w.path
		vars.branch = w.branch
		vars.name = lib.worktree_name(w.branch)
	end
	if entry.link then
		return { link = (entry.link:gsub("{([^{}]*)}", function(var)
			return url_encode(vars[var])
		end)) }
	end
	local command = entry.command
	local argv = table.create(#command)
	argv[1] = command[1]
	for i = 2, #command do
		argv[i] = (command[i]:gsub("{([^{}]*)}", vars))
	end
	local cwd = if entry.cwd == "repo" then vars.root elseif entry.cwd == "worktree" then vars.path else scope.root
	if argv[1]:sub(1, 1) ~= "/" and argv[1]:find("/", 1, true) then
		argv[1] = path_join(cwd, argv[1])
	end
	return { argv = argv, cwd = cwd }
end

function environment.approved(entry): boolean
	return tern.kv.get(entry.key) == entry.signature
end

function environment.approve(entry)
	tern.kv.set(entry.key, entry.signature)
end

function environment.run(target, cb)
	local ok, err = pcall(tern.process.run, target.argv, { cwd = target.cwd, timeout_ms = 30000 }, function(result)
		if result.timed_out then
			cb(nil, "Command timed out")
		elseif result.status ~= 0 then
			local detail = (result.stderr or ""):match("[^\r\n]+") or "Exit status " .. tostring(result.status)
			cb(nil, detail)
		else
			cb(result.stdout or "", nil)
		end
	end)
	if not ok then
		cb(nil, tostring(err))
	end
end

return environment
