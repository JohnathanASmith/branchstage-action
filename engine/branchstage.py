#!/usr/bin/env python3
"""BranchStage engine — single-file CLI (Python stdlib only).

Ports the VM pipeline (tools/datastore.py, tools/staging.py,
tools/reconcile.py, tools/assemble.py) into one file the GitHub Action
runs on a caller repo's runner:

  branchstage.py doctor [--config branchstage.toml]
  branchstage.py stage  --branch <name> [--config branchstage.toml]
  branchstage.py sweep  [--config branchstage.toml]

Model: the staging universe's start place is the game's main branch;
every other active branch (matching the config's branch_globs) gets its
OWN place from a pool recorded in a manifest. The manifest lives in a
DataStore (default BranchStageManifest_v1, entry "manifest") and is
also read natively by the in-game harness.

Auth (first match wins):
  1. env BRANCHSTAGE_ROBLOX_API_KEY -> sent as the `x-api-key` header
     to apis.roblox.com. This is the GitHub Actions path: the caller
     workflow maps its ROBLOX_API_KEY secret to this env var.
  2. VM fallback (local testing only): the custom-connector surrogate
     for custom.roblox-open-cloud-staging, exactly as the VM tools do.

Config: TOML (tomllib) — see branchstage.toml.example. For local
testing the existing staging.worldspin.json shape is also accepted
(auto-detected by file suffix); the JSON shape additionally carries
the verified place list, which is used as a publish allow-list
exactly like reconcile.py's safety check.

Exit codes: 0 ok (including "already up to date" and "pool empty" —
waiting for a place is a normal state, reported as a ::warning:: with
the request recorded in the manifest; the start place creates places
on its next boot, then re-run), 1 check/build/publish failure,
2 usage/config error.
"""
import argparse
import fnmatch
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

ACTION_ROOT = Path(__file__).resolve().parent.parent
ENGINE_DIR = Path(__file__).resolve().parent
BUILD_DIR = ACTION_ROOT / "build"
HOST = "apis.roblox.com"
DATASTORE_ENTRY = "manifest"
MAIN_SLUG = "main"


# ---------------------------------------------------------------- HTTP

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise RuntimeError("redirect refused, verify the endpoint")


def _apply_auth(req: urllib.request.Request) -> None:
    api_key = os.environ.get("BRANCHSTAGE_ROBLOX_API_KEY")
    if api_key:
        req.add_header("x-api-key", api_key)
        return
    # VM fallback: connector surrogate (never available on a runner —
    # there the env key above is required and this import fails loudly).
    sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
    from dynamic_credentials import add_surrogate_to_request
    add_surrogate_to_request(req, "custom.roblox-open-cloud-staging",
                             allowed_hosts=[HOST, "api.github.com"])


def http_request(method, url, data=None, content_type=None, headers=None):
    req = urllib.request.Request(url, data=data, method=method)
    if content_type:
        req.add_header("Content-Type", content_type)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if url.startswith(f"https://{HOST}/"):
        _apply_auth(req)
    opener = urllib.request.build_opener(NoRedirect())
    try:
        with opener.open(req, timeout=120) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


# ------------------------------------------------------- DataStore IO
# Ported from tools/datastore.py, parameterised by universe + store.

def _ds_base(universe_id, datastore):
    return (f"https://{HOST}/cloud/v2/universes/{universe_id}"
            f"/data-stores/{datastore}/entries")


def ds_get(universe_id, datastore, entry_id):
    """Decoded JSON value, or None if the entry doesn't exist."""
    status, body = http_request("GET", f"{_ds_base(universe_id, datastore)}/{entry_id}")
    if status == 404:
        return None
    if status != 200:
        raise RuntimeError(f"datastore GET {datastore}/{entry_id}: HTTP {status}: {body[:300]}")
    doc = json.loads(body)
    # Cloud v2 wraps the value: {"value": ...} for JSON entries.
    return doc.get("value", doc)


def _strip_nulls(v):
    # Cloud v2 rejects null fields inside the value — strip them
    # (in Luau they would simply be absent keys).
    if isinstance(v, dict):
        return {k: _strip_nulls(x) for k, x in v.items() if x is not None}
    if isinstance(v, list):
        return [_strip_nulls(x) for x in v]
    return v


