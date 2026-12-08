#!/usr/bin/env python3
"""BranchStage assembler — plugs a game bundle into the harness and builds a place.

Usage:
  assemble.py                      # empty harness (Shell mode: baseplate only)
  assemble.py --game games/example-hello
  assemble.py --game <dir> --pack <pack-dir> [--pack <pack-dir> ...]
  assemble.py --game <dir> --out build/example.rbxl

The assembler never edits the harness or the game in place. It stages a
build directory (build/staging/), generates the Registry module from the
game manifest + pack metadata, writes a merged Rojo project, and (with
--out) runs `rojo build`.

Game bundle contract (DESIGN.md §A.3):
  <game>/game.yaml        id, title, version, entry_module, base_commit
  <game>/mount/           mapped to ServerStorage/BranchStage/GameMount
                          must contain <entry_module>.luau returning
                          a table with Start(context)

Pack contract (DESIGN.md §3): a directory named by its slug containing
pack.meta.json ({slug, branch, sourceCommit, publisher, status}) plus
optional Datasets/ and ConfigOverrides.luau, mapped inert into
ServerStorage/BranchStage/Packs/<slug>.
"""
import argparse, json, os, shutil, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HARNESS = ROOT / "harness"
BUILD = ROOT / "build" / "staging"


def parse_simple_yaml(path: Path) -> dict:
    """Tiny flat key: value parser — game.yaml is flat by contract."""
    out = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or ":" not in line:
            continue
        key, value = line.split(":", 1)
        value = value.strip()
        if " #" in value and not value.startswith(('"', "'")):
            value = value.split(" #", 1)[0].strip()
        out[key.strip()] = value.strip('"').strip("'")
    return out


def lua_str(s) -> str:
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"') + '"'


def rewrite_paths(node, base: Path):
    """Make every $path in a Rojo tree absolute against `base`."""
    if isinstance(node, dict):
        out = {}
        for k, v in node.items():
            if k == "$path" and isinstance(v, str) and not Path(v).is_absolute():
                out[k] = str((base / v).resolve())
            else:
                out[k] = rewrite_paths(v, base)
        return out
    return node


