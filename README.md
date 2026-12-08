# BranchStage (GitHub Action)

Stage Roblox game branches like web preview deployments: every git
branch gets its **own place** in a dedicated staging universe, built
with Rojo, published automatically, and switchable in-game from the
BranchStage harness — push a branch, playtest it in the real engine,
merge it, and its place returns to the pool.

- **stage** — build + publish one branch to its place (no-op if the
  place already runs that branch's head commit).
- **sweep** — reconcile everything: assign places to new branches,
  republish stale ones and main, retire merged/deleted branches
  (ancestry *and* merged-PR checks, so squash merges retire too).
- **doctor** — verify the whole setup and print a report (also into
  the Actions step summary).

The staging state lives in a DataStore **manifest**
(`BranchStageManifest_v1` / `manifest`) that the in-game harness
(`harness/` in this repo) polls — the Branches tab, toasts, settings,
and pinned notes all read it. Publishing is guarded by a Luau compile
gate: every script in a built place is compile-checked with Lune
before anything is uploaded.

## Setup

1. **Create a dedicated staging experience** in the Creator Dashboard.
   It must be a *separate* universe from production — BranchStage
   publishes whole places into it. Note its **universe id** and the
   **start place id**.
2. **Create pool places.** Places can't be created by API or from the
   dashboard. Open the staging experience's start place in Roblox,
   join it, and let the harness provisioning build create pool places
   via `AssetService:CreatePlaceAsync` (the start place needs
   *"Allow place to be copied as a template using Create Place API"*
   enabled in its Permissions page). The manifest requests more
   places automatically when the pool runs dry; they are created on
   the start place's next boot.
3. **Create an Open Cloud API key** for the staging universe
   (Creator Dashboard → Open Cloud → API Keys), scoped to **that
   universe only**, with:
   - `universe-places: write` (publish places)
   - Data Stores: objects **read / create / update** (the manifest)

   Do **not** IP-restrict the key — GitHub runner IPs rotate across
   huge ranges; universe scoping is the protection. Never use a
   production universe's key.
4. **Add the key as a repo secret** named `ROBLOX_API_KEY`
   (Settings → Secrets and variables → Actions).
5. **Add `branchstage.toml`** to your repo root — start from
   [`branchstage.toml.example`](branchstage.toml.example): universe
   id, root place id, and the branch glob you want staged.
6. **Copy the workflow**: [`workflow-templates/branchstage.yml`](workflow-templates/branchstage.yml)
   → `.github/workflows/branchstage.yml`. Replace
   `OWNER/branchstage-action@v1` with this repo's real owner/name and
   set the push branches to match `branch_globs`. Commit it to your
   **default branch**.
7. **Run doctor**: Actions → BranchStage → Run workflow → mode
   `doctor`. Fix anything it flags before staging.
8. **Stage a branch**: Run workflow → mode `stage`, branch = any
   branch matching your glob — including branches created before
   setup (the dispatch pattern exists for exactly those; pushes only
   auto-trigger for branches whose history contains the workflow
   file).

Your game repo needs a Rojo project (`default.project.json`) — the
engine overlays the harness onto your game's own project, so your
game boots exactly as it does in production, with the harness shell
added.

## What a caller repo needs (complete list)

| Thing | Where | Notes |
|---|---|---|
| `branchstage.toml` | repo root | universe_id, root_place_id, branch_globs |
| `.github/workflows/branchstage.yml` | default branch | from `workflow-templates/` |
| Secret `ROBLOX_API_KEY` | repo settings | universe-scoped Open Cloud key (above) |
| Rojo project | repo root | `default.project.json` |
| Staging universe | Roblox | dedicated experience + pool places (step 2) |
| Actions minutes | — | runs are short; per-branch concurrency cancels superseded pushes, docs-only pushes are ignored |

## Engine notes

- `engine/branchstage.py` is a single-file, stdlib-only Python CLI.
  Auth: env `BRANCHSTAGE_ROBLOX_API_KEY` (the action maps the
  caller's `ROBLOX_API_KEY` env to it). A connector-surrogate fallback
  exists for the original VM only and is never used on runners.
- The manifest is written with optimistic concurrency: if it changed
  since the run read it, the run re-reads and retries once instead of
  clobbering another run's update.
- Exit codes: `0` ok / up-to-date / pool empty (waiting for a place is
  a normal state: the run records the request in the manifest and
  warns; join the start place once so it can create places, then
  re-run) · `1` failure · `2` usage/config.
- Player data is **not** isolated per branch: all staging places
  share the universe's DataStores. Prefix your game's keys with the
  place/branch if that matters (the harness isolates only its own
  notes and settings).
