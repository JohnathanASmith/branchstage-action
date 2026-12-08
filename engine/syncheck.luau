-- syncheck.luau — Luau compile gate for a built .rbxl place file.
--
-- Usage: lune run engine/syncheck.luau <place.rbxl>
--
-- Deserialises the place and compiles the Source of every
-- LuaSourceContainer (Script / LocalScript / ModuleScript) with
-- luau.compile. Rojo build does NOT catch Luau syntax errors, so this
-- gate runs before any publish (standing rule since the 2026-12-07
-- staging incident, where a stray `end` shipped a dead harness).
-- Exits 0 when every script compiles, 1 otherwise.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local stdio = require("@lune/stdio")

local path = process.args[1]
if not path then
	stdio.ewrite("syncheck: usage: lune run syncheck.luau <place.rbxl>\n")
	process.exit(2)
end

local okRead, data = pcall(fs.readFile, path)
if not okRead then
	stdio.ewrite(`syncheck: cannot read {path}: {data}\n`)
	process.exit(2)
end

local okPlace, place = pcall(roblox.deserializePlace, data)
if not okPlace then
	stdio.ewrite(`syncheck: cannot deserialise {path}: {place}\n`)
	process.exit(2)
end

local checked = 0
local failures = {}

local function visit(instance: Instance)
	if instance:IsA("LuaSourceContainer") then
		local container = instance :: LuaSourceContainer
		checked += 1
		local ok, err = pcall(luau.compile, container.Source)
		if not ok then
			-- luau.compile's error string drags a stack traceback along;
			-- keep only the compiler's own message.
			local message = tostring(err):gsub("\nstack traceback:.*$", "")
			table.insert(failures, `{instance:GetFullName()}: {message}`)
		end
	end
	for _, child in instance:GetChildren() do
		visit(child)
	end
end

visit(place)

if #failures > 0 then
	for _, failure in failures do
		stdio.ewrite(`syncheck: FAIL {failure}\n`)
	end
	stdio.ewrite(`syncheck: {#failures} of {checked} scripts failed to compile in {path}\n`)
	process.exit(1)
end

print(`syncheck: {checked} scripts compile-clean in {path}`)
process.exit(0)
