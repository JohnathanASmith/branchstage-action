-- BranchStage Notes — pure helpers for the pinned-notes feature.
-- A note is pinned to a 3D position in the world and scoped to
-- (game, branch): notes made while playtesting one branch are retrieved
-- for that branch, and no other. In Shell mode the scope is the shell.
-- Pure data + validation (no services), so it is headlessly testable.
local Notes = {}

Notes.MaxTextLength = 500
Notes.StoreName = "BranchStageNotes_v1"

-- The DataStore key a scope's notes live under. Game and branch are both
-- in the key: per-branch retrieval is the whole point.
function Notes.scopeKey(gameId, packSlug)
	gameId = (gameId == nil or gameId == "") and "nogame" or gameId
	packSlug = (packSlug == nil or packSlug == "") and "shell" or packSlug
	return ("scope/%s/%s"):format(gameId, packSlug)
end

-- Validate + normalise a note coming from a client. Position arrives as
-- a plain {x, y, z} table (never a Vector3 across the wire in tests).
function Notes.validate(raw)
	if type(raw) ~= "table" then
		return false, "note must be a table"
	end
	if type(raw.text) ~= "string" or raw.text == "" then
		return false, "note text is required"
	end
	if #raw.text > Notes.MaxTextLength then
		return false, "note text too long"
	end
	local p = raw.position
	if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" or type(p.z) ~= "number" then
		return false, "note position must be {x, y, z} numbers"
	end
	return true, {
		text = raw.text,
		position = { x = p.x, y = p.y, z = p.z },
		author = raw.author,
	}
end

return Notes
