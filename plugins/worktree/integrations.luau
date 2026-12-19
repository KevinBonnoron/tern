local environment = require("./environment")

local integrations = {}

local function first_pending(scope)
	for _, entry in ipairs(scope.badges) do
		if not environment.approved(entry) then
			return entry
		end
	end
	return nil
end

function integrations.clear(state, scope)
	state.environment = scope
	state.badge_paths = {}
	state.badge_pending = scope and first_pending(scope)
	state.integration_review = nil
end

local function lookup(scope, entry)
	if scope then
		for _, current in ipairs(if entry.badge then scope.badges else scope.actions) do
			if current.key == entry.key and current.signature == entry.signature then
				return current
			end
		end
	end
	return nil
end

local function current_scope(state)
	return environment.discover(state.context, state.primary_hint or state.root)
end

function integrations.refresh_badges(state, cx, redraw)
	local scope = state.environment
	if not scope or #scope.badges == 0 then
		return
	end
	state.badge_pending = first_pending(scope)
	local token = (state.badge_token or 0) + 1
	state.badge_token = token
	local current = current_scope(state)
	for _, entry in ipairs(scope.badges) do
		if lookup(current, entry) and environment.approved(entry) then
			environment.run(environment.resolve(scope, entry), function(output, err)
				if state.environment ~= scope or state.badge_token ~= token then
					return
				end
				state.badge_paths[entry.id] = nil
				if err then
					cx:toast("error", "Badge: " .. entry.label, err)
				else
					local paths = {}
					for path in output:gmatch("[^\r\n]+") do
						if path:sub(1, 1) == "/" then
							paths[path] = true
						end
					end
					state.badge_paths[entry.id] = paths
				end
				redraw()
			end)
		else
			state.badge_paths[entry.id] = nil
		end
	end
end

local function current_entry(state, cx, entry)
	local scope = current_scope(state)
	local current = lookup(scope, entry)
	if current then
		return scope, current
	end
	cx:toast("warning", "Worktree environment changed", "Refresh before using this integration")
	return nil
end

function integrations.begin(state, cx, entry, project, w, launch)
	if state.loading or state.running or state.integration_review or not entry then
		return
	end
	local scope, current = current_entry(state, cx, entry)
	if not scope then
		return
	end
	local target = environment.resolve(scope, current, project, w)
	if environment.approved(current) then
		launch(current, target)
	else
		state.integration_review = { entry = current, target = target, source = scope.source }
	end
end

function integrations.confirm(state, cx, launch)
	local review = state.integration_review
	state.integration_review = nil
	if not review or state.running then
		return
	end
	local scope, entry = current_entry(state, cx, review.entry)
	if not scope then
		return
	end
	local ok, err = pcall(environment.approve, entry)
	if not ok then
		cx:toast("error", "Could not save worktree integration approval", tostring(err))
		return
	end
	launch(entry, review.target)
end

return integrations
