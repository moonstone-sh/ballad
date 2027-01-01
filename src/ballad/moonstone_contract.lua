---@meta

local dkjson = require("dkjson")
local fs = require("ballad.fs")
local path = require("ballad.path")
local process = require("ballad.process")

local contract = {}

local function capture_json(root, moon_bin, args, required)
  local invocation = { "-C", root }
  for _, arg in ipairs(args) do invocation[#invocation + 1] = arg end
  local result = process.capture_run({ tool = moon_bin or "moon", args = invocation })
  local output = result.exit_code == 0 and result.stdout or ""
  local description = table.concat(args, " ")
  if output == "" then
    if required then
      error("moonstone contract query failed: moon " .. description
        .. (result.stderr ~= "" and ("\n" .. result.stderr) or "") .. "\nCommand: " .. result.command)
    end
    return nil
  end

  local decoded, _, err = dkjson.decode(output)
  if type(decoded) ~= "table" then
    error("moonstone contract query returned invalid JSON for 'moon " .. description .. "': " .. tostring(err))
  end
  return decoded
end

---@param root string
---@param moon_bin string|nil
---@return table
function contract.manifest_export(root, moon_bin)
  local document = capture_json(root, moon_bin, { "manifest", "export", "--json" }, true)
  if document.contract ~= "moonstone:manifest:v1" or type(document.manifest) ~= "table" then
    error("moonstone contract query returned an unsupported manifest document")
  end
  return document
end

---@param root string
---@param moon_bin string|nil
---@return table|nil
function contract.lock_export(root, moon_bin)
  local lock_path = path.join(root, "moonstone.lock")
  if not fs.read_file(lock_path) then return nil end

  local document = capture_json(root, moon_bin, { "lock", "export", "--json" }, true)
  if document.contract ~= "moonstone:lock:v1" then
    error("moonstone contract query returned an unsupported lock document")
  end

  if type(document.packages) ~= "table" then
    if type(document.realizations) ~= "table" then
      error("moonstone contract query returned an unsupported lock document")
    end
    document.packages = document.realizations
  end

  return document
end

---@param document table
---@return table
function contract.project_manifest(document)
  local manifest = document.manifest
  local project = manifest.project or {}
  return {
    manifest_version = manifest.manifest_version,
    package = {
      name = project.name,
      version = project.version,
      kind = project.kind,
      description = project.description,
      readme = project.readme,
    },
    runtime = manifest.runtime or {},
    origin = manifest.origin,
    tidy = manifest.tidy or {},
    dependencies = manifest.dependencies or {},
    registries = manifest.registries or {},
  }
end

return contract
