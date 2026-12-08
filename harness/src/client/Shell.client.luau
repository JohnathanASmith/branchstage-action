-- BranchStage shell (client). The editor/playtest chrome: always present,
-- game or no game. Three tabs, all harness-owned:
--   Branches — switch the active branch (reload into a fresh server)
--   Settings — harness settings (lighting, gravity, movement, camera...)
--   Notes    — pin notes to places in the world, scoped per branch
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local shared = ReplicatedStorage:WaitForChild("BranchStageShared")
local Harness = require(shared:WaitForChild("Harness"))
local Registry = require(shared:WaitForChild("Registry"))
local Settings = require(shared:WaitForChild("Settings"))
local remotes = ReplicatedStorage:WaitForChild("BranchStageRemotes")
local settingsEvent = remotes:WaitForChild("SettingsEvent")
local notesEvent = remotes:WaitForChild("NotesEvent")
local notesFunction = remotes:WaitForChild("NotesFunction")
local switchEvent = remotes:WaitForChild("SwitchEvent")
local manifestEvent = remotes:WaitForChild("ManifestEvent")
local manifestFunction = remotes:WaitForChild("ManifestFunction")

local gui = Instance.new("ScreenGui")
gui.Name = "BranchStageShell"
gui.ResetOnSpawn = false
gui.Parent = player:WaitForChild("PlayerGui")

local DARK = Color3.fromRGB(24, 24, 30)
local PANEL = Color3.fromRGB(30, 30, 38)
local TEXT = Color3.fromRGB(235, 235, 240)
local MUTED = Color3.fromRGB(170, 175, 190)
local ACCENT = Color3.fromRGB(255, 176, 32)

local function make(class, props, parent)
	local inst = Instance.new(class)
	for k, v in pairs(props) do
		inst[k] = v
	end
	inst.Parent = parent
	return inst
end
local function label(parent, text, size, pos, fontSize, colour)
	return make("TextLabel", {
		BackgroundTransparency = 1, Text = text, Size = size, Position = pos,
		Font = Enum.Font.Gotham, TextSize = fontSize or 14,
		TextColor3 = colour or TEXT, TextXAlignment = Enum.TextXAlignment.Left,
		TextWrapped = true,
	}, parent)
end
local function button(parent, text, size, pos)
	return make("TextButton", {
		Text = text, Size = size, Position = pos, Font = Enum.Font.Gotham,
		TextSize = 13, TextColor3 = TEXT, BackgroundColor3 = Color3.fromRGB(45, 45, 56),
		BorderSizePixel = 0, AutoButtonColor = true,
	}, parent)
end

