-- NotesService (server): pinned notes for the CURRENT scope only.
-- Scope = (game, active pack). Notes load when the scope is known (after
-- the dispatcher runs), render as numbered pins in the world, and persist
-- to a DataStore under the scope key — so returning to this branch, in a
-- later session, retrieves exactly its notes (DESIGN Amendment B).
-- In Shell mode the scope is (nogame, shell): you can pin notes on the
-- empty baseplate too.
local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Notes = require(ReplicatedStorage:WaitForChild("BranchStageShared"):WaitForChild("Notes"))

local NotesService = {}
local notes = {} -- array of {id, text, position={x,y,z}, author, created}
local scope = { gameId = nil, packSlug = nil }
local store = nil
pcall(function()
	store = DataStoreService:GetDataStore(Notes.StoreName)
end)

local pinsFolder = nil

local function renderPins()
	if pinsFolder then
		pinsFolder:ClearAllChildren()
	else
		pinsFolder = Instance.new("Folder")
		pinsFolder.Name = "BranchStageNotes"
		pinsFolder.Parent = workspace
	end
	for i, note in ipairs(notes) do
		local pin = Instance.new("Part")
		pin.Name = "Note_" .. note.id
		pin.Shape = Enum.PartType.Ball
		pin.Size = Vector3.new(1.2, 1.2, 1.2)
		pin.Position = Vector3.new(note.position.x, note.position.y + 1.5, note.position.z)
		pin.Anchored = true
		pin.CanCollide = false
		pin.Material = Enum.Material.Neon
		pin.Color = Color3.fromRGB(255, 176, 32)
		local gui = Instance.new("BillboardGui")
		gui.Size = UDim2.new(0, 36, 0, 36)
		gui.StudsOffset = Vector3.new(0, 1.6, 0)
		gui.AlwaysOnTop = true
		local label = Instance.new("TextLabel")
		label.Size = UDim2.new(1, 0, 1, 0)
		label.BackgroundTransparency = 1
		label.Text = tostring(i)
		label.TextSize = 22
		label.Font = Enum.Font.GothamBold
		label.TextColor3 = Color3.fromRGB(255, 200, 60)
		label.Parent = gui
		gui.Parent = pin
		pin.Parent = pinsFolder
	end
end

local function persist()
	if not store then
		return
	end
	pcall(function()
		store:SetAsync(Notes.scopeKey(scope.gameId, scope.packSlug), HttpService:JSONEncode(notes))
	end)
end

function NotesService.list()
	return notes
end

function NotesService.add(player, raw)
	raw.author = player and player.Name or raw.author
	local ok, result = Notes.validate(raw)
	if not ok then
		return false, result
	end
	result.id = HttpService:GenerateGUID(false):sub(1, 8)
	result.created = os.time()
	table.insert(notes, result)
	renderPins()
	persist()
	return true, result
end

function NotesService.remove(player, id)
	for i, note in ipairs(notes) do
		if note.id == id then
			table.remove(notes, i)
			renderPins()
			persist()
			return true
		end
	end
	return false
end

function NotesService.init(gameId, packSlug, notesEvent, notesFunction)
	scope = { gameId = gameId, packSlug = packSlug }
	if store then
		pcall(function()
			local raw = store:GetAsync(Notes.scopeKey(gameId, packSlug))
			if type(raw) == "string" and raw ~= "" then
				local decoded = HttpService:JSONDecode(raw)
				if type(decoded) == "table" then
					notes = decoded
				end
			end
		end)
	end
	renderPins()
	notesEvent.OnServerEvent:Connect(function(player, action, payload)
		if action == "Add" then
			NotesService.add(player, payload)
		elseif action == "Remove" then
			NotesService.remove(player, payload)
		end
	end)
	notesFunction.OnServerInvoke = function(player)
		return NotesService.list()
	end
	print(("[BranchStage] notes scope: %s (%d notes)"):format(Notes.scopeKey(gameId, packSlug), #notes))
end

return NotesService
