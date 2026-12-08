-- Dispatcher: decides the server mode, applies the active pack's deltas in
-- composition order (DESIGN.md §4), and hands off to the mounted game.
-- Contains no game-specific knowledge: games are reached only through the
-- GameMount contract (a ModuleScript named by the registry's entryModule,
-- exposing Start(context)).
local ServerStorage = game:GetService("ServerStorage")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Harness = require(ReplicatedStorage:WaitForChild("BranchStageShared"):WaitForChild("Harness"))

local Dispatcher = {}

local function findPack(registry, slug)
	for _, pack in ipairs(registry.packs) do
		if pack.slug == slug then
			return pack
		end
	end
	return nil
end

-- Build the context object handed to the game. This is the ONLY surface a
-- game is allowed to depend on (DESIGN.md §A.4).
local function buildContext(registry, pack, gameMount)
	local datasets = {}
	local config = {}

	if gameMount then
		local dsFolder = gameMount:FindFirstChild("Datasets")
		if dsFolder then
			for _, mod in ipairs(dsFolder:GetChildren()) do
				if mod:IsA("ModuleScript") then
					local ok, value = pcall(require, mod)
					if ok then
						datasets[mod.Name] = value
					end
				end
			end
		end
		local cfgMod = gameMount:FindFirstChild("Config")
		if cfgMod and cfgMod:IsA("ModuleScript") then
			local ok, value = pcall(require, cfgMod)
			if ok and type(value) == "table" then
				config = value
			end
		end
	end

	-- Named systems (Form 4): the game's Systems/ modules by name; a pack's
	-- Variants/ replace entries wholesale. Games reach systems only through
	-- context.Systems / GetSystem, never by requiring the module directly.
	local systems = {}
	if gameMount then
		local sysFolder = gameMount:FindFirstChild("Systems")
		if sysFolder then
			for _, mod in ipairs(sysFolder:GetChildren()) do
				if mod:IsA("ModuleScript") then
					systems[mod.Name] = mod
				end
			end
		end
	end
	local tombstones = {}
	local additiveRoot = nil

	-- Composition (DESIGN.md §4): dataset swaps + config overrides from the
	-- active pack are applied over the game's base tables. Packs are inert
	-- folders in ServerStorage until this moment.
	if pack and pack.instance then
		local variantsFolder = pack.instance:FindFirstChild("Variants")
		if variantsFolder then
			for _, mod in ipairs(variantsFolder:GetChildren()) do
				if mod:IsA("ModuleScript") then
					systems[mod.Name] = mod
				end
			end
		end
		additiveRoot = pack.instance:FindFirstChild("Additive")
		local tombMod = pack.instance:FindFirstChild("Tombstones")
		if tombMod and tombMod:IsA("ModuleScript") then
			local ok, list = pcall(require, tombMod)
			if ok and type(list) == "table" then
				tombstones = list
				for _, entry in ipairs(list) do
					if type(entry) == "table" and entry.id and datasets[entry.id] ~= nil then
						datasets[entry.id] = nil -- tombstoned dataset: treated as removed
					end
				end
			end
		end
		local packDatasets = pack.instance:FindFirstChild("Datasets")
		if packDatasets then
			for _, mod in ipairs(packDatasets:GetChildren()) do
				if mod:IsA("ModuleScript") then
					local ok, value = pcall(require, mod)
					if ok then
						datasets[mod.Name] = value
					end
				end
			end
		end
		local overrideMod = pack.instance:FindFirstChild("ConfigOverrides")
		if overrideMod and overrideMod:IsA("ModuleScript") then
			local ok, overrides = pcall(require, overrideMod)
			if ok and type(overrides) == "table" then
				for key, value in pairs(overrides) do
					config[key] = value
				end
			end
		end
	end

	return {
		PackSlug = pack and pack.slug or "main-clean",
		IsMainClean = pack == nil,
		Datasets = datasets,
		Config = config,
		GameMount = gameMount,
		Systems = systems, -- name -> ModuleScript (variant already applied)
		AdditiveRoot = additiveRoot, -- Folder instance or nil (Form 3)
		Tombstones = tombstones,
		GetDataset = function(id)
			return datasets[id]
		end,
		GetSystem = function(name)
			local mod = systems[name]
			if mod then
				return require(mod)
			end
			return nil
		end,
	}
end

-- Returns (mode, contextOrNil). Boots the game when a game is mounted and
-- the server is in Branch mode; in Lobby mode the game is NOT started (the
-- picker runs first, DESIGN.md §2.2/§2.3).
function Dispatcher.run(registry, requestedPackSlug)
	local branchStageFolder = ServerStorage:WaitForChild("BranchStage")
	local gameMount = branchStageFolder:FindFirstChild("GameMount")

	if not registry.game or not gameMount or not gameMount:FindFirstChild(registry.game.entryModule) then
		workspace:SetAttribute("BranchStageMode", Harness.Mode.Shell)
		return Harness.Mode.Shell, nil
	end

	-- Resolve the requested pack. Unknown or failed packs fall back to
	-- main-clean (DESIGN.md §2.3) — never a half-applied branch.
	local pack = nil
	if requestedPackSlug and requestedPackSlug ~= "main-clean" then
		local found = findPack(registry, requestedPackSlug)
		if found and found.status == "passed" then
			local packsFolder = branchStageFolder:FindFirstChild("Packs")
			local instance = packsFolder and packsFolder:FindFirstChild(found.slug)
			if instance then
				pack = table.clone(found)
				pack.instance = instance
			end
		end
		if not pack then
			warn(("[BranchStage] pack '%s' unavailable; falling back to main-clean"):format(requestedPackSlug))
		end
	end

	local mode = Harness.Mode.Branch
	workspace:SetAttribute("BranchStageMode", mode)
	workspace:SetAttribute("BranchStagePack", pack and pack.slug or "main-clean")
	workspace:SetAttribute("BranchStageGame", registry.game.id)

	local context = buildContext(registry, pack, gameMount)
	local entry = require(gameMount:WaitForChild(registry.game.entryModule))
	assert(type(entry) == "table" and type(entry.Start) == "function",
		("BranchStage: game '%s' entry module must return a table with Start(context)"):format(registry.game.id))
	print(("[BranchStage] starting game '%s' pack=%s base=%s"):format(
		registry.game.id, context.PackSlug, tostring(registry.game.baseCommit)))
	entry.Start(context)
	return mode, context
end

return Dispatcher
