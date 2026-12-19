local lib = require("./lib")

local git = {}

local LIST_TIMEOUT_MS = 20000
local STEP_TIMEOUT_MS = 60000

local function run(argv: { string }, cwd: string?, timeout_ms: number, cb)
	local finished = false
	local function finish(res, err)
		if finished then
			return
		end
		finished = true
		cb(res, err)
	end
	local ok, err = pcall(tern.process.run, argv, {
		cwd = cwd,
		timeout_ms = timeout_ms,
	}, function(res)
		finish(res, nil)
	end)
	if not ok then
		finish(nil, tostring(err))
	end
end

local function command_error(label: string, res, run_err): string
	if run_err then
		return label .. ": " .. run_err
	end
	if res == nil then
		return label .. ": no result"
	end
	if res.timed_out then
		return label .. ": timed out"
	end
	local output = (res.stdout or "") .. "\n" .. (res.stderr or "")
	local detail = output:match("([^\r\n]+)") or ("exit status " .. tostring(res.status))
	return label .. ": " .. detail
end

function git.expand_home(path: string): string
	if path:sub(1, 1) ~= "~" then
		return path
	end
	local home = tern.getenv("HOME")
	if home == nil then
		return path
	end
	return path == "~" and home or (home .. path:sub(2))
end

-- --all makes a repository without remotes succeed instead of failing.
function git.fetch(root: string, cb)
	run({ "git", "-C", root, "fetch", "--all", "--prune" }, root, STEP_TIMEOUT_MS, function(res, run_err)
		if run_err or not res or res.status ~= 0 or res.timed_out then
			cb(res, command_error("git fetch --all --prune", res, run_err))
			return
		end
		cb(res, nil)
	end)
end

function git.list(root: string, cb)
	run({ "git", "worktree", "list", "--porcelain", "-z" }, root, LIST_TIMEOUT_MS, function(list, run_err)
		if run_err or not list or list.status ~= 0 or list.timed_out then
			cb(nil, command_error("git worktree list --porcelain", list, run_err))
			return
		end
		local output = list.stdout or ""

		run({
			"git", "for-each-ref",
			"--format=%(upstream:track)%09%(refname)%09%(refname:short)%09%(symref)",
			"refs/heads", "refs/remotes",
		}, root, LIST_TIMEOUT_MS, function(refs)
			local branches: { string } = { }
			local first_local: string? = nil
			local choices = {}
			local branch_names = {}
			local seen: { [string]: boolean } = { }
			local local_names: { [string]: string } = { }
			local remote_names: { [string]: string } = { }
			local gone: { [string]: boolean } = { }
			local origin_head: string? = nil
			local refs_ok = refs and refs.status == 0 and not refs.timed_out and type(refs.stdout) == "string"

			if refs_ok then
				for line in refs.stdout:gmatch("[^\r\n]+") do
					local track, ref, name, symref = line:match("^(.-)\t([^\t]+)\t([^\t]+)\t(.*)$")
					if ref and name then
						local local_branch = ref:match("^refs/heads/(.+)$")
						if local_branch then
							first_local = first_local or name
							local_names[local_branch] = name
							branch_names[local_branch] = true
							table.insert(choices, { name = local_branch, ref = ref, label = local_branch })
							gone[local_branch] = track == "[gone]"
						else
							remote_names[ref] = name
							local remote_label = symref == "" and ref:match("^refs/remotes/(.+)$")
							local remote_branch = remote_label and remote_label:match("^[^/]+/(.+)$")
							if remote_branch and not local_names[remote_branch] then
								branch_names[remote_branch] = true
								table.insert(choices, { name = remote_branch, ref = ref, label = remote_label, remote = true })
							end
							if ref == "refs/remotes/origin/HEAD" and symref ~= "" then
								origin_head = symref
							end
						end
						if (local_branch or symref == "") and not seen[name] then
							seen[name] = true
							table.insert(branches, name)
						end
					end
				end
			end

			local tree = lib.parse_git_list(output, gone)
			if not tree.root then
				cb(nil, tree.errors[1])
				return
			end

			local project = tree.projects[1]
			local main_branch = project.worktrees[1].branch
			local default_base = remote_names["refs/remotes/origin/develop"]
				or (origin_head and remote_names[origin_head])
				or remote_names["refs/remotes/origin/main"]
				or remote_names["refs/remotes/origin/master"]
				or local_names[main_branch]
				or first_local
				or "HEAD"

			project.branches = branches
			local checkouts = {}
			for _, worktree in ipairs(project.worktrees) do
				checkouts[worktree.branch] = worktree.path
			end
			for _, option in ipairs(choices) do
				option.checkout = checkouts[option.name]
			end
			project.branch_choices = choices
			project.branch_names = branch_names
			project.default_base = default_base
			cb(project, nil)
		end)
	end)