def build_overlay(args) -> int:
    """Adapter mode: inject the harness into a game's own Rojo project.

    The game keeps its services, its boot, its world. The harness adds:
    ReplicatedStorage/BranchStageShared, ServerScriptService/BranchStageServer,
    StarterPlayerScripts/BranchStageClient, ServerStorage/BranchStage.
    The generated registry carries overlay=true and the branch label, so the
    shell shows the real game + branch, settings start passive (the game
    owns its defaults), and notes scope to (game, branch).
    """
    import hashlib, subprocess as sp
    checkout = args.overlay.resolve()
    game_project_file = checkout / "default.project.json"
    if not game_project_file.exists():
        print(f"assemble: no default.project.json in {checkout}", file=sys.stderr)
        return 2
    game_project = json.loads(game_project_file.read_text())
    tree = rewrite_paths(game_project["tree"], checkout)

    def ensure(parent: dict, name: str, class_name: str) -> dict:
        node = parent.get(name)
        if not isinstance(node, dict):
            node = {"$className": class_name}
            parent[name] = node
        return node

    rs = ensure(tree, "ReplicatedStorage", "ReplicatedStorage")
    rs["BranchStageShared"] = {"$path": str((BUILD / "src" / "shared").resolve())}
    sss = ensure(tree, "ServerScriptService", "ServerScriptService")
    sss["BranchStageServer"] = {"$path": str((BUILD / "src" / "server").resolve())}
    sp_node = ensure(tree, "StarterPlayer", "StarterPlayer")
    sps = sp_node.get("StarterPlayerScripts")
    if not isinstance(sps, dict):
        sps = {"$className": "StarterPlayerScripts"}
        sp_node["StarterPlayerScripts"] = sps
    sps["BranchStageClient"] = {"$path": str((BUILD / "src" / "client").resolve())}
    sstorage = ensure(tree, "ServerStorage", "ServerStorage")
    sstorage["BranchStage"] = {"$className": "Folder",
                               "GameMount": {"$className": "Folder"},
                               "Packs": {"$className": "Folder"}}

    game_id = args.game_id or checkout.name
    branch_label = args.branch_label
    base_commit = ""
    try:
        base_commit = sp.run(["git", "-C", str(checkout), "rev-parse", "--short", "HEAD"],
                             capture_output=True, text=True).stdout.strip()
        if not branch_label:
            branch_label = sp.run(["git", "-C", str(checkout), "branch", "--show-current"],
                                  capture_output=True, text=True).stdout.strip() or "main-clean"
    except Exception:
        pass
    if not branch_label:
        branch_label = "main-clean"
    slug = branch_label.replace("/", "-")
    build_id = hashlib.sha256((game_id + base_commit + slug).encode()).hexdigest()[:12]

    lines = ["-- GENERATED by tools/assemble.py (overlay) — do not hand-edit.", "return {"]
    lines.append('\tharnessVersion = "0.6.1",')
    lines.append(f"\tbuildId = {lua_str(build_id)},")
    lines.append("\toverlay = true,")
    lines.append(f"\toverlayBranch = {lua_str(slug)},")
    lines.append("\tgame = {")
    lines.append(f"\t\tid = {lua_str(game_id)},")
    lines.append(f"\t\ttitle = {lua_str(args.game_title or game_id)},")
    lines.append('\t\tversion = "overlay",')
    lines.append('\t\tentryModule = "__overlay__",')
    lines.append(f"\t\tbaseCommit = {lua_str(base_commit)},")
    lines.append("\t},")
    if args.places_json:
        places = json.loads(args.places_json.read_text())
        lines.append("\tplaces = {")
        for p in places:
            lines.append("\t\t{ slug = %s, placeId = %d }," % (lua_str(p["slug"]), int(p["placeId"])))
        lines.append("\t},")
        current = next((p["slug"] for p in places if p["slug"] == slug), slug)
        lines.append(f"\tcurrentPlace = {lua_str(current)},")
    if args.create_places_json:
        names = json.loads(args.create_places_json.read_text())
        lines.append("\tcreatePlaces = {")
        for n in names:
            lines.append(f"\t\t{lua_str(n)},")
        lines.append("\t},")
    lines.append("\tpacks = {},")
    lines.append("}")
    (BUILD / "src" / "shared" / "Registry.luau").write_text("\n".join(lines) + "\n")

    project = {"name": game_project.get("name", game_id) + "-BranchStage", "tree": tree}
    (BUILD / "branchstage.project.json").write_text(json.dumps(project, indent=2))
    print(f"assemble: overlay staged (game={game_id}, branch={slug}, base={base_commit}, buildId={build_id})")
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        result = sp.run([args.rojo, "build", str(BUILD / "branchstage.project.json"), "--output", str(args.out)],
                        capture_output=True, text=True)
        print(result.stdout.strip())
        if result.returncode != 0:
            print(result.stderr.strip(), file=sys.stderr)
            return result.returncode
        print(f"assemble: built {args.out} ({args.out.stat().st_size} bytes)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--game", type=Path, default=None, help="game bundle dir (omit for empty harness)")
    ap.add_argument("--overlay", type=Path, default=None,
                    help="game repo checkout with its own default.project.json: inject the harness into the game's real project (adapter mode)")
    ap.add_argument("--game-id", default=None)
    ap.add_argument("--game-title", default=None)
    ap.add_argument("--branch-label", default=None, help="branch this overlay build was built from")
    ap.add_argument("--places-json", type=Path, default=None,
                    help="JSON list of {slug, placeId} for the staging universe's places (multi-place branch switching)")
    ap.add_argument("--create-places-json", type=Path, default=None,
                    help="JSON list of place names to provision in-universe on boot (CreatePlaceAsync)")
    ap.add_argument("--pack", type=Path, action="append", default=[], help="pack dir (repeatable)")
    ap.add_argument("--out", type=Path, default=None, help="if set, rojo build to this .rbxl")
    # Action-repo layout: engine/ sits one level below the repo root, so
    # ROOT (parent.parent) is the action repo root and HARNESS/BUILD
    # resolve exactly as they did under tools/. Rojo resolution differs:
    # BRANCHSTAGE_ROJO env (set by action.yml) > rojo on PATH.
    ap.add_argument("--rojo", default=os.environ.get("BRANCHSTAGE_ROJO", "rojo"))
    args = ap.parse_args()

    if BUILD.exists():
        shutil.rmtree(BUILD)
    (BUILD / "src").mkdir(parents=True)
    # Copy harness sources (server/shared/client) into the staging tree.
    shutil.copytree(HARNESS / "src", BUILD / "src", dirs_exist_ok=True)

    if args.overlay:
        return build_overlay(args)

    game_meta = None
    tree_game_mount = {"$className": "Folder"}
    if args.game:
        manifest = parse_simple_yaml(args.game / "game.yaml")
        for required in ("id", "title", "entry_module"):
            if required not in manifest:
                print(f"assemble: game.yaml missing '{required}'", file=sys.stderr)
                return 2
        mount_src = args.game / "mount"
        entry = mount_src / f"{manifest['entry_module']}.luau"
        if not entry.exists():
            print(f"assemble: entry module not found: {entry}", file=sys.stderr)
            return 2
        shutil.copytree(mount_src, BUILD / "game")
        tree_game_mount = {"$className": "Folder", "$path": "game"}
        game_meta = manifest

    packs_meta = []
    tree_packs = {"$className": "Folder"}
    for pack_dir in args.pack:
        meta = json.loads((pack_dir / "pack.meta.json").read_text())
        slug = meta["slug"]
        dest = BUILD / "packs" / slug
        shutil.copytree(pack_dir, dest)
        # pack.meta.json is pipeline metadata, not game content: exclude from place.
        (dest / "pack.meta.json").unlink()
        tree_packs[slug] = {"$className": "Folder", "$path": f"packs/{slug}"}
        packs_meta.append(meta)

    # Generate the Registry module (DESIGN.md §7.4: baked in, never hand-edited).
    import hashlib, time
    build_id = hashlib.sha256(
        (json.dumps(game_meta, sort_keys=True) + json.dumps(packs_meta, sort_keys=True)).encode()
    ).hexdigest()[:12]
    lines = ["-- GENERATED by tools/assemble.py — do not hand-edit.", "return {"]
    lines.append('\tharnessVersion = "0.6.1",')
    lines.append(f"\tbuildId = {lua_str(build_id)},")
    if game_meta:
        lines.append("\tgame = {")
        lines.append(f"\t\tid = {lua_str(game_meta['id'])},")
        lines.append(f"\t\ttitle = {lua_str(game_meta['title'])},")
        lines.append(f"\t\tversion = {lua_str(game_meta.get('version', ''))},")
        lines.append(f"\t\tentryModule = {lua_str(game_meta['entry_module'])},")
        lines.append(f"\t\tbaseCommit = {lua_str(game_meta.get('base_commit', ''))},")
        lines.append("\t},")
    else:
        lines.append("\tgame = nil,")
    lines.append("\tpacks = {")
    for p in packs_meta:
        lines.append("\t\t{")
        for key in ("slug", "branch", "sourceCommit", "publisher", "status", "title"):
            if key in p:
                lua_key = "sourceCommit" if key == "sourceCommit" else key
                lines.append(f"\t\t\t{lua_key} = {lua_str(p[key])},")
        lines.append("\t\t},")
    lines.append("\t},")
    lines.append("}")
    (BUILD / "src" / "shared" / "Registry.luau").write_text("\n".join(lines) + "\n")

    project = {
        "name": "BranchStage" + (f"-{game_meta['id']}" if game_meta else "-Empty"),
        "tree": {
            "$className": "DataModel",
            "Lighting": {"$className": "Lighting", "$properties": {"Technology": "Compatibility"}},
            "ReplicatedStorage": {"BranchStageShared": {"$path": "src/shared"}},
            "ServerScriptService": {"BranchStageServer": {"$path": "src/server"}},
            "ServerStorage": {"BranchStage": {"$className": "Folder",
                                              "GameMount": tree_game_mount,
                                              "Packs": tree_packs}},
            "StarterPlayer": {"StarterPlayerScripts": {"BranchStageClient": {"$path": "src/client"}}},
            "Workspace": {"$className": "Workspace", "$properties": {"FilteringEnabled": True}},
        },
    }
    (BUILD / "branchstage.project.json").write_text(json.dumps(project, indent=2))
    print(f"assemble: staged build at {BUILD} (game={game_meta['id'] if game_meta else 'none'}, packs={len(packs_meta)}, buildId={build_id})")

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        result = subprocess.run([args.rojo, "build", str(BUILD / "branchstage.project.json"), "--output", str(args.out)],
                                capture_output=True, text=True)
        print(result.stdout.strip())
        if result.returncode != 0:
            print(result.stderr.strip(), file=sys.stderr)
            return result.returncode
        print(f"assemble: built {args.out} ({args.out.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