def ds_set(universe_id, datastore, entry_id, value):
    """Create-or-update an entry. Body must be {"value": <json>}."""
    payload = json.dumps({"value": _strip_nulls(value)}).encode()
    base = _ds_base(universe_id, datastore)
    status, body = http_request("PATCH", f"{base}/{entry_id}", payload, "application/json")
    if status in (200, 201):
        return True
    if status in (404, 405, 400):
        # Entry may not exist yet — try create.
        status2, body2 = http_request("POST", f"{base}?id={entry_id}", payload,
                                      "application/json")
        if status2 in (200, 201):
            return True
        raise RuntimeError(f"datastore create {datastore}/{entry_id}: "
                           f"HTTP {status2}: {body2[:300]}")
    raise RuntimeError(f"datastore PATCH {datastore}/{entry_id}: HTTP {status}: {body[:300]}")


# ------------------------------------------------------ Places publish
# Ported from tools/staging.py; fails loudly on non-200 (AUDIT #7 also
# asks for backoff — Roblox returned transient 409s on new places).

def publish_place(universe_id, place_id, rbxl: Path):
    url = (f"https://{HOST}/universes/v1/{universe_id}/places/{place_id}"
           f"/versions?versionType=Published")
    data = rbxl.read_bytes()
    last = None
    for attempt in range(3):
        status, body = http_request("POST", url, data, "application/octet-stream")
        if status == 200:
            return status, body
        last = (status, body)
        if status in (409, 429, 500, 502, 503) and attempt < 2:
            wait = 15 * (attempt + 1)
            print(f"branchstage: publish place {place_id}: HTTP {status}, "
                  f"retrying in {wait}s", file=sys.stderr)
            time.sleep(wait)
            continue
        break
    return last


def get_place(universe_id, place_id):
    """(status, parsed-json-or-None) for the cloud v2 place resource.

    The v1 GET-place endpoint returns 404 for publish-scoped keys
    (verified live against the staging key); v2 reads work and the
    resource path itself carries the universe id."""
    status, body = http_request(
        "GET", f"https://{HOST}/cloud/v2/universes/{universe_id}/places/{place_id}")
    try:
        return status, json.loads(body)
    except json.JSONDecodeError:
        return status, None


# ---------------------------------------------------------------- git

def git_env():
    env = dict(os.environ)
    if "GIT_SSH_COMMAND" not in env:
        # VM durability route (reconcile.py): exec runs as root and
        # /root/.ssh is ephemeral; the persistent config lives in
        # /home/hatch/.ssh. Harmless anywhere else.
        ssh_config = Path("/home/hatch/.ssh/config")
        if ssh_config.exists():
            env["GIT_SSH_COMMAND"] = ("ssh -F /home/hatch/.ssh/config "
                                      "-o UserKnownHostsFile=/home/hatch/.ssh/known_hosts")
    return env