end

function git.pull(root: string, w, cb)
	run({ "git", "-C", w.path, "pull", "--ff-only" }, root, STEP_TIMEOUT_MS, function(res, run_err)
		if run_err or not res or res.status ~= 0 or res.timed_out then
			cb(res, command_error("git pull --ff-only", res, run_err))
			return
		end
		cb(res, nil)
	end)
end

function git.create(root: string, request, cb)
	local path, branch = request.path, request.name
	local exists_ok, exists = pcall(tern.fs.exists, path)
	if not exists_ok then
		cb(nil, "could not check worktree path: " .. tostring(exists))
		return
	end
	if exists then
		cb(nil, "worktree path already exists: " .. path)
		return
	end

	local function add(argv: { string })
		run(argv, root, STEP_TIMEOUT_MS, function(res, run_err)
			if run_err or not res or res.status ~= 0 or res.timed_out then
				cb(res, command_error("git worktree add " .. branch, res, run_err))
			else
				cb(res, nil)
			end
		end)
	end
	if request.base then
		add({ "git", "worktree", "add", "--no-track", "-b", branch, "--", path, request.base })
	elseif request.remote then
		add({ "git", "worktree", "add", "--track", "-b", branch, "--", path, request.ref })
	else
		run({ "git", "show-ref", "--verify", "--quiet", request.ref }, root, STEP_TIMEOUT_MS, function(res, run_err)
			if run_err or not res or res.status ~= 0 or res.timed_out then
				cb(res, command_error("Could not verify local branch " .. branch, res, run_err))
			else
				add({ "git", "worktree", "add", "--no-guess-remote", "--", path, branch })
			end
		end)
	end
end

function git.remove(root: string, w, cb)
	run({ "git", "-C", w.path, "status", "--porcelain" }, root, STEP_TIMEOUT_MS, function(status, run_err)
		if run_err or not status or status.status ~= 0 or status.timed_out then
			cb(status, command_error("git status --porcelain", status, run_err))
			return
		end
		if (status.stdout or "") ~= "" then
			local detail = (status.stdout or ""):match("([^\r\n]+)") or "uncommitted changes"
			cb(status, "worktree has uncommitted changes; commit or discard them before removing: " .. detail)
			return
		end

		run({ "git", "-C", root, "worktree", "remove", "--", w.path }, root, STEP_TIMEOUT_MS, function(res, remove_err)
			if remove_err or not res or res.status ~= 0 or res.timed_out then
				cb(res, command_error("git worktree remove " .. w.path, res, remove_err))
				return
			end
			if w.branch == "" then
				cb(res, nil)
				return
			end
			run({ "git", "-C", root, "branch", w.gone and "-D" or "-d", "--", w.branch },
				root, STEP_TIMEOUT_MS, function(branch_res, branch_err)
				if branch_err or not branch_res or branch_res.status ~= 0 or branch_res.timed_out then
					cb(branch_res, command_error("git branch " .. w.branch, branch_res, branch_err))
					return
				end
				cb(branch_res, nil)
			end)
		end)
	end)
end

return git
