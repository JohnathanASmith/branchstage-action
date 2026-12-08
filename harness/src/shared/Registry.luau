-- GENERATED AT ASSEMBLE TIME by tools/assemble.py — do not hand-edit.
-- This default is the EMPTY registry: no game mounted. The harness must
-- boot cleanly with exactly this table (Shell mode, baseplate only).
return {
	harnessVersion = "0.1.0",
	buildId = "unassembled",
	overlay = false, -- true: harness injected into a game's own Rojo project (adapter mode)
	overlayBranch = nil, -- in overlay mode, the branch this build was built from
	game = nil, -- { id, title, version, entryModule } when a game is mounted
	packs = {}, -- array of pack metadata tables (DESIGN.md §3.1 / §7.4)
}