def git(repo, *args, check=True):
    r = subprocess.run(["git", "-C", str(repo)] + list(args), env=git_env(),
                       capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {r.stderr.strip()}")
    return r


def git_fetch(repo):
    # The egress proxy intermittently resets SSH connections — retry.
    for attempt in range(4):
        r = git(repo, "fetch", "origin", "--prune", check=False)
        if r.returncode == 0:
            return
        if attempt == 3:
            raise RuntimeError(f"git fetch failed: {r.stderr.strip()}")
        time.sleep(5 * (attempt + 1))


def remote_head(repo, branch):
    """Head sha of origin's branch via ls-remote; local refs as fallback."""
    r = git(repo, "ls-remote", "origin", f"refs/heads/{branch}", check=False)
    if r.returncode == 0:
        for line in r.stdout.splitlines():
            sha, _, ref = line.partition("\t")
            if ref.strip() == f"refs/heads/{branch}":
                return sha.strip()
    r = git(repo, "rev-parse", "--verify", f"refs/remotes/origin/{branch}", check=False)
    if r.returncode == 0 and r.stdout.strip():
        return r.stdout.strip()
    return None


def remote_branches(repo):
    """All branch names on origin (short names), via ls-remote."""
    r = git(repo, "ls-remote", "--heads", "origin", check=False)
    names = []
    if r.returncode == 0:
        for line in r.stdout.splitlines():
            _, _, ref = line.partition("\t")
            ref = ref.strip()
            if ref.startswith("refs/heads/"):
                names.append(ref[len("refs/heads/"):])
    if not names:
        # Fallback: already-fetched remote refs.
        r = git(repo, "for-each-ref", "--format=%(refname:short)", "refs/remotes/origin")
        for ref in r.stdout.splitlines():
            name = ref[len("origin/"):] if ref.startswith("origin/") else ref
            if name and name != "HEAD":
                names.append(name)
    return names


def is_merged(repo, branch, main_branch):
    r = git(repo, "merge-base", "--is-ancestor",
            f"origin/{branch}", f"origin/{main_branch}", check=False)
    return r.returncode == 0


def pr_merged(repo_slug, branch):
    """True if a merged PR exists for this branch head (AUDIT #5:
    squash/rebase merges defeat ancestry checks). Optional: only when
    GITHUB_TOKEN and a repo slug are available; any failure -> False."""
    token = os.environ.get("GITHUB_TOKEN")
    if not token or not repo_slug:
        return False
    url = (f"https://api.github.com/repos/{repo_slug}/pulls"
           f"?state=closed&per_page=100")
    req = urllib.request.Request(url, method="GET")
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    try:
        opener = urllib.request.build_opener(NoRedirect())
        with opener.open(req, timeout=60) as resp:
            pulls = json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return False
    for pr in pulls:
        if (pr.get("head", {}).get("ref") == branch
                and pr.get("merged_at")):
            return True
    return False


def github_repo_slug(cfg_repo_path):
    """owner/name from env GITHUB_REPOSITORY, else the origin remote."""
    slug = os.environ.get("GITHUB_REPOSITORY")
    if slug and "/" in slug:
        return slug
    r = git(cfg_repo_path, "remote", "get-url", "origin", check=False)
    url = r.stdout.strip()
    for prefix in ("git@github.com:", "https://github.com/"):
        if url.startswith(prefix):
            rest = url[len(prefix):]
            return rest[:-4] if rest.endswith(".git") else rest
    return None


# ------------------------------------------------------------- config

class Config:
    def __init__(self, path: Path):
        self.path = path
        self.known_places = None      # set[int] publish allow-list (JSON cfg)
        self.seed_branches = {}       # slug -> entry (JSON cfg places)
        self.seed_pool = []           # [placeId] (JSON cfg pool)
        if path.suffix == ".json":
            self._load_json(path)
        elif path.suffix == ".toml":
            self._load_toml(path)
        else:
            raise ValueError(f"cannot auto-detect config type for {path} "
                             f"(expected .toml or .json)")

    def _load_toml(self, path: Path):
        with path.open("rb") as f:
            doc = tomllib.load(f)
        self.universe_id = str(doc["universe_id"])
        self.root_place_id = int(doc["root_place_id"])
        base = path.parent
        self.repo_path = (base / doc.get("repo_path", ".")).resolve()
        globs = doc.get("branch_globs") or [doc.get("branch_glob", "staging/*")]
        self.branch_globs = list(globs)
        self.branch_glob = ", ".join(self.branch_globs)  # display only
        self.datastore = doc.get("datastore", "BranchStageManifest_v1")
        self.main_branch = doc.get("main_branch", "main")
        self.game_id = doc.get("game_id") or self.repo_path.name
        self.game_title = doc.get("game_title") or self.game_id

    def _load_json(self, path: Path):
        # staging.worldspin.json shape (VM local-testing config).
        doc = json.loads(path.read_text())
        self.universe_id = str(doc["universeId"])
        self.repo_path = Path(doc["repo"]).resolve()
        globs = doc.get("branchGlobs") or [doc.get("branchGlob", "staging/*")]
        self.branch_globs = list(globs)
        self.branch_glob = ", ".join(self.branch_globs)  # display only
        self.datastore = doc.get("datastore", "BranchStageManifest_v1")
        self.main_branch = doc.get("mainBranch", "main")
        self.game_id = doc.get("gameId") or self.repo_path.name
        self.game_title = doc.get("gameTitle") or self.game_id
        self.root_place_id = None
        known = set()
        for p in doc.get("places", []):
            if not p.get("placeId"):
                continue
            known.add(int(p["placeId"]))
            if p["slug"] == MAIN_SLUG:
                self.root_place_id = int(p["placeId"])
            else:
                self.seed_branches[p["slug"]] = {
                    "branch": p["branch"], "placeId": int(p["placeId"]),
                    "publishedCommit": None, "buildId": None}
        for p in doc.get("pool", []):
            if p.get("placeId"):
                known.add(int(p["placeId"]))
                self.seed_pool.append(int(p["placeId"]))
        self.known_places = known
        if self.root_place_id is None:
            raise ValueError(f"{path}: no place with slug 'main'")


def slug_of(branch):
    return branch.replace("/", "-")


# ----------------------------------------------------------- manifest
# Shape (shared with the in-game harness — do not change casually):
# { version: 1, updatedAt, mainPlaceId, mainPublishedCommit,
#   branches: { slug: {branch, placeId, publishedCommit, buildId, actor?} },
#   pool: [placeId], nextPlaceNumber, requests: {createPlaces} }
# `version` is the manifest FORMAT version (the harness seeds 1 and
# detects changes via updatedAt). Concurrency (AUDIT #7) is optimistic:
# every read-modify-write snapshots a token over (version, updatedAt,
# canonical content); before writing, the stored manifest is re-read
# and compared — on mismatch the mutation is retried once from fresh
# state, so a lost update surfaces instead of silently landing.

def default_manifest(cfg: Config):
    return {"version": 1, "updatedAt": 0, "mainPlaceId": cfg.root_place_id,
            "mainPublishedCommit": None,
            "branches": {k: dict(v) for k, v in cfg.seed_branches.items()},
            "pool": list(cfg.seed_pool),
            "nextPlaceNumber": 11, "requests": {"createPlaces": 0}}


def normalise_manifest(cfg: Config, manifest):
    if not isinstance(manifest, dict):
        manifest = default_manifest(cfg)
    # In-game Lua serialises empty maps as JSON arrays — normalise.
    if isinstance(manifest.get("branches"), list):
        manifest["branches"] = {}
    if not isinstance(manifest.get("branches"), dict):
        manifest = {**default_manifest(cfg), **manifest, "branches": {}}
    if not isinstance(manifest.get("pool"), list):
        manifest["pool"] = []
    if not isinstance(manifest.get("requests"), dict):
        manifest["requests"] = {"createPlaces": 0}
    manifest.setdefault("mainPlaceId", cfg.root_place_id)
    manifest.setdefault("mainPublishedCommit", None)
    manifest.setdefault("nextPlaceNumber", 11)
    manifest.setdefault("version", 1)
    # SAFETY (reconcile.py, 2026-12-07 probe incident): when the config
    # carries a verified place list, a corrupted manifest value must
    # never redirect a publish to an unknown place.
    if cfg.known_places is not None:
        for entry in manifest["branches"].values():
            if entry.get("placeId") is not None and entry["placeId"] not in cfg.known_places:
                entry["placeId"] = None
                entry["publishedCommit"] = None
        manifest["pool"] = [pid for pid in manifest["pool"] if pid in cfg.known_places]
    return manifest


def manifest_token(manifest):
    canonical = json.dumps(manifest, sort_keys=True)
    return hashlib.sha256(canonical.encode()).hexdigest()


def load_manifest(cfg: Config):
    raw = ds_get(cfg.universe_id, cfg.datastore, DATASTORE_ENTRY)
    manifest = normalise_manifest(cfg, raw if raw is not None else default_manifest(cfg))
    return manifest, manifest_token(manifest)


class ManifestConflict(RuntimeError):
    pass


def save_manifest(cfg: Config, manifest, expected_token):
    """Write only if the stored manifest still matches expected_token."""
    current_raw = ds_get(cfg.universe_id, cfg.datastore, DATASTORE_ENTRY)
    current = normalise_manifest(cfg, current_raw if current_raw is not None
                                 else default_manifest(cfg))
    if manifest_token(current) != expected_token:
        raise ManifestConflict("manifest changed since it was read")
    manifest["updatedAt"] = int(time.time())
    ds_set(cfg.universe_id, cfg.datastore, DATASTORE_ENTRY, manifest)


def update_manifest(cfg: Config, mutate):
    """Run mutate(manifest) -> changed: bool with optimistic
    concurrency: on a write conflict, re-read and retry ONCE.
    mutate may publish as a side effect; it receives a `published`
    dict (slug -> (sha, buildId)) shared across attempts so a retry
    never republishes what this run already published."""
    published = {}
    last_error = None
    for _attempt in range(2):
        manifest, token = load_manifest(cfg)
        changed = mutate(manifest, published)
        if not changed:
            return manifest, False
        try:
            save_manifest(cfg, manifest, token)
            return manifest, True
        except ManifestConflict as e:
            last_error = e
    raise ManifestConflict(f"manifest still changing after one retry: {last_error}")


# -------------------------------------------------------------- build

def resolve_tool(name):
    env = os.environ.get(f"BRANCHSTAGE_{name.upper()}")
    if env:
        return env
    found = shutil.which(name)
    if found:
        return found
    for cand in (ACTION_ROOT / ".branchstage-tools" / name / name,
                 ACTION_ROOT / ".branchstage-tools" / name):
        if cand.exists():
            return str(cand)
    return name  # let the subprocess error name the missing tool


def compile_gate(rbxl: Path):
    """Luau-compile every script in the built place (syncheck.luau)."""
    lune = resolve_tool("lune")
    r = subprocess.run([lune, "run", str(ENGINE_DIR / "syncheck.luau"), str(rbxl)],
                       capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr)
    if r.returncode != 0:
        raise RuntimeError(f"compile gate failed for {rbxl}")


def build_branch(cfg: Config, branch, sha, places):
    """Worktree at sha -> overlay assemble -> compile gate -> .rbxl path."""
    slug = slug_of(branch)
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    places_json = BUILD_DIR / "places.json"
    places_json.write_text(json.dumps(
        [{"slug": p["slug"], "placeId": p["placeId"]} for p in places]))
    worktree = BUILD_DIR / "worktrees" / slug
    if worktree.exists():
        git(cfg.repo_path, "worktree", "remove", "--force", str(worktree), check=False)
    git_fetch(cfg.repo_path)
    r = git(cfg.repo_path, "worktree", "add", "--detach", str(worktree), sha, check=False)
    if r.returncode != 0:
        raise RuntimeError(f"worktree for {branch}@{sha[:7]} failed: {r.stderr.strip()}")
    try:
        out = BUILD_DIR / f"overlay-{slug}.rbxl"
        r = subprocess.run(
            [sys.executable, str(ENGINE_DIR / "assemble.py"),
             "--overlay", str(worktree), "--game-id", cfg.game_id,
             "--game-title", cfg.game_title, "--branch-label", slug,
             "--places-json", str(places_json), "--out", str(out),
             "--rojo", resolve_tool("rojo")],
            capture_output=True, text=True)
        sys.stdout.write(r.stdout)
        if r.returncode != 0:
            sys.stderr.write(r.stderr)
            raise RuntimeError(f"assemble failed for {branch}: exit {r.returncode}")
        build_id = None
        for line in r.stdout.splitlines():
            if "buildId=" in line:
                build_id = line.rsplit("buildId=", 1)[1].rstrip(")").strip()
        compile_gate(out)
        return out, build_id
    finally:
        git(cfg.repo_path, "worktree", "remove", "--force", str(worktree), check=False)


def places_list(cfg: Config, manifest):
    """Every place a build's registry must carry (main + assigned)."""
    out = [{"slug": MAIN_SLUG, "branch": cfg.main_branch,
            "placeId": cfg.root_place_id}]
    for slug, entry in sorted(manifest["branches"].items()):
        if entry.get("placeId"):
            out.append({"slug": slug, "branch": entry["branch"],
                        "placeId": entry["placeId"]})
    return out


def publish_branch(cfg: Config, manifest, branch, sha, published):
    """Build + publish one branch (or main) and record the result into
    the manifest dict in place. Returns a change description."""
    slug = MAIN_SLUG if branch == cfg.main_branch else slug_of(branch)
    if slug in published:  # retry attempt: already done this run
        got_sha, build_id = published[slug]
        if branch == cfg.main_branch:
            manifest["mainPublishedCommit"] = got_sha
        else:
            manifest["branches"][slug]["publishedCommit"] = got_sha
            manifest["branches"][slug]["buildId"] = build_id
        return f"{branch} published @ {got_sha[:7]} (recorded on retry)"
    if branch == cfg.main_branch:
        place_id = cfg.root_place_id
    else:
        place_id = manifest["branches"][slug].get("placeId")
        if not place_id:
            raise RuntimeError(f"{branch}: no place assigned")
    rbxl, build_id = build_branch(cfg, branch, sha, places_list(cfg, manifest))
    status, body = publish_place(cfg.universe_id, place_id, rbxl)
    if status != 200:
        raise RuntimeError(f"publish {branch} -> place {place_id}: "
                           f"HTTP {status}: {body[:300]}")
    print(f"branchstage: {branch} -> place {place_id}: HTTP 200 {body[:120]}")
    published[slug] = (sha, build_id)
    if branch == cfg.main_branch:
        manifest["mainPublishedCommit"] = sha
    else:
        entry = manifest["branches"][slug]
        entry["publishedCommit"] = sha
        entry["buildId"] = build_id
        actor = os.environ.get("GITHUB_ACTOR")
        if actor:
            entry["actor"] = actor
    return f"{branch} published @ {sha[:7]} -> place {place_id}"


# ------------------------------------------------------------ summary

def step_summary(markdown: str):
    print(markdown)
    target = os.environ.get("GITHUB_STEP_SUMMARY")
    if target:
        with open(target, "a", encoding="utf-8") as f:
            f.write(markdown + "\n")


# ----------------------------------------------------------- commands

def active_branch_heads(cfg: Config):
    """branch -> head sha for the main branch + glob branches on origin."""
    heads = {}
    main_head = remote_head(cfg.repo_path, cfg.main_branch)
    if main_head:
        heads[cfg.main_branch] = main_head
    for name in remote_branches(cfg.repo_path):
        if name != cfg.main_branch and any(fnmatch.fnmatch(name, g) for g in cfg.branch_globs):
            sha = remote_head(cfg.repo_path, name)
            if sha:
                heads[name] = sha
    return heads


def cmd_doctor(cfg: Config) -> int:
    checks = []  # (name, ok, detail, fatal)

    status, place = get_place(cfg.universe_id, cfg.root_place_id)
    if status == 200 and place:
        # v2 resource path: "universes/{id}/places/{id}" — the request
        # was already scoped to the config universe, so a 200 here with
        # a matching path confirms both reachability and universe.
        place_path = str(place.get("path", ""))
        ok = place_path == f"universes/{cfg.universe_id}/places/{cfg.root_place_id}"
        checks.append(("root place reachable via API key", True,
                       f"place {cfg.root_place_id} "
                       f"({place.get('displayName', '?')})", True))
        checks.append(("place universe matches config", ok,
                       f"api path={place_path}", True))
    else:
        checks.append(("root place reachable via API key", False,
                       f"HTTP {status}", True))

    manifest = None
    try:
        manifest, _ = load_manifest(cfg)
        checks.append(("manifest readable", True,
                       f"store {cfg.datastore}/manifest", True))
    except Exception as e:
        checks.append(("manifest readable", False, str(e)[:200], True))

    heads = {}
    try:
        heads = active_branch_heads(cfg)
        checks.append(("repo branches readable", True,
                       f"{len(heads)} active (glob {cfg.branch_glob!r})", True))
    except Exception as e:
        checks.append(("repo branches readable", False, str(e)[:200], True))

    pool_size = assigned = 0
    if manifest is not None:
        pool_size = len(manifest["pool"])
        assigned = sum(1 for b in manifest["branches"].values() if b.get("placeId"))
        branch_count = max(0, len(heads) - 1)
        shortfall = branch_count - (assigned + pool_size)
        checks.append(("place pool covers active branches", shortfall <= 0,
                       f"{branch_count} branches, {assigned} assigned, "
                       f"{pool_size} free", False))

    lines = ["## BranchStage doctor", "",
             f"- universe: `{cfg.universe_id}`  root place: `{cfg.root_place_id}`",
             f"- repo: `{cfg.repo_path}`  branch glob: `{cfg.branch_glob}`", ""]
    for name, ok, detail, _fatal in checks:
        lines.append(f"- {'✅' if ok else '❌'} **{name}** — {detail}")
    if manifest is not None:
        lines.append("")
        lines.append(f"Manifest: {len(manifest['branches'])} branches tracked, "
                     f"pool {pool_size}, main @ "
                     f"{(manifest.get('mainPublishedCommit') or 'unpublished')[:7] if manifest.get('mainPublishedCommit') else 'unpublished'}")
    step_summary("\n".join(lines))
    return 1 if any(not ok and fatal for _n, ok, _d, fatal in checks) else 0


def cmd_stage(cfg: Config, branch: str) -> int:
    head = remote_head(cfg.repo_path, branch)
    if not head:
        print(f"branchstage: branch {branch!r} not found on origin", file=sys.stderr)
        return 2
    is_main = branch == cfg.main_branch
    slug = MAIN_SLUG if is_main else slug_of(branch)
    outcome = {"code": 0, "summary": []}

    def mutate(manifest, published):
        if is_main:
            if manifest.get("mainPublishedCommit") == head:
                outcome["summary"].append(
                    f"main is up to date @ {head[:7]} — nothing published, "
                    f"manifest untouched.")
                return False
            outcome["summary"].append(publish_branch(cfg, manifest, branch, head, published))
            return True
        entry = manifest["branches"].get(slug)
        if entry is not None and entry.get("publishedCommit") == head and entry.get("placeId"):
            outcome["summary"].append(
                f"{branch} is up to date @ {head[:7]} in place "
                f"{entry['placeId']} — nothing published, manifest untouched.")
            return False
        if entry is None:
            entry = {"branch": branch, "placeId": None,
                     "publishedCommit": None, "buildId": None}
            manifest["branches"][slug] = entry
        if not entry.get("placeId"):
            if manifest["pool"]:
                entry["placeId"] = manifest["pool"].pop(0)
            else:
                unassigned = sum(1 for b in manifest["branches"].values()
                                 if not b.get("placeId"))
                manifest["requests"]["createPlaces"] = unassigned
                outcome["summary"].append(
                    f"::warning::pool empty — {branch} has no place. Recorded "
                    f"requests.createPlaces={unassigned}; the start place "
                    f"creates pool places on its next boot, then re-run stage.")
                return True  # persist the request
        outcome["summary"].append(publish_branch(cfg, manifest, branch, head, published))
        return True

    update_manifest(cfg, mutate)
    place_id = cfg.root_place_id if is_main else None
    if not is_main:
        manifest, _ = load_manifest(cfg)
        entry = manifest["branches"].get(slug) or {}
        place_id = entry.get("placeId")
    lines = [f"## BranchStage stage — {branch}", ""]
    lines += [f"- {s}" for s in outcome["summary"]]
    if outcome["code"] == 0 and place_id:
        lines.append(f"- place: `{place_id}`  commit: `{head[:7]}`")
    elif outcome["code"] == 0:
        lines.append("- place: pending (pool empty — request recorded)")
    step_summary("\n".join(lines))
    return outcome["code"]


def cmd_sweep(cfg: Config) -> int:
    """reconcile.py behaviour: make the staging universe match the repo."""
    git_fetch(cfg.repo_path)
    repo_slug = github_repo_slug(cfg.repo_path)
    heads = active_branch_heads(cfg)
    main_head = heads.get(cfg.main_branch)

    # Active = main + glob branches NOT merged into main. A branch is
    # retired when it is deleted, stops matching the glob, is merged
    # (ancestry), or has a merged PR (squash/rebase — AUDIT #5).
    active = {}
    if main_head:
        active[cfg.main_branch] = main_head
    for branch, sha in heads.items():
        if branch == cfg.main_branch:
            continue
        if is_merged(cfg.repo_path, branch, cfg.main_branch):
            continue
        if pr_merged(repo_slug, branch):
            continue
        active[branch] = sha

    changes = []

    def mutate(manifest, published):
        changed = False
        # Retire branches that vanished or merged.
        for slug in list(manifest["branches"].keys()):
            entry = manifest["branches"][slug]
            if entry["branch"] not in active:
                if entry.get("placeId"):
                    manifest["pool"].append(entry["placeId"])
                changes.append(f"retired {entry['branch']} "
                               f"(place {entry.get('placeId')} back to pool)")
                del manifest["branches"][slug]
                changed = True
        # Assign places to new branches.
        for branch in active:
            if branch == cfg.main_branch:
                continue
            slug = slug_of(branch)
            if slug not in manifest["branches"]:
                place_id = manifest["pool"].pop(0) if manifest["pool"] else None
                manifest["branches"][slug] = {
                    "branch": branch, "placeId": place_id,
                    "publishedCommit": None, "buildId": None}
                changes.append(f"new branch {branch} -> place "
                               f"{place_id or 'NONE (pool empty)'}")
                changed = True
            elif manifest["branches"][slug].get("placeId") is None and manifest["pool"]:
                manifest["branches"][slug]["placeId"] = manifest["pool"].pop(0)
                changes.append(f"{branch} assigned pooled place "
                               f"{manifest['branches'][slug]['placeId']}")
                changed = True
        # Pool shortfall -> the start place creates more on next boot.
        unassigned = sum(1 for b in manifest["branches"].values() if not b.get("placeId"))
        if manifest["requests"].get("createPlaces") != unassigned:
            manifest["requests"]["createPlaces"] = unassigned
            changed = True
        # Publish main if it moved.
        if main_head and manifest.get("mainPublishedCommit") != main_head:
            changes.append(publish_branch(cfg, manifest, cfg.main_branch,
                                          main_head, published))
            changed = True
        # Publish new/stale branches.
        for slug, entry in manifest["branches"].items():
            if not entry.get("placeId"):
                continue
            head = active.get(entry["branch"])
            if head and entry.get("publishedCommit") != head:
                changes.append(publish_branch(cfg, manifest, entry["branch"],
                                              head, published))
                changed = True
        return changed

    manifest, saved = update_manifest(cfg, mutate)
    summary = {"changes": changes, "branches": len(manifest["branches"]),
               "pool": len(manifest["pool"]), "manifestSaved": saved}
    print(json.dumps(summary))
    lines = ["## BranchStage sweep", ""]
    if changes:
        lines += [f"- {c}" for c in changes]
    else:
        lines.append("- no changes — staging already matches the repo")
    lines.append(f"- branches tracked: {summary['branches']}  pool free: {summary['pool']}")
    step_summary("\n".join(lines))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("cmd", choices=["doctor", "stage", "sweep"])
    ap.add_argument("--branch", default=None, help="branch to stage (stage mode)")
    ap.add_argument("--config", default="branchstage.toml",
                    help="branchstage.toml (or staging.worldspin.json for VM tests)")
    args = ap.parse_args()
    try:
        cfg = Config(Path(args.config))
    except Exception as e:
        print(f"branchstage: config error: {e}", file=sys.stderr)
        return 2
    try:
        if args.cmd == "doctor":
            return cmd_doctor(cfg)
        if args.cmd == "stage":
            if not args.branch:
                print("branchstage: stage requires --branch", file=sys.stderr)
                return 2
            return cmd_stage(cfg, args.branch)
        return cmd_sweep(cfg)
    except ManifestConflict as e:
        print(f"branchstage: {e}", file=sys.stderr)
        return 1
    except RuntimeError as e:
        print(f"branchstage: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
