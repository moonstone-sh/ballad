local graph = require("ballad.graph")
local fs = require("ballad.fs")
local path = require("ballad.path")
local flavor = require("ballad.flavor")
local launchers = require("ballad.launcher")

local function local_package_name(name)
  local local_name = name:match("/([^/]+)$") or name
  return (local_name:gsub("%-", "_"))
end

local function export_filter(meta)
  local excluded = {}
  local dependencies = meta.dependencies or {}
  for _, role in ipairs({ "dev", "tool", "peer", "optional" }) do
    for dep_name, _ in pairs(dependencies[role] or {}) do
      excluded[local_package_name(dep_name)] = true
    end
  end

  return function(relative, source)
    local module_name = flavor.module_file(relative):gsub("%.lua$", ""):gsub("/init$", "")
    local top = module_name:match("^([^/]+)") or module_name
    if excluded[top] then return false end
    for name, _ in pairs(excluded) do
      if source and source:match("/" .. name .. "/src/") then return false end
    end
    return true
  end
end

local function glob_to_pattern(glob)
  local pattern = glob:gsub("([%.%+%-%^%$%(%)%%])", "%%%1")
  pattern = pattern:gsub("%*%*/", ".-/")
  pattern = pattern:gsub("%*%*", ".-")
  pattern = pattern:gsub("%*", "[^/]+")
  return "^" .. pattern .. "$"
end

local function matches_any(file_path, patterns)
  if not patterns then return true end
  for _, glob in ipairs(patterns) do
    if file_path:match(glob_to_pattern(glob)) then return true end
  end
  return false
end

local function is_default_excluded(relative)
  return relative:match("^%.git/")
    or relative:match("^%.moonstone/")
    or relative:match("^%.ballad/")
    or relative:match("^dist/")
    or relative == ".DS_Store"
    or relative:match("/%.DS_Store$")
    or relative == "moonstone.lock"
end

