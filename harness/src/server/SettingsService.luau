-- SettingsService (server): owns the live harness-settings state.
--
-- TOUCHED-ONLY RULE (v0.3, from live playtest feedback): the harness only
-- ever applies a setting the playtester has explicitly changed (this
-- session or in saved prefs). Untouched settings are NEVER written to the
-- world. In overlay mode especially, the game owns its lighting, gravity,
-- character tuning and sky — one toggle must not stamp harness defaults
-- over all of them (the v0.2 bug: toggling the baseplate also reset the
-- time of day and killed the night sky, because set() applied everything).
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Settings = require(ReplicatedStorage:WaitForChild("BranchStageShared"):WaitForChild("Settings"))

local SettingsService = {}
local state = Settings.defaults()
local touched = {} -- key -> true, only these are ever applied or persisted
local store = nil
pcall(function()
	store = DataStoreService:GetDataStore("BranchStagePrefs_v2")
end)

local function applyCharacterKey(player, key)
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		return
	end
	if key == "WalkSpeed" then
		humanoid.WalkSpeed = state.WalkSpeed
	elseif key == "JumpPower" then
		humanoid.JumpPower = state.JumpPower
	end
end

local function applyKey(key)
	workspace:SetAttribute("BranchStageSetting_" .. key, state[key])
	if key == "TimeOfDay" then
		Lighting.ClockTime = state.TimeOfDay
	elseif key == "Brightness" then
		Lighting.Brightness = state.Brightness
	elseif key == "Gravity" then
		workspace.Gravity = state.Gravity
	elseif key == "WalkSpeed" or key == "JumpPower" then
		for _, player in ipairs(Players:GetPlayers()) do
			applyCharacterKey(player, key)
		end
	elseif key == "BaseplateVisible" or key == "ShowGrid" then
		-- Harness-world only: no-ops when the harness baseplate doesn't
		-- exist (overlay mode), never touches game content.
		local plate = workspace:FindFirstChild("BranchStageBaseplate")
		if plate then
			plate.Transparency = state.BaseplateVisible and 0 or 1
			plate.TopSurface = state.ShowGrid and Enum.SurfaceType.Studs or Enum.SurfaceType.Smooth
		end
	end
	-- FieldOfView is client-side (clients follow the attribute).
	-- FreeFallRespawn is read by the watcher loop below.
end

local function persist(player)
	if not store or not player then
		return
	end
	local saved = {}
	for key in pairs(touched) do
		saved[key] = state[key]
	end
	pcall(function()
		store:SetAsync("prefs/" .. player.UserId, saved)
	end)
end

function SettingsService.get(key)
	return state[key]
end

function SettingsService.set(player, key, value)
	local ok, result = Settings.validate(key, value)
	if not ok then
		return false, result
	end
	state[key] = result
	touched[key] = true
	applyKey(key)
	persist(player)
	return true, result
end

function SettingsService.init(remoteEvent, _applyOnInit)
	-- Publish defaults as attributes for rendering ONLY. Nothing is applied
	-- to the world at boot, in any mode.
	for key, value in pairs(state) do
		workspace:SetAttribute("BranchStageSetting_" .. key, value)
	end
	workspace:SetAttribute("BranchStageTouched", "")

	Players.PlayerAdded:Connect(function(player)
		if store then
			pcall(function()
				local saved = store:GetAsync("prefs/" .. player.UserId)
				if type(saved) == "table" then
					for key, value in pairs(saved) do
						local ok, v = Settings.validate(key, value)
						if ok then
							state[key] = v
							touched[key] = true
							applyKey(key)
						end
					end
				end
			end)
		end
		player.CharacterAdded:Connect(function()
			task.wait(0.2)
			for key in pairs(touched) do
				applyCharacterKey(player, key)
			end
		end)
	end)

	-- Fall respawn watcher: active only when the playtester turned it on.
	task.spawn(function()
		while true do
			task.wait(2)
			if touched.FreeFallRespawn and state.FreeFallRespawn then
				for _, player in ipairs(Players:GetPlayers()) do
					local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
					if root and root.Position.Y < -150 then
						player:LoadCharacter()
					end
				end
			end
		end
	end)

	remoteEvent.OnServerEvent:Connect(function(player, action, key, value)
		if action == "Set" then
			SettingsService.set(player, key, value)
		elseif action == "ResetAll" then
			-- Forget preferences. Values already applied to the world stay
			-- until the server restarts (the harness cannot know a game's
			-- own defaults to restore them to).
			touched = {}
			state = Settings.defaults()
			for k, v in pairs(state) do
				workspace:SetAttribute("BranchStageSetting_" .. k, v)
			end
			persist(player)
		end
	end)
end

return SettingsService
