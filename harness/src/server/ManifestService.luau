-- ManifestService: the dynamic branch manifest (DESIGN Amendment G).
--
-- The manifest lives in the BranchStageManifest_v1 DataStore (key
-- "manifest") and is the single source of truth for: which branches
-- exist, which staging place each is assigned to, and which commit is
-- published there. The VM reconciler writes it (Open Cloud); game
-- servers read it natively, poll it every 60s, and — on the start
-- place only — fulfil place-creation requests by growing the pool
-- with CreatePlaceAsync and writing the new IDs back.
--
-- A place file can never update its own code live, so "an update is
-- available" means: a newer build is published for this place; the
-- client offers Refresh, which teleports into a fresh server.
local DataStoreService = game:GetService("DataStoreService")
local AssetService = game:GetService("AssetService")

local ManifestService = {}

local STORE_NAME = "BranchStageManifest_v1"
local KEY = "manifest"
local POLL_SECONDS = 60

local _registry = nil
local _event = nil -- RemoteEvent: FireAllClients(manifest, notice)
local _manifest = nil
local _ownSlug = nil
local _ownPlaceId = game.PlaceId

local function bakedCommit()
	return _registry and _registry.game and _registry.game.baseCommit or ""
end

local function slugForPlace(manifest, placeId)
	if not manifest then
		return nil
	end
	if placeId == manifest.mainPlaceId then
		return "main"
	end
	for slug, b in pairs(manifest.branches or {}) do
		if b.placeId == placeId then
			return slug
		end
	end
	return nil
end

local function publishedCommitFor(manifest, slug)
	if not manifest or not slug then
		return nil
	end
	if slug == "main" then
		return manifest.mainPublishedCommit
	end
	local b = (manifest.branches or {})[slug]
	return b and b.publishedCommit or nil
end

function ManifestService.ownSlug()
	return _ownSlug
end

function ManifestService.get()
	return _manifest
end

function ManifestService.isAllowedPlace(placeId)
	if _manifest then
		if placeId == _manifest.mainPlaceId then
			return true
		end
		for _, b in pairs(_manifest.branches or {}) do
			if b.placeId == placeId then
				return true
			end
		end
	end
	if _registry and _registry.places then
		for _, entry in ipairs(_registry.places) do
			if entry.placeId == placeId then
				return true
			end
		end
	end
	return false
end

local function loadManifest()
	local store = DataStoreService:GetDataStore(STORE_NAME)
	local ok, value = pcall(function()
		return store:GetAsync(KEY)
	end)
	if ok and type(value) == "table" then
		return value
	end
	return nil
end

local function saveManifest(manifest)
	local store = DataStoreService:GetDataStore(STORE_NAME)
	pcall(function()
		store:SetAsync(KEY, manifest)
	end)
end

-- Place creation requests: only the start place fulfils them.
local function fulfilRequests()
	if not _manifest or _ownSlug ~= "main" then
		return
	end
	local want = _manifest.requests and _manifest.requests.createPlaces or 0
	if want <= 0 then
		return
	end
	task.spawn(function()
		for _ = 1, want do
			local fresh = loadManifest() or _manifest
			if not (fresh.requests and (fresh.requests.createPlaces or 0) > 0) then
				break
			end
			local n = fresh.nextPlaceNumber or 11
			local name = ("Worldspin - Staging %d"):format(n)
			workspace:SetAttribute("BranchStageProvision", ("creating %s…"):format(name))
			local ok, placeId = pcall(function()
				return AssetService:CreatePlaceAsync(name, game.PlaceId, "BranchStage branch place")
			end)
			if not ok then
				workspace:SetAttribute("BranchStageProvision", ("FAILED at '%s': %s"):format(name, string.sub(tostring(placeId), 1, 70)))
				return
			end
			table.insert(fresh.pool, placeId)
			fresh.nextPlaceNumber = n + 1
			fresh.requests.createPlaces -= 1
			saveManifest(fresh)
			_manifest = fresh
			workspace:SetAttribute("BranchStageProvision", ("created %s ✓"):format(name))
			task.wait(15)
		end
		workspace:SetAttribute("BranchStageProvision", "")
	end)
end

local function diffNotice(old, new)
	-- Returns a notice table for the client toast, or nil.
	if not new then
		return nil
	end
	local own = slugForPlace(new, _ownPlaceId)
	local newPub = publishedCommitFor(new, own)
	if newPub and newPub:sub(1, 7) ~= bakedCommit() then
		if not old or publishedCommitFor(old, own) ~= newPub then
			return { kind = "ownUpdate", slug = own }
		end
	end
	if old then
		for slug, b in pairs(new.branches or {}) do
			local before = (old.branches or {})[slug]
			if b.publishedCommit and (not before or before.publishedCommit ~= b.publishedCommit) and slug ~= own then
				return { kind = "branchLive", slug = slug }
			end
		end
	end
	return nil
end

function ManifestService.init(registry, manifestEvent, manifestFunction)
	_registry = registry
	_event = manifestEvent
	manifestFunction.OnServerInvoke = function()
		return _manifest
	end
	task.spawn(function()
		_manifest = loadManifest()
		if not _manifest and _registry and _registry.currentPlace == "main" then
			-- First boot ever: the DataStore itself doesn't exist yet, and
			-- Open Cloud can't create stores with an objects-scoped key —
			-- but an in-game SetAsync creates it implicitly. The start
			-- place seeds a skeleton; the VM reconciler fills it in.
			_manifest = { version = 1, updatedAt = 0, mainPlaceId = game.PlaceId,
				mainPublishedCommit = nil, branches = {}, pool = {},
				nextPlaceNumber = 11, requests = { createPlaces = 0 } }
			saveManifest(_manifest)
		end
		_ownSlug = slugForPlace(_manifest, _ownPlaceId) or _registry and _registry.currentPlace or "main"
		if _manifest then
			workspace:SetAttribute("BranchStageManifestAt", _manifest.updatedAt or 0)
			_event:FireAllClients(_manifest, nil)
		end
		fulfilRequests()
		while true do
			task.wait(POLL_SECONDS)
			local fresh = loadManifest()
			if fresh and (not _manifest or fresh.updatedAt ~= _manifest.updatedAt) then
				local notice = diffNotice(_manifest, fresh)
				_manifest = fresh
				_ownSlug = slugForPlace(_manifest, _ownPlaceId) or _ownSlug
				workspace:SetAttribute("BranchStageManifestAt", fresh.updatedAt or 0)
				_event:FireAllClients(fresh, notice)
				fulfilRequests()
			end
		end
	end)
end

return ManifestService
