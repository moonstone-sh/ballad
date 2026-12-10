-- ctx.fs: directory listing, stat/lstat and mkdir offered to plugin methods.
-- Run from the repository root inside Ballad's environment:
--   moon exec -- lua tests/test_plugin_fs.lua
local function cwd()
  local pipe = assert(io.popen("pwd"))
  local value = pipe:read("*l")
  pipe:close()
  return value
end
-- Absolute: the pipeline check below runs from a scratch directory.
local ROOT = os.getenv("BALLAD_ROOT") or cwd()
package.path = ROOT .. "/src/?.lua;" .. ROOT .. "/src/?/init.lua;" .. package.path

local plugin_fs = require("ballad.plugin_fs")
local process = require("ballad.process")

local failures = 0
local function check(cond, message)
  if not cond then
    failures = failures + 1
    io.stderr:write("FAIL: " .. message .. "\n")
  end
end
local function eq(actual, expected, message)
  check(actual == expected, message .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

local work = os.tmpname()
os.remove(work)
local function sh(command) assert(process.command_ok(command), command) end
sh("mkdir -p " .. process.quote(work .. "/tree/sub"))
local function write(path, content)
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end
write(work .. "/tree/b.txt", "bee")
write(work .. "/tree/a.txt", "a")
write(work .. "/tree/.hidden", "")
local symlinks = not process.is_windows()
if symlinks then sh("ln -s b.txt " .. process.quote(work .. "/tree/link")) end

-- list: names only, no dot entries, sorted bytewise.
local names, list_err = plugin_fs.list(work .. "/tree")
check(names ~= nil, "list returns names: " .. tostring(list_err))
local expected = symlinks and { ".hidden", "a.txt", "b.txt", "link", "sub" } or { ".hidden", "a.txt", "b.txt", "sub" }
eq(table.concat(names or {}, ","), table.concat(expected, ","), "list entries")
local missing_names, missing_err = plugin_fs.list(work .. "/missing")
check(missing_names == nil and type(missing_err) == "string" and missing_err:find("missing", 1, true), "list of a missing directory is nil plus a message naming it")
local file_names, file_err = plugin_fs.list(work .. "/tree/a.txt")
check(file_names == nil and file_err:find("not a directory", 1, true), "list of a file is nil plus 'not a directory'")

-- stat follows symlinks; lstat does not.
local st = assert(plugin_fs.stat(work .. "/tree/b.txt"))
eq(st.type, "file", "stat type of a file")
eq(st.size, 3, "stat size")
check(math.type == nil or math.type(st.modified) == "integer", "stat modified is an integer")
check(type(st.modified) == "number" and st.modified > 0, "stat modified is an epoch time")
check(st.target == nil, "stat has no link target")
eq(assert(plugin_fs.stat(work .. "/tree/sub")).type, "directory", "stat type of a directory")
local nothing, stat_err = plugin_fs.stat(work .. "/tree/nope")
check(nothing == nil and type(stat_err) == "string" and stat_err:find("nope", 1, true), "stat of a missing path is nil plus a message naming it")
local lnothing, lstat_err = plugin_fs.lstat(work .. "/tree/nope")
check(lnothing == nil and type(lstat_err) == "string", "lstat of a missing path is nil plus a message")
eq(assert(plugin_fs.lstat(work .. "/tree/a.txt")).type, "file", "lstat of a plain file")
if symlinks then
  eq(assert(plugin_fs.stat(work .. "/tree/link")).type, "file", "stat follows a symlink")
  local link = assert(plugin_fs.lstat(work .. "/tree/link"))
  eq(link.type, "link", "lstat reports the link itself")
  eq(link.target, "b.txt", "lstat reports the link target")
  sh("ln -s nowhere " .. process.quote(work .. "/dangling"))
  check(plugin_fs.stat(work .. "/dangling") == nil, "stat of a dangling link is nil")
  eq(assert(plugin_fs.lstat(work .. "/dangling")).type, "link", "lstat of a dangling link")
end

-- mkdir: one level by default, parents on request, existing directory is fine.
check(plugin_fs.mkdir(work .. "/made") == true, "mkdir creates one directory")
eq(assert(plugin_fs.stat(work .. "/made")).type, "directory", "mkdir result is a directory")
check(plugin_fs.mkdir(work .. "/made") == true, "mkdir of an existing directory succeeds")
check(plugin_fs.mkdir(work .. "/made/") == true, "mkdir accepts a trailing separator")
local deep_ok, deep_err = plugin_fs.mkdir(work .. "/x/y/z")
check(deep_ok == nil and type(deep_err) == "string", "mkdir without parents refuses missing parents")
check(plugin_fs.stat(work .. "/x") == nil, "a refused mkdir creates nothing")
check(plugin_fs.mkdir(work .. "/x/y/z", { parents = true }) == true, "mkdir with parents creates the chain")
eq(assert(plugin_fs.stat(work .. "/x/y/z")).type, "directory", "mkdir with parents leaf")
check(plugin_fs.mkdir(work .. "/x/y/z", { parents = true }) == true, "mkdir with parents is idempotent")
local over_ok, over_err = plugin_fs.mkdir(work .. "/tree/a.txt/child", { parents = true })
check(over_ok == nil and over_err:find("a.txt", 1, true), "mkdir through a file fails naming it")
local file_ok, file_mkdir_err = plugin_fs.mkdir(work .. "/tree/a.txt")
check(file_ok == nil and file_mkdir_err:find("file", 1, true), "mkdir over an existing file fails")

-- Relative paths resolve against Ballad's working directory.
local previous = process.cwd()
local relative_dir = "plugin-fs-relative-" .. tostring(os.time())
check(plugin_fs.mkdir(relative_dir .. "/inner", { parents = true }) == true, "relative mkdir with parents")
eq(assert(plugin_fs.stat(previous .. "/" .. relative_dir .. "/inner")).type, "directory", "relative mkdir lands under the cwd")
sh("rm -rf " .. process.quote(relative_dir))

-- Argument errors are programming errors and raise.
check(not pcall(plugin_fs.list, nil), "list(nil) raises")
check(not pcall(plugin_fs.stat, ""), "stat('') raises")
check(not pcall(plugin_fs.mkdir, work .. "/m", true), "mkdir with non-table options raises")

-- Without LuaFileSystem for this ABI, ctx.fs raises a clear error instead of
-- failing late, and never loads an lfs built for another ABI (that crashes).
local interpreter = arg and arg[-1] or "lua"
local running_abi = _VERSION:match("^Lua (%d+%.%d+)$")
local other_abi = running_abi == "5.1" and "5.4" or "5.1"
local foreign = work .. "/foreign/lib/lua/" .. other_abi
sh("mkdir -p " .. process.quote(foreign))
write(foreign .. "/lfs.so", "not a shared object\n")
local probe_script = work .. "/no-lfs.lua"
write(probe_script, table.concat({
  "package.path = " .. string.format("%q", ROOT .. "/src/?.lua;") .. " .. package.path",
  "package.cpath = " .. string.format("%q", foreign .. "/?.so"),
  "package.preload.lfs = nil",
  "local ok, err = pcall(require('ballad.plugin_fs').list, '.')",
  "io.write(tostring(ok), ' ', tostring(err))",
}, "\n"))
local pipe = assert(io.popen("env -u MOONSTONE_PACKAGE_ROOT_LUAFILESYSTEM " .. process.quote(interpreter) .. " " .. process.quote(probe_script) .. " 2>&1"))
local no_lfs = pipe:read("*a")
pipe:close()
check(no_lfs:find("^false ctx.fs requires LuaFileSystem") ~= nil, "missing LuaFileSystem raises a clear error, got: " .. no_lfs)
check(not no_lfs:find(foreign, 1, true), "an lfs under another ABI's lua/X.Y directory is never tried, got: " .. no_lfs)

-- Plugin methods receive the same API as ctx.fs during a pipeline run.
local partiture = require("ballad.partiture")
local graph_mod = require("ballad.graph")
local seen = nil
local probe = {
  name = "test.fs_probe",
  version = "0.1.0",
  methods = { scan = { inputs = {}, outputs = { "asset_set" }, cacheable = false, parallel_safe = false } },
  scan = function(ctx, _, opts)
    seen = { has_fs = ctx.fs == plugin_fs, names = ctx.fs.list(opts.dir) }
    return graph_mod.AssetSet.new()
  end,
}
local pipeline_dir = work .. "/pipeline"
sh("mkdir -p " .. process.quote(pipeline_dir))
local ok_run, run_err = pcall(function()
  local cwd = process.cwd()
  -- Keep .ballad/ run state out of the repository.
  local chdir_ok = pcall(function() require("lfs").chdir(pipeline_dir) end)
  assert(chdir_ok, "cannot enter the pipeline scratch directory")
  local result_ok, result_err = pcall(function()
    local p = partiture.build(function(pp)
      local probe_plugin = pp:use(probe)
      pp.sink.none(probe_plugin.scan({ dir = work .. "/tree" }))
    end)
    p:execute()
  end)
  require("lfs").chdir(cwd)
  if not result_ok then error(result_err, 0) end
end)
check(ok_run, "pipeline with a ctx.fs probe runs: " .. tostring(run_err))
check(seen and seen.has_fs, "plugin ctx carries ctx.fs")
eq(seen and table.concat(seen.names or {}, ",") or "", table.concat(expected, ","), "plugin lists through ctx.fs")

sh("rm -rf " .. process.quote(work))
if failures > 0 then
  io.stderr:write(failures .. " ctx.fs check(s) failed\n")
  os.exit(1)
end
print("PASS: ctx.fs lists, stats and creates directories for plugins")
