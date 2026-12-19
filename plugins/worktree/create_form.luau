local lib = require("./lib")

local form = {}
local MATCH_LIMIT = 100

function form.open(root: string?)
	return { mode = "existing", root = root, query = "", name = "", base_query = "" }
end

function form.branch(f): string?
	if f.mode == "new" then
		return f.name ~= "" and f.name or nil
	end
	return f.selection and f.selection.name
end

function form.bases(f, project)
	local options = project and project.branches
	if not options or #options == 0 then
		options = { project and project.default_base or "HEAD" }
	end
	local query = f.base_query:lower()
	if query == "" then
		return options, #options
	end
	local matches = {}
	for _, option in ipairs(options) do
		if option:lower():find(query, 1, true) then
			table.insert(matches, option)
		end
	end
	return matches, #options
end

function form.prepare(f, project)
	f.selection = nil
	f.matches = {}
	f.match_count = 0
	f.error = nil
	f.path, f.path_error, f.template, f.source = nil, nil, nil, nil
	if not project then
		return
	end
	if f.mode == "existing" then
		local query = f.query:lower()
		for _, option in ipairs(project.branch_choices) do
			if query == "" or option.label:lower():find(query, 1, true) then
				f.match_count += 1
				if f.match_count <= MATCH_LIMIT then
					table.insert(f.matches, option)
					if option.ref == f.ref and not option.checkout then
						f.selection = option
					end
				end
			end
		end
	elseif f.name ~= "" and project.branch_names[f.name] then
		f.error = "This branch already exists. Use Existing branch."
	end
	f.template, f.source = lib.location(project.root)
	local branch = form.branch(f)
	f.path, f.path_error = lib.resolve_location(f.template, project.root, branch)
	if f.path and branch and tern.fs.exists(f.path) then
		f.path_error = "Already exists"
	end
end

function form.request(f, project)
	if not project then
		return nil
	end
	form.prepare(f, project)
	local branch = form.branch(f)
	if not branch or not f.path or f.path_error or f.error then
		return nil
	end
	if f.mode == "new" then
		return { name = branch, path = f.path, base = f.base or project.default_base }
	end
	return { name = branch, path = f.path, ref = f.selection.ref, remote = f.selection.remote }
end

function form.move(f, delta: number)
	local matches = f.matches or {}
	local index = if delta > 0 then 0 else #matches + 1
	for i, option in ipairs(matches) do
		if f.ref == option.ref and not option.checkout then
			index = i
			break
		end
	end
	for i = index + delta, if delta > 0 then #matches else 1, delta do
		local option = matches[i]
		if not option.checkout then
			f.ref = option.ref
			return
		end
	end
end

return form
