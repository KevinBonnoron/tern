--!strict
-- Shared helpers: locate a git repo and parse its worktrees into the data
-- the lens and block views draw from.

local lib = {}

type Worktree = {
	path: string,
	branch: string,
	gone: boolean,
	current: boolean,
}

type Tree = {
	root: string?,
	projects: { { root: string, name: string, worktrees: { Worktree } } },
	errors: { string },
}

-- `.git` is a directory in the main checkout and a file in linked worktrees.
function lib.find_git_root(dir: string): string?
	local d = dir:gsub("/+$", "")
	while d ~= "" do
		if tern.fs.exists(d .. "/.git") then
			return d
		end
		d = d:match("^(.*)/[^/]+$") or ""
	end
	if dir:sub(1, 1) == "/" and tern.fs.exists("/.git") then
		return "/"
	end
	return nil
end

local function parse_porcelain(output: string, worktrees: { Worktree }, gone: { [string]: boolean })
	local worktree: Worktree? = nil
	local separator = if output:find("\0", 1, true) then "[^%z]+" else "[^\r\n]+"
	for line in output:gmatch(separator) do
		if line:sub(1, 9) == "worktree " then
			worktree = { path = line:sub(10), branch = "", current = #worktrees == 0, gone = false }
			table.insert(worktrees, worktree)
		elseif worktree and line:sub(1, 18) == "branch refs/heads/" then
			local branch = line:sub(19)
			worktree.branch = branch
			worktree.gone = gone[branch] == true
		end
	end
end

local function parse_plain(output: string, worktrees: { Worktree }, gone: { [string]: boolean })
	for line in output:gmatch("[^\r\n]+") do
		local path, branch = line:match("^(.-)%s+%x+%s+%[([^%[]+)%]")
		if not path then
			path = line:match("^(.-)%s+%x+%s+%(detached HEAD%)") or line:match("^(.-)%s+%(bare%)")
			branch = ""
		end
		if not path or path:sub(1, 1) ~= "/" then
			table.clear(worktrees)
			return
		end
		table.insert(worktrees, {
			path = path,
			branch = branch,
			gone = branch ~= "" and gone[branch] == true,
			current = #worktrees == 0,
		})
	end
end

function lib.parse_git_list(output: string, gone: { [string]: boolean }): Tree
	local worktrees: { Worktree } = {}
	if output:sub(1, 9) == "worktree " then
		parse_porcelain(output, worktrees, gone)
	else
		parse_plain(output, worktrees, gone)
	end
	local main = worktrees[1]
	if not main then
		return { projects = {}, errors = { "Unable to parse git worktree list output" } }
	end
	local root = main.path
	return { root = root, projects = { { root = root, name = root:match("([^/]+)$") or root, worktrees = worktrees } }, errors = {} }
end

function lib.saved_root(): string?
	local saved = tern.kv.get("worktree.gitRoot")
	if type(saved) == "string" and tern.fs.exists(saved .. "/.git") then
		return saved
	end
	return nil
end

lib.DEFAULT_LOCATION = ".worktrees/{name}"

function lib.worktree_name(branch: string): string
	local id = branch:lower():match("genaisaasp%-?(%d+)")
	if id then
		return "genaisaasp-" .. id
	end
	local n = branch:match("^%a+/(%d+)")
	if n then
		return n
	end
	return (branch:gsub("/", "-")):lower()
end

local function location_key(root: string?): string
	if not root then
		return "worktree.location"
	end
	return "worktree.location." .. tern.base64.encode(root, { url = true })
end

-- The template saved for one scope (nil root: the global default), without inheritance.
function lib.location_override(root: string?): string?
	local value = tern.kv.get(location_key(root))
	return if type(value) == "string" and value ~= "" then value else nil
end

-- Returns the effective template and where it comes from: "repo", "global" or "default".
function lib.location(root: string?): (string, string)
	local own = root and lib.location_override(root)
	if own then
		return own, "repo"
	end
	local global = lib.location_override(nil)
	if global then
		return global, "global"
	end
	return lib.DEFAULT_LOCATION, "default"
end

function lib.set_location(root: string?, template: string?)
	tern.kv.set(location_key(root), template)
end

function lib.check_location(template: string): string?
	if template:match("^%s*$") then
		return "The location is empty"
	end
	for var in template:gmatch("{([^{}]*)}") do
		if var ~= "name" and var ~= "branch" and var ~= "repo" then
			return "Unknown variable {" .. var .. "}; use {name}, {branch} or {repo}"
		end
	end
	if not template:find("{name}", 1, true) and not template:find("{branch}", 1, true) then
		return "Include {name} or {branch} so each worktree gets its own directory"
	end
	return nil
end

local function normalize(path: string): string
	local parts: { string } = { }
	for part in path:gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 then
				table.remove(parts)
			end
		elseif part ~= "." then
			table.insert(parts, part)
		end
	end
	return "/" .. table.concat(parts, "/")
end

-- Without a branch, {name} and {branch} stay as placeholders for the preview.
function lib.resolve_location(template: string, root: string, branch: string?): (string?, string?)
	local err = lib.check_location(template)
	if err then
		return nil, err
	end
	local vars = {
		name = branch and lib.worktree_name(branch) or "{name}",
		branch = branch or "{branch}",
		repo = root:match("([^/]+)$") or root,
	}
	local path = template:gsub("{(%w+)}", vars)
	if path == "~" or path:sub(1, 2) == "~/" then
		local home = tern.getenv("HOME")
		if not home then
			return nil, "HOME is not set in the Tern environment"
		end
		path = home .. path:sub(2)
	elseif path:sub(1, 1) ~= "/" then
		path = root .. "/" .. path
	end
	path = normalize(path)
	local base = normalize(root)
	if path == "/" or path == base or base:sub(1, #path + 1) == path .. "/" then
		return nil, "The location would contain the repository itself"
	end
	return path, nil
end

return lib
