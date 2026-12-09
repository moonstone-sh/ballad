---@meta

-- `ctx.fs`: directory listing, stat and mkdir for plugin methods.
--
-- Plugins run inside Ballad's process. A plugin that loads its own native
-- module (LuaFileSystem built for some other project's interpreter) can crash
-- that process when the Lua ABI differs. Ballad depends on LuaFileSystem
-- itself, so Moonstone builds it for Ballad's interpreter, and exposes the
-- operations plugins need here. Plugins stay pure Lua.
--
-- Filesystem conditions (missing path, permission denied, not a directory)
-- return `nil, message`; the message names the path. A Ballad environment without LuaFileSystem raises an
-- error: that is a broken installation, not something a plugin can handle.

---@class PluginFsStat
---@field type string "file", "directory", "link", "socket", "named pipe", "char device", "block device" or "other"
---@field size integer size in bytes
---@field modified integer last modification time, seconds since the epoch
---@field permissions string|nil e.g. "rw-r--r--"
---@field target string|nil symlink target (lstat of a link only)

---@class PluginFsMkdirOptions
---@field parents boolean|nil create missing parent directories (default false)

---@class PluginFs
---@field list fun(dir: string): string[]|nil, string|nil
---@field stat fun(path: string): PluginFsStat|nil, string|nil
---@field lstat fun(path: string): PluginFsStat|nil, string|nil
---@field mkdir fun(path: string, opts: PluginFsMkdirOptions|nil): true|nil, string|nil

local plugin_fs = {}

local lfs_module = nil
local lfs_error = nil

-- Moonstone versions that do not project a tool's native modules into
-- LUA_CPATH still export the package root. Only the running interpreter's ABI
-- directory is searched: a C module built for another ABI crashes the process.
local function package_root_cpath(root)
  local abi = _VERSION:match("^Lua (%d+%.%d+)$") or "5.1"
  local dir = root .. "/lib/lua/" .. abi
  return table.concat({ dir .. "/?.so", dir .. "/?.dylib", dir .. "/?.dll" }, ";")
end

---@return table
local function lfs()
  if lfs_module then return lfs_module end
  if lfs_error then error(lfs_error, 0) end
  local ok, module = pcall(require, "lfs")
  if not ok then
    local root = os.getenv("MOONSTONE_PACKAGE_ROOT_LUAFILESYSTEM")
    if root and root ~= "" then
      package.cpath = package_root_cpath(root) .. ";" .. package.cpath
      ok, module = pcall(require, "lfs")
    end
  end
  if not ok then
    lfs_error = "ctx.fs requires LuaFileSystem in Ballad's environment: " .. tostring(module)
    error(lfs_error, 0)
  end
  lfs_module = module
  return module
end

local function check_path(fn, value)
  if type(value) ~= "string" or value == "" then
    error("ctx.fs." .. fn .. " expects a non-empty path string", 3)
  end
end

local function describe(attributes, with_target)
  local result = {
    type = attributes.mode,
    size = attributes.size,
    modified = attributes.modification,
    permissions = attributes.permissions,
  }
  if with_target and attributes.mode == "link" then result.target = attributes.target end
  return result
end

---Names in `dir`, without `.` and `..`, sorted bytewise.
---@param dir string
---@return string[]|nil, string|nil
function plugin_fs.list(dir)
  check_path("list", dir)
  local l = lfs()
  local mode, attr_err = l.attributes(dir, "mode")
  if not mode then return nil, tostring(attr_err) end
  if mode ~= "directory" then return nil, "cannot list " .. dir .. ": not a directory" end
  local ok, iter, state = pcall(l.dir, dir)
  if not ok then return nil, "cannot list " .. dir .. ": " .. tostring(iter) end
  local names = {}
  for name in iter, state do
    if name ~= "." and name ~= ".." then names[#names + 1] = name end
  end
  table.sort(names)
  return names
end

---Attributes of `path`, following symlinks.
---@param path string
---@return PluginFsStat|nil, string|nil
function plugin_fs.stat(path)
  check_path("stat", path)
  local attributes, err = lfs().attributes(path)
  if not attributes then return nil, tostring(err) end
  return describe(attributes, false)
end

---Attributes of `path` itself: a symlink reports `type = "link"` and its `target`.
---@param path string
---@return PluginFsStat|nil, string|nil
function plugin_fs.lstat(path)
  check_path("lstat", path)
  local attributes, err = lfs().symlinkattributes(path)
  if not attributes then return nil, tostring(err) end
  return describe(attributes, true)
end

local function mkdir_one(l, path)
  local mode = l.attributes(path, "mode")
  if mode == "directory" then return true end
  if mode then return nil, "cannot create directory " .. path .. ": a " .. mode .. " exists there" end
  local ok, err = l.mkdir(path)
  if ok then return true end
  -- Lost a race with another creator: the directory is what was asked for.
  if l.attributes(path, "mode") == "directory" then return true end
  return nil, "cannot create directory " .. path .. ": " .. tostring(err)
end

---Create `path`. An existing directory is success. With `{ parents = true }`
---missing parents are created too.
---@param path string
---@param opts PluginFsMkdirOptions|nil
---@return true|nil, string|nil
function plugin_fs.mkdir(path, opts)
  check_path("mkdir", path)
  if opts ~= nil and type(opts) ~= "table" then error("ctx.fs.mkdir options must be a table", 2) end
  local l = lfs()
  local trimmed = path:gsub("[/\\]+$", "")
  if trimmed == "" then return true end -- the filesystem root
  if not (opts and opts.parents) then return mkdir_one(l, trimmed) end

  -- Walk from the first component; keep a leading "/" or "C:/" prefix intact.
  local prefix, rest = trimmed:match("^([A-Za-z]:[/\\])(.*)$")
  if not prefix then prefix, rest = trimmed:match("^([/\\]+)(.*)$") end
  local current = prefix or ""
  rest = rest or trimmed
  for segment in rest:gmatch("[^/\\]+") do
    current = (current == "" or current:match("[/\\]$")) and (current .. segment) or (current .. "/" .. segment)
    if segment ~= "." then
      local ok, err = mkdir_one(l, current)
      if not ok then return nil, err end
    end
  end
  return true
end

return plugin_fs
