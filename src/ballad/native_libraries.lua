local fs = require("ballad.fs")
local path = require("ballad.path")

local M = {}

-- Native libraries packages provide (`native_lib`, which Moonstone projects
-- into .moonstone/env/lib/native and points `MOONSTONE_PACKAGE_ROOT_<NAME>`
-- at under `moon exec`; Hydronium Ink's libyogacore, say). A libexec layout
-- ships the host's (or opts.native_extensions') into lib/native and its
-- launchers point each owner's MOONSTONE_PACKAGE_ROOT_* there, so a package
-- finds them the way it does under `moon exec`.
local NATIVE_EXTENSIONS = { so = true, dylib = true, dll = true }
local host_native_extension
function M.host_extension()
  if host_native_extension then return host_native_extension end
  if require("ballad.process").is_windows() then
    host_native_extension = "dll"
  else
    local handle = io.popen("uname -s 2>/dev/null")
    local os_name = handle and handle:read("*l") or ""
    if handle then handle:close() end
    host_native_extension = os_name == "Darwin" and "dylib" or "so"
  end
  return host_native_extension
end

function M.package_root_env(name)
  return "MOONSTONE_PACKAGE_ROOT_" .. (name:upper():gsub("[^%w]", "_"))
end

function M.collect(meta, opts)
  opts = opts or {}
  local root = path.join(meta.root, ".moonstone/env/lib/native")
  local libraries, owners, seen = {}, {}, {}
  if not fs.is_dir(root) then return libraries, owners end
  local wanted = {}
  for _, ext in ipairs(opts.native_extensions or { M.host_extension() }) do wanted[ext] = true end
  for _, file in ipairs(fs.list_files(root)) do
    local relative = path.relative(file, root)
    local ext = relative:match("%.([^%./]+)$")
    if not (ext and NATIVE_EXTENSIONS[ext]) or wanted[ext] then
      local source = (fs.readlink(file) or file):gsub("\\", "/")
      local owner
      for _, package in ipairs(meta.packages or {}) do
        local artifact = package.artifact_path and package.artifact_path:gsub("\\", "/")
        if artifact and source:sub(1, #artifact + 1) == artifact .. "/" then owner = package.name end
      end
      libraries[#libraries + 1] = { src = source, relative = relative }
      if owner and not seen[owner] then
        seen[owner] = true
        owners[#owners + 1] = M.package_root_env(owner)
      end
    end
  end
  table.sort(owners)
  return libraries, owners
end

return M
