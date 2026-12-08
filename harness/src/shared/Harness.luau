-- BranchStage harness core. Game-agnostic: this module knows nothing about
-- any game. It is identical in every BranchStage place.
local Harness = {
	Version = "0.6.1",
	-- Server modes (DESIGN.md §2.2, harness amendment §A.2)
	Mode = {
		Shell = "Shell", -- no game mounted: baseplate + shell UI only
		Lobby = "Lobby", -- game mounted, no branch chosen yet
		Branch = "Branch", -- game mounted, one pack (or main-clean) active
	},
}

return Harness