-- ── Floating icon (the whole harness, when closed) ───────────────────────
-- No top bar (v0.4, Johnathan's direction): the harness is one small icon
-- the playtester can drag anywhere on screen. HOLD it (~0.6s, without
-- dragging) to open the panel with the game/branch info and all options.
-- A plain tap does nothing, so it can never eat a game tap by accident.
local icon = button(gui, "BS", UDim2.new(0, 52, 0, 52), UDim2.new(0, 10, 0, 120))
icon.Name = "BranchStageIcon"
icon.BackgroundColor3 = Color3.fromRGB(24, 24, 30)
icon.TextSize = 16
icon.Font = Enum.Font.GothamBold
make("UICorner", { CornerRadius = UDim.new(0, 14) }, icon)
local iconStroke = make("UIStroke", { Color = ACCENT, Thickness = 1.5 }, icon)
local iconScale = make("UIScale", { Scale = 1 }, icon)
-- Edit-mode badge: a tiny ✕ pinned to the icon's corner, visible only in
-- edit mode. Tapping it places the icon and exits edit mode.
local editBadge = button(icon, "✕", UDim2.new(0, 20, 0, 20), UDim2.new(1, -14, 0, -6))
editBadge.Name = "EditBadge"
editBadge.TextSize = 11
editBadge.BackgroundColor3 = Color3.fromRGB(200, 60, 60)
editBadge.Visible = false
editBadge.ZIndex = 5
make("UICorner", { CornerRadius = UDim.new(1, 0) }, editBadge)

-- Camera FOV is client-side: follow the harness setting live.
local function applyFov()
	local v = workspace:GetAttribute("BranchStageSetting_FieldOfView")
	local camera = workspace.CurrentCamera
	if v and camera then
		camera.FieldOfView = v
	end
end
workspace:GetAttributeChangedSignal("BranchStageSetting_FieldOfView"):Connect(applyFov)
task.delay(1, applyFov)

-- ── Panel + tabs ─────────────────────────────────────────────────────────
-- Starts hidden in every mode: the icon is the harness until held open.
local panel = make("Frame", { Name = "Panel", Size = UDim2.new(0, 330, 0, 540), Position = UDim2.new(0, 12, 0, 44), BackgroundColor3 = PANEL, BorderSizePixel = 0, Visible = false }, gui)

-- Panel header: what used to be the top bar — product, game, branch, and
-- a live diagnostic line (reduced motion explains a skipped spin reel).
label(panel, "BranchStage " .. Harness.Version, UDim2.new(0, 220, 0, 24), UDim2.new(0, 12, 0, 6), 15)
local gameText = "No game loaded"
if Registry.game then
	gameText = ("Game: %s  ·  base %s"):format(Registry.game.title, tostring(Registry.game.baseCommit))
end
label(panel, gameText, UDim2.new(1, -24, 0, 20), UDim2.new(0, 12, 0, 30), 12, MUTED)
local branchLabel = label(panel, "Branch: —", UDim2.new(0, 200, 0, 20), UDim2.new(0, 12, 0, 48), 12, MUTED)
local function refreshBranchLabel()
	local pack = workspace:GetAttribute("BranchStagePack")
	branchLabel.Text = "Branch: " .. (pack and tostring(pack) or "—")
end
workspace:GetAttributeChangedSignal("BranchStagePack"):Connect(refreshBranchLabel)
refreshBranchLabel()
-- Provisioning status line (only meaningful on builds carrying a
-- createPlaces list; empty otherwise).
local provisionLabel = label(panel, "", UDim2.new(1, -24, 0, 18), UDim2.new(0, 12, 0, 64), 11, ACCENT)
local function refreshProvision()
	local s = workspace:GetAttribute("BranchStageProvision")
	provisionLabel.Text = s and ("Places: " .. tostring(s)) or ""
end
workspace:GetAttributeChangedSignal("BranchStageProvision"):Connect(refreshProvision)
refreshProvision()
do
	local GuiService = game:GetService("GuiService")
	local diag = label(panel, "", UDim2.new(0, 130, 0, 20), UDim2.new(1, -142, 0, 48), 11, ACCENT)
	diag.TextXAlignment = Enum.TextXAlignment.Right
	diag.Text = GuiService.ReducedMotionEnabled and "Reduced motion: ON" or ""
end
local closeBtn = button(panel, "✕", UDim2.new(0, 34, 0, 30), UDim2.new(1, -42, 0, 6))
closeBtn.MouseButton1Click:Connect(function()
	panel.Visible = false
end)

-- The panel opens WHERE THE ICON IS (Johnathan's direction): anchored
-- just below the icon, clamped to the screen; above the icon when there
-- is not room below. Never back at a fixed corner.
local function positionPanel()
	local viewport = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(800, 600)
	local iconPos = icon.AbsolutePosition
	local panelW, panelH = 330, 540
	local x = math.clamp(iconPos.X, 8, math.max(8, viewport.X - panelW - 8))
	local y = iconPos.Y + 60
	if y + panelH > viewport.Y - 8 then
		y = iconPos.Y - panelH - 8
	end
	y = math.clamp(y, 8, math.max(8, viewport.Y - panelH - 8))
	panel.Position = UDim2.new(0, x, 0, y)
end

-- Icon gestures (v0.5, Johnathan's model):
--   TAP        -> open the menu (panel appears at the icon)
--   HOLD ~0.5s -> EDIT MODE: the icon bounces (scale pulse + tilt) and can
--                 be dragged around; tapping it does NOT open the menu.
--   Tiny ✕     -> (edit mode only) places the icon here, exits edit mode.
do
	local pressing = false
	local moved = false
	local pressTime = 0
	local dragStart = Vector2.zero
	local startPos = UDim2.new()
	local editMode = false

	local function setEditMode(on)
		editMode = on
		editBadge.Visible = on
		iconStroke.Color = on and Color3.fromRGB(255, 190, 60) or ACCENT
		if on then
			task.spawn(function()
				while editMode do
					local t = os.clock() * 6
					iconScale.Scale = 1 + 0.07 * math.sin(t)
					icon.Rotation = 3.5 * math.sin(t * 0.9)
					task.wait()
				end
				iconScale.Scale = 1
				icon.Rotation = 0
			end)
		end
	end
	editBadge.MouseButton1Click:Connect(function()
		setEditMode(false)
	end)

	icon.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		pressing = true
		moved = false
		pressTime = os.clock()
		dragStart = Vector2.new(input.Position.X, input.Position.Y)
		startPos = icon.Position
		if not editMode then
			task.spawn(function()
				while pressing and not moved and os.clock() - pressTime < 0.5 do
					task.wait(0.05)
				end
				if pressing and not moved and not editMode then
					setEditMode(true) -- hold consumed: this press may now drag
				end
			end)
		end
	end)
	-- Drag tracking is GLOBAL (UserInputService), not on the icon: with
	-- icon-local InputChanged, a fast flick moves the pointer outside the
	-- icon's bounds mid-drag and the events simply stop arriving — the
	-- icon froze and stopped following (live bug, v0.4). Dragging only
	-- moves the icon in edit mode; outside it, movement just cancels tap.
	UserInputService.InputChanged:Connect(function(input)
		if not pressing then
			return
		end
		if input.UserInputType ~= Enum.UserInputType.MouseMovement and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		local delta = Vector2.new(input.Position.X, input.Position.Y) - dragStart
		if delta.Magnitude > 8 then
			moved = true
		end
		if moved and editMode then
			icon.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		local wasPressing = pressing
		pressing = false
		if wasPressing and not editMode and not moved then
			-- plain tap TOGGLES the menu (Johnathan's direction): tap to
			-- open where the icon sits, tap again to close — the panel's
			-- own ✕ still works too.
			if panel.Visible then
				panel.Visible = false
			else
				positionPanel()
				panel.Visible = true
			end
		end
	end)
end
local contents = {}
local tabButtons = {}
local tabNames = { "Branches", "Settings", "Notes" }
for i, name in ipairs(tabNames) do
	local content = make("Frame", { Name = name, Size = UDim2.new(1, 0, 1, -124), Position = UDim2.new(0, 0, 0, 124), BackgroundTransparency = 1, Visible = i == 1 }, panel)
	contents[name] = content
	local b = button(panel, name, UDim2.new(0, 104, 0, 32), UDim2.new(0, 8 + (i - 1) * 108, 0, 88))
	tabButtons[name] = b
	b.MouseButton1Click:Connect(function()
		for tabName, frame in pairs(contents) do
			frame.Visible = tabName == name
		end
	end)
end

-- ── Branches tab ─────────────────────────────────────────────────────────
do
	local c = contents.Branches
	if not Registry.game then
		label(c, "No game loaded", UDim2.new(1, -24, 0, 28), UDim2.new(0, 12, 0, 10), 17)
		label(c, "This is an empty BranchStage harness — a baseplate, like an editor with no file open.\n\nAssemble it with a game bundle mounted and publish that build to playtest the game and switch between its branches here.",
			UDim2.new(1, -24, 0, 160), UDim2.new(0, 12, 0, 46), 13, MUTED)
	else
		label(c, "Switch branch", UDim2.new(1, -24, 0, 26), UDim2.new(0, 12, 0, 10), 16)
		label(c, "Switching reloads you into a fresh server with that branch active from boot.",
			UDim2.new(1, -24, 0, 34), UDim2.new(0, 12, 0, 38), 12, MUTED)
		-- Dynamic rows (Amendment G): rendered from the live manifest
		-- (DataStore), falling back to the baked registry places. The
		-- server polls the manifest and pushes updates; rows re-render
		-- on every push, with per-branch status.
		local rowsFrame = make("Frame", { Name = "BranchRows", Size = UDim2.new(1, 0, 1, -84), Position = UDim2.new(0, 0, 0, 84), BackgroundTransparency = 1 }, c)
		local bakedCommit = Registry.game and Registry.game.baseCommit or ""
		local function renderBranches(manifest)
			for _, child in ipairs(rowsFrame:GetChildren()) do
				child:Destroy()
			end
			local y = 0
			local function placeRow(slug, branchName, placeId, publishedCommit)
				local isCurrentPlace = placeId ~= nil and placeId == game.PlaceId
				local text, color, action = branchName, nil, nil
				if not placeId then
					text ..= " — needs a place"
					color = Color3.fromRGB(120, 120, 130)
				elseif not publishedCommit then
					text ..= " — awaiting publish…"
					color = Color3.fromRGB(200, 170, 80)
				elseif isCurrentPlace and publishedCommit:sub(1, 7) ~= bakedCommit then
					text ..= " — ↑ update ready"
					color = ACCENT
					action = "refresh"
				elseif isCurrentPlace then
					text ..= " — ● you are here"
					color = ACCENT
				else
					text ..= (" — ● live %s"):format(publishedCommit:sub(1, 7))
					action = "go"
				end
				local b = button(rowsFrame, text, UDim2.new(1, -24, 0, 34), UDim2.new(0, 12, 0, y))
				if color then
					b.TextColor3 = color
				end
				if action then
					b.MouseButton1Click:Connect(function()
						switchEvent:FireServer(("place:%d:%s"):format(placeId, slug))
					end)
				end
				y += 40
			end
			if manifest then
				placeRow("main", "main (clean)", manifest.mainPlaceId, manifest.mainPublishedCommit)
				local slugs = {}
				for slug in pairs(manifest.branches or {}) do
					table.insert(slugs, slug)
				end
				table.sort(slugs)
				for _, slug in ipairs(slugs) do
					local binfo = manifest.branches[slug]
					placeRow(slug, binfo.branch, binfo.placeId, binfo.publishedCommit)
				end
			elseif Registry.places then
				for _, entry in ipairs(Registry.places) do
					placeRow(entry.slug, entry.slug == "main" and "main (clean)" or entry.slug, entry.placeId, entry.slug == Registry.currentPlace and bakedCommit or "baked")
				end
			end
		end
		renderBranches(nil)
		task.spawn(function()
			local ok, manifest = pcall(function()
				return manifestFunction:InvokeServer()
			end)
			if ok and manifest then
				renderBranches(manifest)
			end
		end)
		manifestEvent.OnClientEvent:Connect(function(manifest, notice)
			renderBranches(manifest)
			if notice then
				showToast(notice, manifest)
			end
		end)
	end
end

-- ── Toast (Amendment G): in-place update notices ─────────────────────────
-- The poller found something while you play: a new build for THIS branch
-- (Refresh reloads you into it) or a branch that just went live (Go).
local toast = make("Frame", { Name = "BranchStageToast", Size = UDim2.new(0, 340, 0, 46), Position = UDim2.new(0.5, -170, 1, -120), BackgroundColor3 = Color3.fromRGB(24, 24, 30), Visible = false, ZIndex = 8 }, gui)
make("UICorner", { CornerRadius = UDim.new(0, 12) }, toast)
make("UIStroke", { Color = ACCENT, Thickness = 1.5 }, toast)
local toastLabel = label(toast, "", UDim2.new(1, -130, 1, 0), UDim2.new(0, 12, 0, 0), 13)
toastLabel.ZIndex = 9
local toastAction = button(toast, "Refresh", UDim2.new(0, 76, 0, 30), UDim2.new(1, -118, 0, 8))
toastAction.ZIndex = 9
local toastClose = button(toast, "✕", UDim2.new(0, 30, 0, 30), UDim2.new(1, -36, 0, 8))
toastClose.ZIndex = 9
toastClose.MouseButton1Click:Connect(function()
	toast.Visible = false
end)
local toastTarget = nil -- { placeId, slug } the action button fires on
toastAction.MouseButton1Click:Connect(function()
	if toastTarget then
		toast.Visible = false
		switchEvent:FireServer(("place:%d:%s"):format(toastTarget.placeId, toastTarget.slug))
	end
end)
function showToast(notice, manifest)
	if notice.kind == "ownUpdate" then
		toastLabel.Text = "↑ New build for this branch is live"
		toastAction.Text = "Refresh"
		toastTarget = { placeId = game.PlaceId, slug = notice.slug }
	elseif notice.kind == "branchLive" then
		local binfo = manifest and manifest.branches and manifest.branches[notice.slug]
		if not binfo or not binfo.placeId then
			return
		end
		toastLabel.Text = ("● Branch live: %s"):format(binfo.branch)
		toastAction.Text = "Go"
		toastTarget = { placeId = binfo.placeId, slug = notice.slug }
	else
		return
	end
	toast.Visible = true
end

-- ── Settings tab ─────────────────────────────────────────────────────────
do
	local c = contents.Settings
	label(c, "Harness settings", UDim2.new(1, -24, 0, 26), UDim2.new(0, 12, 0, 10), 16)
	label(c, "Applied live by the harness. Saved per playtester.",
		UDim2.new(1, -24, 0, 22), UDim2.new(0, 12, 0, 36), 12, MUTED)
	local keys = {}
	for key, def in pairs(Settings.Definitions) do
		-- Harness-world settings (baseplate) are hidden when a real game
		-- is mounted in overlay mode: there is no harness baseplate, and
		-- showing them invites exactly the confusion v0.3 fixed.
		if not (Registry.overlay and def.harnessOnly) then
			table.insert(keys, key)
		end
	end
	table.sort(keys)
	local y = 64
	for _, key in ipairs(keys) do
		local def = Settings.Definitions[key]
		label(c, def.label, UDim2.new(0, 170, 0, 24), UDim2.new(0, 12, 0, y), 13)
		local valueLabel = label(c, "…", UDim2.new(0, 52, 0, 24), UDim2.new(0, 182, 0, y), 13, ACCENT)
		local function current()
			local v = workspace:GetAttribute("BranchStageSetting_" .. key)
			if v == nil then
				return def.default
			end
			return v
		end
		local function refresh()
			valueLabel.Text = tostring(current())
		end
		if def.kind == "number" then
			local minus = button(c, "−", UDim2.new(0, 32, 0, 26), UDim2.new(0, 238, 0, y))
			local plus = button(c, "+", UDim2.new(0, 32, 0, 26), UDim2.new(0, 274, 0, y))
			minus.MouseButton1Click:Connect(function()
				settingsEvent:FireServer("Set", key, current() - def.step)
				task.wait(0.15); refresh()
			end)
			plus.MouseButton1Click:Connect(function()
				settingsEvent:FireServer("Set", key, current() + def.step)
				task.wait(0.15); refresh()
			end)
		else
			local toggle = button(c, "toggle", UDim2.new(0, 68, 0, 26), UDim2.new(0, 238, 0, y))
			toggle.MouseButton1Click:Connect(function()
				settingsEvent:FireServer("Set", key, not current())
				task.wait(0.15); refresh()
			end)
		end
		workspace:GetAttributeChangedSignal("BranchStageSetting_" .. key):Connect(refresh)
		refresh()
		y += 32
	end
	local reset = button(c, "Reset all to defaults", UDim2.new(1, -24, 0, 30), UDim2.new(0, 12, 0, y + 6))
	reset.MouseButton1Click:Connect(function()
		settingsEvent:FireServer("ResetAll")
	end)
end

-- ── Notes tab ────────────────────────────────────────────────────────────
do
	local c = contents.Notes
	label(c, "Notes — this branch", UDim2.new(1, -24, 0, 26), UDim2.new(0, 12, 0, 10), 16)
	label(c, "Notes are pinned in the world and saved per game + branch. Switch branches and you get that branch's notes.",
		UDim2.new(1, -24, 0, 36), UDim2.new(0, 12, 0, 36), 12, MUTED)
	local box = make("TextBox", {
		PlaceholderText = "Write the note…", Text = "", Size = UDim2.new(1, -24, 0, 56),
		Position = UDim2.new(0, 12, 0, 76), Font = Enum.Font.Gotham, TextSize = 13,
		TextColor3 = TEXT, BackgroundColor3 = Color3.fromRGB(40, 40, 50), BorderSizePixel = 0,
		TextWrapped = true, ClearTextOnFocus = false, MultiLine = true,
		TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
	}, c)
	local placeBtn = button(c, "Tap a place in the world to pin it", UDim2.new(1, -24, 0, 32), UDim2.new(0, 12, 0, 138))
	local listLabel = label(c, "", UDim2.new(1, -24, 0, 220), UDim2.new(0, 12, 0, 182), 13, MUTED)

	local function refreshList()
		local ok, notes = pcall(function()
			return notesFunction:InvokeServer()
		end)
		if not ok or type(notes) ~= "table" then
			listLabel.Text = "(notes unavailable)"
			return
		end
		if #notes == 0 then
			listLabel.Text = "No notes on this branch yet."
			return
		end
		local lines = {}
		for i, note in ipairs(notes) do
			table.insert(lines, ("%d. %s — %s"):format(i, note.text, note.author or "?"))
		end
		listLabel.Text = table.concat(lines, "\n")
	end

	local armed = false
	placeBtn.MouseButton1Click:Connect(function()
		if box.Text == "" then
			placeBtn.Text = "Write the note first ↑"
			task.wait(1)
			placeBtn.Text = "Tap a place in the world to pin it"
			return
		end
		armed = true
		placeBtn.Text = "Now tap the place… (tap here to cancel)"
	end)
	UserInputService.InputEnded:Connect(function(input, processed)
		if not armed then
			return
		end
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		if processed then -- the tap hit UI (incl. the cancel tap on the button)
			armed = false
			placeBtn.Text = "Tap a place in the world to pin it"
			return
		end
		local camera = workspace.CurrentCamera
		local loc = input.Position
		local ray = camera:ViewportPointToRay(loc.X, loc.Y)
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		local exclude = {}
		if player.Character then
			table.insert(exclude, player.Character)
		end
		local pins = workspace:FindFirstChild("BranchStageNotes")
		if pins then
			table.insert(exclude, pins)
		end
		params.FilterDescendantsInstances = exclude
		local hit = workspace:Raycast(ray.Origin, ray.Direction * 1000, params)
		if hit then
			notesEvent:FireServer("Add", {
				text = box.Text,
				position = { x = hit.Position.X, y = hit.Position.Y, z = hit.Position.Z },
			})
			box.Text = ""
			armed = false
			placeBtn.Text = "Tap a place in the world to pin it"
			task.wait(0.3)
			refreshList()
		end
	end)
	task.delay(1, refreshList)
end
