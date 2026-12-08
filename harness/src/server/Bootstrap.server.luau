-- BranchStage server bootstrap. Runs before any game code.
-- Guarantees the empty-harness experience: with no game mounted the place
-- is a clean baseplate with a spawn — an editor-like empty document.
-- Also owns the harness remotes and services (settings, notes).
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")

local shared = ReplicatedStorage:WaitForChild("BranchStageShared")
local Registry = require(shared:WaitForChild("Registry"))
local Dispatcher = require(script.Parent:WaitForChild("Dispatcher"))
local SettingsService = require(script.Parent:WaitForChild("SettingsService"))
local NotesService = require(script.Parent:WaitForChild("NotesService"))
local ManifestService = require(script.Parent:WaitForChild("ManifestService"))

local function ensureBaseplate()
	if workspace:FindFirstChild("BranchStageBaseplate") then
		return
	end
	local plate = Instance.new("Part")
	plate.Name = "BranchStageBaseplate"
	plate.Size = Vector3.new(512, 1, 512)
	plate.Position = Vector3.new(0, -0.5, 0)
	plate.Anchored = true
	plate.Material = Enum.Material.SmoothPlastic
	plate.Color = Color3.fromRGB(91, 93, 105)
	plate.TopSurface = Enum.SurfaceType.Studs
	plate.Parent = workspace

	local spawn = Instance.new("SpawnLocation")
	spawn.Name = "BranchStageSpawn"
	spawn.Size = Vector3.new(6, 1, 6)
	spawn.Position = Vector3.new(0, 0.5, 0)
	spawn.Anchored = true
	spawn.Neutral = true
	spawn.Parent = workspace
end

-- Harness remotes: one folder, created here, never by a game.
local remotes = Instance.new("Folder")
remotes.Name = "BranchStageRemotes"
local settingsEvent = Instance.new("RemoteEvent")
settingsEvent.Name = "SettingsEvent"
settingsEvent.Parent = remotes
local notesEvent = Instance.new("RemoteEvent")
notesEvent.Name = "NotesEvent"
notesEvent.Parent = remotes
local notesFunction = Instance.new("RemoteFunction")
notesFunction.Name = "NotesFunction"
notesFunction.Parent = remotes
local switchEvent = Instance.new("RemoteEvent")
switchEvent.Name = "SwitchEvent" -- branch switching lives with the harness (Amendment B)
switchEvent.Parent = remotes
local manifestEvent = Instance.new("RemoteEvent")
manifestEvent.Name = "ManifestEvent" -- dynamic manifest pushes (Amendment G)
manifestEvent.Parent = remotes
local manifestFunction = Instance.new("RemoteFunction")
manifestFunction.Name = "ManifestFunction"
manifestFunction.Parent = remotes
remotes.Parent = ReplicatedStorage
ManifestService.init(Registry, manifestEvent, manifestFunction)

if Registry.overlay then
	-- Overlay mode: the harness was injected into a game's own project.
	-- The game provides the world and boots itself; the harness provides
	-- shell, settings, notes, and branch identity for this build.
	workspace:SetAttribute("BranchStageMode", "Branch")
	workspace:SetAttribute("BranchStagePack", Registry.overlayBranch or "main-clean")
	if Registry.game then
		workspace:SetAttribute("BranchStageGame", Registry.game.id)
	end
	SettingsService.init(settingsEvent, false)
	NotesService.init(Registry.game and Registry.game.id or nil,
		Registry.overlayBranch or "main-clean", notesEvent, notesFunction)
else
	ensureBaseplate()
	SettingsService.init(settingsEvent)
end

-- Branch switching: reload the player into a reserved server of this same
-- place with the chosen pack in teleport data (DESIGN.md §2.3). The new
-- server's bootstrap reads it and the dispatcher boots that branch.
local TeleportService = game:GetService("TeleportService")
switchEvent.OnServerEvent:Connect(function(player, slug)
	if type(slug) ~= "string" then
		return
	end
	-- Multi-place switching (overlay universes): "place:<placeId>:<slug>"
	-- teleports to another place in the same universe — the branch places
	-- model where the start place is main and each branch has its place.
	local placeIdStr, placeSlug = slug:match("^place:(%d+):(.+)$")
	if placeIdStr then
		local targetPlace = tonumber(placeIdStr)
		-- Only allow targets the manifest (dynamic) or registry (baked
		-- fallback) actually lists.
		local allowed = ManifestService.isAllowedPlace(targetPlace)
		if not allowed then
			warn("[BranchStage] switch to unlisted place refused: " .. slug)
			return
		end
		local ok, err = pcall(function()
			TeleportService:Teleport(targetPlace, player, {
				branchStage = { pack = placeSlug, registryBuild = Registry.buildId },
			})
		end)
		if not ok then
			warn("[BranchStage] place teleport failed: " .. tostring(err))
		end
		return
	end
	local code = TeleportService:ReserveServer(game.PlaceId)
	local ok, err = pcall(function()
		TeleportService:TeleportToPrivateServer(game.PlaceId, code, { player }, nil, {
			branchStage = { pack = slug, registryBuild = Registry.buildId },
		})
	end)
	if not ok then
		warn("[BranchStage] branch switch teleport failed: " .. tostring(err))
	end
end)

local started = false
local function start(requested)
	if started or Registry.overlay then
		return -- overlay mode was fully initialised above; the game boots itself
	end
	started = true
	local mode, context = Dispatcher.run(Registry, requested)
	-- Notes scope is known only now: (game, active pack) — or the shell scope.
	local gameId = Registry.game and Registry.game.id or nil
	local packSlug = context and context.PackSlug or nil
	if mode == "Shell" then
		packSlug = "shell"
	end
	NotesService.init(gameId, packSlug, notesEvent, notesFunction)
end

Players.PlayerAdded:Connect(function(player)
	local requested = nil
	local joinData = player:GetJoinData()
	if joinData and joinData.TeleportData and type(joinData.TeleportData) == "table" then
		local bs = joinData.TeleportData.branchStage
		if type(bs) == "table" and bs.registryBuild == Registry.buildId then
			requested = bs.pack
		end
	end
	start(requested)
end)

-- If nobody joins (e.g. a headless smoke run), still prove the harness boots.
task.delay(5, function()
	start(nil)
end)