-- Lua (and LuaJIT) checks a version-suffixed env var (`LUA_PATH_5_4`,
-- `LUA_PATH_5_1`, ...) BEFORE the plain `LUA_PATH`/`LUA_CPATH`, using it
-- instead whenever it's set at all -- see lua.c/luaconf.h's own
-- getenv(LUA_PATH_VERSION) lookup. A launcher that exports only the plain
-- names is silently ignored the moment it runs inside an environment that
-- already set the suffixed one for some other reason (observed for real:
-- `moon exec --global` sets LUA_PATH_5_4 for its own project-scoped Lua
-- modules before invoking this launcher at all, so this launcher's own
-- carefully-constructed LUA_PATH -- pointing at ITS OWN libexec/src/lua
-- dirs -- was never even consulted, and every `require()` in the launched
-- program silently fell through to Lua's compiled-in relative-path
-- defaults instead). Appended after this launcher's own `export
-- LUA_PATH=...`/`export LUA_CPATH=...` lines, this propagates whatever
-- those just computed to every Lua 5.x suffix (not just this launcher's
-- own declared interpreter/abi -- LuaJIT reports itself as 5.1 regardless
-- of what a project's moonstone.toml calls it, and covering the whole
-- 5.1-5.5 family here is cheap and avoids needing to plumb the exact ABI
-- string through to every one of this file's launcher-generating call
-- sites just for this).
local LUA_PATH_VERSION_PROPAGATION = {
  'for _v in 5_1 5_2 5_3 5_4 5_5; do',
  '  eval "export LUA_PATH_$_v=\\"\\$LUA_PATH\\""',
  '  eval "export LUA_CPATH_$_v=\\"\\$LUA_CPATH\\""',
  'done',
}

local native_libraries = require("ballad.native_libraries").collect

local function lua_path_prefixes(roots)
  local prefixes = {}
  for _, root in ipairs(roots) do
    if root:sub(1, 1) == "/" or root:match("^%.%.?/") or root:match("/%.%.?/") then
      error("layout.libexec lua_paths entries must be relative paths")
    end
    table.insert(prefixes, "$LIBEXEC/" .. root .. "/?.lua")
    table.insert(prefixes, "$LIBEXEC/" .. root .. "/?/init.lua")
  end
  return table.concat(prefixes, ";")
end

local function directory_destination(value)
  if type(value) ~= "string" then error("layout.directory entries require a string .to destination") end
  if value == "" or value == "." then return "" end
  if value:sub(1, 1) == "/" then error("layout.directory destinations must be relative") end
  for segment in value:gmatch("[^/]+") do
    if segment == "." or segment == ".." then
      error("layout.directory destinations cannot contain . or .. segments")
    end
  end
  return value:gsub("/+$", "")
end

local function compose_directory(ctx, inputs, opts)
  opts = opts or {}
  local entries = opts.entries or {}
  if #entries == 0 then error("layout.directory requires at least one product entry") end
  if #entries ~= #inputs then error("layout.directory received an invalid product entry mapping") end

  local assets = graph.AssetSet.new()
  local destinations = {}
  for index, input in ipairs(inputs) do
    local destination_root = directory_destination(entries[index].to)
    for _, asset in ipairs(input.assets or {}) do
      if not asset.virtual_path or asset.virtual_path == "" then
        error("layout.directory can only compose materialized product assets")
      end
      local destination = destination_root == "" and asset.virtual_path or path.join(destination_root, asset.virtual_path)
      if destinations[destination] then error("layout.directory destination collision: " .. destination) end
      destinations[destination] = true
      assets:add(ctx.graph:add_asset({
        kind = asset.kind,
        source_path = asset.source_path,
        output_path = asset.output_path,
        virtual_path = destination,
        content = asset.content,
        generated = asset.generated,
        metadata = asset.metadata,
      }))
    end
  end
  assets:add(ctx.graph:add_asset({
    kind = "files",
    virtual_path = "directory-root",
    metadata = { layout = "directory", kind = opts.kind or "suite" },
  }))
  return assets
end

local function build_libexec_layout(ctx, inputs, opts, method_name, layout_name)
  opts = opts or {}
  local project_asset = inputs[1].assets[1]
  if not project_asset or project_asset.kind ~= "project" then
    ctx.fail("layout." .. method_name .. " requires a moonstone.project node as input")
  end
  local meta = project_asset.metadata
  local should_export = export_filter(meta)
  local libexec_root = "libexec/" .. (opts.name or "app")
  local bin_name = opts.bin or opts.name or "app"
  local entry = opts.entry or "src/main.lua"
  local interpreter = opts.interpreter or "lua"
  local runnable = opts.runnable
  if runnable == nil then runnable = true end
  local lua_paths = opts.lua_paths or { "lua", "src" }
  local selected_package = require("ballad.package_selection").new(meta, opts.packages)
  local files = {}
  local destinations = {}
  local function add_file(task)
    if destinations[task.dest] then
      error("destination collision: " .. task.dest)
    end
    destinations[task.dest] = task.src or "generated"
    table.insert(files, task)
  end
  for _, source in ipairs(fs.list_files(meta.root)) do
    local relative = path.relative(source, meta.root)
    if not is_default_excluded(relative) and matches_any(relative, opts.include) and not (opts.exclude and matches_any(relative, opts.exclude)) then
      add_file({ src = source, dest = libexec_root .. "/" .. relative, kind = "project" })
    end
  end
  local module_root = path.join(meta.root, ".moonstone/env/share/lua", path.abi_directory(meta.abi))
  if fs.is_dir(module_root) then
    for _, module_path in ipairs(fs.list_files(module_root)) do
      if fs.is_lua(module_path) then
        local relative = path.relative(module_path, module_root)
        local source = fs.readlink(module_path)
        if should_export(relative, source) and selected_package(source, relative, "lua_modules") then
          add_file({ src = source, dest = libexec_root .. "/lua/" .. relative, kind = "package" })
        end
      end
    end
  end
  local lib_module_root = path.join(meta.root, ".moonstone/env/lib/lua", path.abi_directory(meta.abi))
  -- `native_modules = false` leaves C modules to the consumer's Moonstone
  -- environment: a `target = "any"` artifact must not carry the exporting
  -- host's binaries, and its declared dependencies are built per consumer.
  if opts.native_modules ~= false and fs.is_dir(lib_module_root) then
    for _, module_path in ipairs(fs.list_files(lib_module_root)) do
      if fs.is_binary_module(module_path) then
        local relative = path.relative(module_path, lib_module_root)
        local source = fs.readlink(module_path)
        if should_export(relative, source) and selected_package(source, relative, "lua_cmodules") then
          add_file({ src = source, dest = libexec_root .. "/lib/" .. relative, kind = "package" })
        end
      end
    end
  end
  local native_libs, native_owners = native_libraries(meta, opts)
  for _, library in ipairs(native_libs) do
    add_file({ src = library.src, dest = libexec_root .. "/lib/native/" .. library.relative, kind = "package" })
  end
  if opts.bundle_runtime or opts.bundle_interpreter then
    local rt = meta.runtime or {}
    local art_path = meta.runtime_path or rt.artifact_path
    if art_path and type(rt.bin) == "table" then
      for bin_key, rel_path in pairs(rt.bin) do
        local abs_src = path.join(art_path, rel_path)
        if fs.is_file(abs_src) then
          -- Preserve .exe on Windows runtime payloads; launchers discover the
          -- actual executable name instead of assuming POSIX bin names.
          add_file({ src = abs_src, dest = "bin/" .. path.basename(rel_path), kind = "package", executable = true })
        end
      end
    else
      local env_bin_dir = path.join(meta.root, ".moonstone/env/bin")
      -- Bundle only the declared interpreter: an env can also project other
      -- runtimes for its tools (e.g. lua 5.4 beside luajit), and the launcher
      -- prefers bin/lua, so bundling it would run the app on the wrong runtime.
      local runtime_names = { "lua", "luajit", "lua.exe", "luajit.exe" }
      if interpreter == "lua" or interpreter == "luajit" then
        runtime_names = { interpreter, interpreter .. ".exe" }
      end
      for _, rt_name in ipairs(runtime_names) do
        local bfile = path.join(env_bin_dir, rt_name)
        local target = fs.readlink(bfile)
        if target and target ~= bfile and fs.is_file(target) then
          add_file({ src = target, dest = "bin/" .. rt_name, kind = "package", executable = true })
        elseif fs.is_file(bfile) then
          add_file({ src = bfile, dest = "bin/" .. rt_name, kind = "package", executable = true })
        end
      end
    end
  end
  if runnable then
    local launcher_parts = {
      "#!/usr/bin/env sh",
      "set -eu",
      'SELF="$0"',
      'while [ -L "$SELF" ]; do',
      '  SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$SELF")" && pwd)"',
      '  SELF_LINK="$(readlink "$SELF")"',
      '  case "$SELF_LINK" in /*) SELF="$SELF_LINK" ;; *) SELF="$SELF_DIR/$SELF_LINK" ;; esac',
      'done',
      'ROOT="$(CDPATH= cd -- "$(dirname -- "$SELF")/.." && pwd)"',
      'LIBEXEC="$ROOT/' .. libexec_root .. '"',
      'if [ -x "$ROOT/bin/lua" ]; then',
      '  LUA_BIN="$ROOT/bin/lua"',
      'elif [ -x "$ROOT/bin/luajit" ]; then',
      '  LUA_BIN="$ROOT/bin/luajit"',
      "else",
      '  LUA_BIN="${BALLAD_LUA:-' .. interpreter .. '}"',
      "fi",
      'export LUA_PATH="' .. lua_path_prefixes(lua_paths) .. ';${LUA_PATH:-};;"',
      'export LUA_CPATH="$LIBEXEC/lib/?.so;$LIBEXEC/lib/?.dylib;$LIBEXEC/lib/?.dll;${LUA_CPATH:-};;"',
    }
    for _, name in ipairs(native_owners) do
      table.insert(launcher_parts, 'export ' .. name .. '="$LIBEXEC/lib/native"')
    end
    for _, line in ipairs(LUA_PATH_VERSION_PROPAGATION) do table.insert(launcher_parts, line) end
    table.insert(launcher_parts, 'exec "$LUA_BIN" "$LIBEXEC/' .. entry .. '" "$@"')
    local launcher = table.concat(launcher_parts, "\n") .. "\n"
    add_file({ dest = "bin/" .. bin_name, content = launcher, kind = "generated", executable = true })
    add_file({
      dest = "bin/" .. bin_name .. ".cmd",
      content = launchers.windows_libexec({
        libexec_root = libexec_root,
        interpreter = interpreter,
        entry = entry,
      lua_paths = lua_paths,
        package_roots = native_owners,
      }),
      kind = "generated",
    })
  end
  local assets = graph.AssetSet.new()
  for _, task in ipairs(files) do
    local asset = ctx.graph:add_asset({
      kind = task.kind,
      source_path = task.src,
      virtual_path = task.dest,
      content = task.content,
      generated = task.kind == "generated",
      metadata = {
        executable = task.executable == true,
      },
    })
    assets:add(asset)
  end
  assets:add(ctx.graph:add_asset({
    kind = "files",
    virtual_path = layout_name .. "-root",
    metadata = {
      layout = layout_name,
      libexec_root = libexec_root,
      bin_name = runnable and bin_name or nil,
      entry = entry,
      kind = "bin",
      dependencies = meta.dependencies,
    },
  }))
  assets:add(inputs[1].assets[1])
  return assets
end

local function build_tool_exec_layout(ctx, inputs, opts)
  opts = opts or {}
  local tool_asset = nil
  for _, asset in ipairs(inputs[1].assets or {}) do
    if asset.kind == "tool" and asset.metadata and asset.metadata.kind == "moonstone_tool" then
      tool_asset = asset
      break
    end
  end
  if not tool_asset then ctx.fail("layout.exec requires a moonstone.tool node") end

  local tool = tool_asset.metadata
  local name = opts.name or tool.name
  local bin_name = opts.bin or name
  local libexec_root = "libexec/" .. name
  local tool_entry = "bin/" .. tool.name
  local assets = graph.AssetSet.new()
  local destinations = {}
  for _, asset in ipairs(inputs[1].assets) do
    if asset.kind == "tool_source" and asset.source_path and asset.virtual_path then
      local candidate = path.basename(asset.virtual_path)
      if asset.virtual_path:sub(1, 4) == "bin/" and (candidate == tool.name or candidate:lower() == (tool.name .. ".exe"):lower()) then
        tool_entry = asset.virtual_path
      end
      local destination = libexec_root .. "/" .. asset.virtual_path
      if not destinations[destination] then
        destinations[destination] = true
        assets:add(ctx.graph:add_asset({
          kind = "package",
          source_path = asset.source_path,
          virtual_path = destination,
          metadata = { executable = asset.metadata and asset.metadata.executable == true },
        }))
      end
    end
  end

  local runtime_name = tool.runtime and tool.runtime.name or "lua"
  local launcher_parts = {
    "#!/usr/bin/env sh",
    "set -eu",
    'SELF="$0"',
    'while [ -L "$SELF" ]; do',
    '  SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$SELF")" && pwd)"',
    '  SELF_LINK="$(readlink "$SELF")"',
    '  case "$SELF_LINK" in /*) SELF="$SELF_LINK" ;; *) SELF="$SELF_DIR/$SELF_LINK" ;; esac',
    'done',
    'ROOT="$(CDPATH= cd -- "$(dirname -- "$SELF")/.." && pwd)"',
    'LIBEXEC="$ROOT/' .. libexec_root .. '"',
    'if [ -x "$ROOT/bin/lua" ]; then',
    '  LUA_BIN="$ROOT/bin/lua"',
    'elif [ -x "$ROOT/bin/luajit" ]; then',
    '  LUA_BIN="$ROOT/bin/luajit"',
    "else",
    '  LUA_BIN="${BALLAD_LUA:-' .. runtime_name .. '}"',
    "fi",
    'export PATH="$LIBEXEC/bin:${PATH:-}"',
    'export LUA_PATH="$LIBEXEC/lua/?.lua;$LIBEXEC/lua/?/init.lua;${LUA_PATH:-};;"',
    'export LUA_CPATH="$LIBEXEC/lib/?.so;$LIBEXEC/lib/?.dylib;$LIBEXEC/lib/?.dll;${LUA_CPATH:-};;"',
  }
  for _, line in ipairs(LUA_PATH_VERSION_PROPAGATION) do table.insert(launcher_parts, line) end
  table.insert(launcher_parts, 'exec "$LUA_BIN" "$LIBEXEC/' .. tool_entry .. '" "$@"')
  local launcher = table.concat(launcher_parts, "\n") .. "\n"
  assets:add(ctx.graph:add_asset({
    kind = "generated",
    virtual_path = "bin/" .. bin_name,
    content = launcher,
    generated = true,
    metadata = { executable = true },
  }))
  assets:add(ctx.graph:add_asset({
    kind = "generated",
    virtual_path = "bin/" .. bin_name .. ".cmd",
    content = launchers.windows_libexec({
      libexec_root = libexec_root,
      interpreter = runtime_name,
      entry = tool_entry,
      lua_paths = { "lua" },
      path_prepend = true,
      direct = tool_entry:lower():match("%.exe$") ~= nil,
    }),
    generated = true,
  }))
  assets:add(ctx.graph:add_asset({
    kind = "files",
    virtual_path = "tool-exec-root",
    metadata = { layout = "tool_exec", name = name, bin_name = bin_name, entry = tool_entry },
  }))
  assets:add(tool_asset)
  return assets
end

return {
  name = "ballad.plugins.layout",
  version = "0.1.0",
  methods = {
    libexec = {
      inputs = { "asset_set" },
      outputs = { "asset_set" },
      cacheable = false,
      parallel_safe = true,
    },
    exec = {
      inputs = { "asset_set" },
      outputs = { "asset_set" },
      cacheable = false,
      parallel_safe = true,
    },
    flat = {
      inputs = { "asset_set" },
      outputs = { "asset_set" },
      cacheable = false,
      parallel_safe = true,
    },
    love = {
      inputs = { "asset_set" },
      outputs = { "asset_set" },
      cacheable = false,
      parallel_safe = true,
    },
    directory = {
      inputs = { "asset_set" },
      outputs = { "asset_set" },
      inputs_from_entries = true,
      cacheable = true,
      parallel_safe = true,
    },
  },

  ---@param ctx PluginCtx
  ---@param inputs AssetSet[]
  ---@param opts table
  ---@return AssetSet
  libexec = function(ctx, inputs, opts)
    return build_libexec_layout(ctx, inputs, opts, "libexec", "libexec")
  end,

  ---@param ctx PluginCtx
  ---@param inputs AssetSet[]
  ---@param opts table
  ---@return AssetSet
  exec = function(ctx, inputs, opts)
    opts = opts or {}
    if opts.runnable == nil then opts.runnable = true end
    for _, asset in ipairs(inputs[1].assets or {}) do
      if asset.kind == "tool" and asset.metadata and asset.metadata.kind == "moonstone_tool" then
        return build_tool_exec_layout(ctx, inputs, opts)
      end
    end
    return build_libexec_layout(ctx, inputs, opts, "exec", "exec")
  end,

  ---Compose explicitly selected products into a directory-shaped layout.
  ---@param ctx PluginCtx
  ---@param inputs AssetSet[]
  ---@param opts table
  ---@return AssetSet
  directory = function(ctx, inputs, opts)
    return compose_directory(ctx, inputs, opts)
  end,

  ---@param ctx PluginCtx
  ---@param inputs AssetSet[]
  ---@param opts table
  ---@return AssetSet
  flat = function(ctx, inputs, opts)
    local project_asset = inputs[1].assets[1]
    if not project_asset or project_asset.kind ~= "project" then
      ctx.fail("layout.flat requires a moonstone.project node as input")
    end
    local meta = project_asset.metadata
    local should_export = export_filter(meta)

    local entry = opts.entry or "src/main.lua"
    local name = opts.name or meta.manifest and meta.manifest.package and meta.manifest.package.name or "app"
    local package_kind = opts.kind or (meta.manifest and meta.manifest.package and meta.manifest.package.kind) or "script"
    local bin_name = opts.bin or "run"
    local interpreter = opts.interpreter or "lua"
    local runnable = opts.runnable
    if runnable == nil then
      runnable = package_kind == "script" or package_kind == "bin" or opts.bin ~= nil
    end
    local assets = graph.AssetSet.new()

    -- Project files at root-relative virtual paths
    for _, source in ipairs(fs.list_files(meta.root)) do
      local relative = path.relative(source, meta.root)
      if not is_default_excluded(relative) and matches_any(relative, opts.include)
        and not (opts.exclude and matches_any(relative, opts.exclude)) then
        local asset = ctx.graph:add_asset({
          kind = "project",
          source_path = source,
          virtual_path = relative,
        })
        assets:add(asset)
      end
    end

    -- Lua modules mapped to lua/
    local module_root = path.join(meta.root, ".moonstone/env/share/lua", path.abi_directory(meta.abi))
    if fs.is_dir(module_root) then
      for _, module_path in ipairs(fs.list_files(module_root)) do
        if fs.is_lua(module_path) then
          local relative = path.relative(module_path, module_root)
          local source = fs.readlink(module_path)
          if should_export(relative, source) then
            local asset = ctx.graph:add_asset({
              kind = "package",
              source_path = source,
              virtual_path = "lua/" .. relative,
            })
            assets:add(asset)
          end
        end
      end
    end

    -- C modules mapped to lib/
    local lib_module_root = path.join(meta.root, ".moonstone/env/lib/lua", path.abi_directory(meta.abi))
    if fs.is_dir(lib_module_root) then
      for _, module_path in ipairs(fs.list_files(lib_module_root)) do
        if fs.is_binary_module(module_path) then
          local relative = path.relative(module_path, lib_module_root)
          local source = fs.readlink(module_path)
          if should_export(relative, source) then
            local asset = ctx.graph:add_asset({
              kind = "package",
              source_path = source,
              virtual_path = "lib/" .. relative,
            })
            assets:add(asset)
          end
        end
      end
    end

    if runnable then
      local launcher_parts = {
        "#!/usr/bin/env sh",
        "set -eu",
        'ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"',
        'if [ -x "$ROOT/bin/lua" ]; then',
        '  LUA_BIN="$ROOT/bin/lua"',
        'elif [ -x "$ROOT/bin/luajit" ]; then',
        '  LUA_BIN="$ROOT/bin/luajit"',
        "else",
        '  LUA_BIN="${BALLAD_LUA:-' .. interpreter .. '}"',
        "fi",
        'export LUA_PATH="$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;$ROOT/src/?.lua;$ROOT/src/?/init.lua;${LUA_PATH:-};;"',
        'export LUA_CPATH="$ROOT/lib/?.so;$ROOT/lib/?.dylib;$ROOT/lib/?.dll;$ROOT/lib/?/?.so;$ROOT/lib/?/?.dylib;$ROOT/lib/?/?.dll;${LUA_CPATH:-};;"',
      }
      for _, line in ipairs(LUA_PATH_VERSION_PROPAGATION) do table.insert(launcher_parts, line) end
      table.insert(launcher_parts, 'exec "$LUA_BIN" "$ROOT/' .. entry .. '" "$@"')
      local launcher = table.concat(launcher_parts, "\n") .. "\n"
      assets:add(ctx.graph:add_asset({
        kind = "generated",
        virtual_path = bin_name,
        content = launcher,
        generated = true,
        metadata = { executable = true },
      }))
      assets:add(ctx.graph:add_asset({
        kind = "generated",
        virtual_path = bin_name .. ".cmd",
        content = launchers.windows_flat({
          interpreter = interpreter,
          entry = entry,
        }),
        generated = true,
      }))
    end

    assets:add(ctx.graph:add_asset({
      kind = "files",
      virtual_path = "flat-root",
      metadata = {
        layout = "flat",
        entry = entry,
        name = name,
        bin_name = runnable and bin_name or nil,
        kind = package_kind,
        dependencies = meta.dependencies,
      },
    }))
    -- Preserve the original project asset so downstream nodes can access project metadata
    assets:add(inputs[1].assets[1])
    return assets
  end,
}
