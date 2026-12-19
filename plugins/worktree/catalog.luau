local git = require("./git")

local catalog = {}

function catalog.load(root: string?, scope, fetch: boolean, on_fetch_error, done)
	local roots = if scope then scope.repos elseif root then { root } else {}
	local pending = #roots
	if pending == 0 then
		done({}, {})
		return
	end
	local results, errors = {}, {}
	for i, dir in ipairs(roots) do
		local function listed(project, err)
			results[i] = project
			if err then
				errors[i] = if scope then dir .. ": " .. err else err
			end
			pending -= 1
			if pending ~= 0 then
				return
			end
			local projects, diagnostics, seen = {}, {}, {}
			for index = 1, #roots do
				local result = results[index]
				if result and not seen[result.root] then
					seen[result.root] = true
					table.insert(projects, result)
				end
				if errors[index] then
					table.insert(diagnostics, errors[index])
				end
			end
			done(projects, diagnostics)
		end
		if scope and not tern.fs.exists((dir == "/" and "" or dir) .. "/.git") then
			listed(nil, "No Git checkout at this path")
		elseif fetch then
			git.fetch(dir, function(_, err)
				if err then
					on_fetch_error(dir, err)
				end
				git.list(dir, listed)
			end)
		else
			git.list(dir, listed)
		end
	end
end

return catalog
