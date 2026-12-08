-- Harness Settings — the playtest-time controls baked into BranchStage.
-- Admin-panel-style, but they belong to the harness, not to any game:
-- lighting, gravity, movement, camera, baseplate. Games never read these;
-- the harness applies them to the experience around the game.
-- Pure data + validation (no services), so it is headlessly testable.
local Settings = {}

-- Each entry: default, kind (number|boolean), min/max for numbers, step,
-- label for the settings panel, apply = which harness applier handles it.
Settings.Definitions = {
	TimeOfDay = { default = 14, kind = "number", min = 0, max = 24, step = 0.5, label = "Time of day" },
	Brightness = { default = 2, kind = "number", min = 0, max = 5, step = 0.25, label = "Lighting brightness" },
	Gravity = { default = 196.2, kind = "number", min = 0, max = 500, step = 5, label = "Gravity" },
	WalkSpeed = { default = 16, kind = "number", min = 0, max = 100, step = 1, label = "Walk speed" },
	JumpPower = { default = 50, kind = "number", min = 0, max = 200, step = 5, label = "Jump power" },
	FieldOfView = { default = 70, kind = "number", min = 20, max = 120, step = 1, label = "Camera field of view" },
	ShowGrid = { default = true, kind = "boolean", label = "Baseplate grid (studs)", harnessOnly = true },
	BaseplateVisible = { default = true, kind = "boolean", label = "Baseplate visible", harnessOnly = true },
	FreeFallRespawn = { default = true, kind = "boolean", label = "Respawn after falling off" },
}

function Settings.defaults()
	local out = {}
	for key, def in pairs(Settings.Definitions) do
		out[key] = def.default
	end
	return out
end

-- Returns (ok, valueOrError). Unknown keys and out-of-range values are
-- rejected, never clamped silently — the panel shows the rejection.
function Settings.validate(key, value)
	local def = Settings.Definitions[key]
	if not def then
		return false, "unknown setting: " .. tostring(key)
	end
	if def.kind == "number" then
		if type(value) ~= "number" then
			return false, key .. " must be a number"
		end
		if value < def.min or value > def.max then
			return false, ("%s must be between %s and %s"):format(key, def.min, def.max)
		end
		return true, value
	elseif def.kind == "boolean" then
		if type(value) ~= "boolean" then
			return false, key .. " must be true or false"
		end
		return true, value
	end
	return false, "bad definition for " .. key
end

return Settings
