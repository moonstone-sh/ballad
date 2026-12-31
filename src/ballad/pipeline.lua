---@meta

local pipeline = {}
local graph_mod = require("ballad.graph")
local plugin_host = require("ballad.plugin_host")
local conventions = require("ballad.conventions")
local control_mod = require("ballad.control")
local diagnostic = require("ballad.diagnostic")
local plugin_fs = require("ballad.plugin_fs")

--- Append one NDJSON event to a run's events.ndjson, creating the run
--- directory if needed. Single point of truth for the event log's on-disk
--- shape so every call site (native tasks, cache-skip nodes, ordinary
--- pipeline nodes) writes the same `type`/`kind`/`id`/`timestamp` fields
--- consistently instead of five slightly different inline copies.
---@param run_id string
---@param event table event fields; `timestamp` is filled in if omitted
---@return boolean ok
---@return string? err
local function write_event(run_id, event)
  local fs = require("ballad.fs")
  local path = require("ballad.path")
  local dkjson = require("dkjson")
  local event_dir = ".ballad/runs/" .. run_id
  local events_file = path.join(event_dir, "events.ndjson")
  if not fs.is_dir(event_dir) then
    fs.mkdir(event_dir)
  end
  event.timestamp = event.timestamp or os.date("!%Y-%m-%dT%H:%M:%SZ")
  local f = io.open(events_file, "a")
  if not f then
    return false, "could not open events log for append: " .. events_file
  end
  local ok, encoded_or_err = pcall(dkjson.encode, event)
  if not ok then
    f:close()
    return false, "could not encode event: " .. tostring(encoded_or_err)
  end
  f:write(encoded_or_err .. "\n")
  f:close()
  return true
end

---@class NodeHandle
---@field _id? string
---@field _graph? Graph
---@field [string] any eagerly-read metadata from _prepare hooks
local NodeHandle = {}
NodeHandle.__index = NodeHandle

function NodeHandle.new(id, graph, extra_meta, context)
  local self = setmetatable({ _id = id, _graph = graph, _context = context }, NodeHandle)
  if extra_meta then
    for k, v in pairs(extra_meta) do
      self[k] = v
    end
  end
  if self._child_export then
    self.product = function(first, second)
      return self:_select_child_product(second or first)
    end
  end
  return self
end

function NodeHandle:id()
  return self._id
end

function NodeHandle:metadata()
  local node = self._graph.nodes[self._id]
  return node and node.metadata or nil
end

function NodeHandle:_select_child_product(name)
  local child = self._child_export
  if not child then error("product selection is only available on moonstone.child nodes") end
  if type(name) ~= "string" or not name:match("^[a-z][a-z0-9_-]*$") then
    error("child product names must match ^[a-z][a-z0-9_-]*$")
  end
  local node = self._graph:add_node({
    plugin = "ballad.core.transform",
    method = "orbit_product",
    role = "transform",
    label = "child product " .. child.name .. ":" .. name,
    inputs = { self._id },
    options = { orbit = child.name, product = name },
    effects = {},
    cacheable = false,
    parallel_safe = true,
  })
  if self._context then self._context:_attach_controls(node) end
  return NodeHandle.new(node.id, self._graph, {
    orbit_product = { orbit = child.name, name = name },
  }, self._context)
end

function NodeHandle:product(name)
  return self:_select_child_product(name)
end

local function require_selected_child(handle, consumer)
  if handle._child_export then
    error(
      consumer .. " cannot consume an unselected moonstone.child export; " ..
      "select a named child product first, for example child.product(\"release\")"
    )
  end
end

---@class ChildReference
---@field directory string
---@field _proxy PluginProxy
---@field name string
local ChildReference = {}
ChildReference.__index = ChildReference

---@class ChildPartitureReference
---@field _child ChildReference
---@field path string
local ChildPartitureReference = {}
ChildPartitureReference.__index = ChildPartitureReference

local function validate_child_partiture_path(value)
  if type(value) ~= "string" or value == "" then
    error("child.partiture requires a non-empty child-relative path")
  end
  value = value:gsub("\\", "/")
  if value:sub(1, 1) == "/" or value:match("^%a:") or ("/" .. value .. "/"):find("/%.%.?/") then
    error("child.partiture paths must stay within the child project")
  end
  return value
end

function ChildReference.new(proxy, directory, opts)
  if type(directory) ~= "string" or directory == "" then error("moonstone.child requires a relative project directory") end
  if opts ~= nil and type(opts) ~= "table" then error("moonstone.child expects an options table") end
  local name = (opts and opts.name) or require("ballad.path").basename(directory)
  return setmetatable({ _proxy = proxy, name = name, directory = directory }, ChildReference)
end

function ChildReference:partiture(partiture_path)
  return setmetatable({ _child = self, path = validate_child_partiture_path(partiture_path) }, ChildPartitureReference)
end

function ChildPartitureReference:run(opts)
  opts = opts or {}
  if type(opts) ~= "table" then error("child.partiture(...):run expects an options table") end
  if opts.args ~= nil then
    if type(opts.args) ~= "table" then error("child partiture args must be an array of strings") end
    for _, value in ipairs(opts.args) do
      if type(value) ~= "string" then error("child partiture args must be strings") end
    end
  end
  local invocation = {}
  for key, value in pairs(opts) do invocation[key] = value end
  invocation.directory = self._child.directory
  invocation.name = self._child.name
  invocation.partiture = self.path
  return self._child._proxy.child(invocation)
end

---@class PluginProxy
---@field _name? string
---@field _graph? Graph
---@field _host? Host
---@field _ctx? PipelineContext
---@field [string] fun(...): NodeHandle
local PluginProxy = {}
PluginProxy.__index = PluginProxy

function PluginProxy.new(name, graph, host, pipeline_ctx, contract)
  local self = setmetatable({ _name = name, _graph = graph, _host = host, _ctx = pipeline_ctx }, PluginProxy)
  contract = contract or host:contract(name)
  if not contract then
    error("Plugin '" .. name .. "' has no contract")
  end
  if name == "moonstone" or name == "ballad.plugins.moonstone" then
    self.orbit = function()
      error('moonstone.orbit was removed. Use moonstone.child("apps/api", { name = "api" }):partiture("partiture.lua"):run()')
    end
  end
  for method_name, method_contract in pairs(contract.methods or {}) do
    self[method_name] = function(...)
      local args = {...}
      if args[1] == self then
        table.remove(args, 1)
      end
      if (name == "moonstone" or name == "ballad.plugins.moonstone") and method_name == "child" and type(args[1]) ~= "table" then
        return ChildReference.new(self, args[1], args[2])
      end
      local inputs = {}
      local options = {}
      if method_contract.inputs_from_entries then
        if #args ~= 1 or type(args[1]) ~= "table" then
          error(name .. "." .. method_name .. " expects an array of { from = node, to = path } entries")
        end
        options.entries = {}
        for index, entry in ipairs(args[1]) do
          if type(entry) ~= "table" or getmetatable(entry.from) ~= NodeHandle then
            error(name .. "." .. method_name .. " entry " .. index .. " requires a node handle in .from")
          end
          require_selected_child(entry.from, name .. "." .. method_name)
          table.insert(inputs, entry.from._id)
          options.entries[index] = { to = entry.to }
        end
      elseif #args >= 2 then
        local first = table.remove(args, 1)
        if type(first) == "table" and getmetatable(first) == NodeHandle then
          require_selected_child(first, name .. "." .. method_name)
          table.insert(inputs, first._id)
          if type(args[1]) == "table" then
            options = args[1]
          end
        elseif type(first) == "string" then
          options[1] = first
          if type(args[1]) == "table" then
            for k, v in pairs(args[1]) do
              options[k] = v
            end
          end
        else
          table.insert(inputs, first)
          if type(args[1]) == "table" then
            options = args[1]
          end
        end
      elseif #args == 1 then
        local first = args[1]
        if type(first) == "table" and getmetatable(first) == NodeHandle then
          require_selected_child(first, name .. "." .. method_name)
          table.insert(inputs, first._id)
        elseif type(first) == "string" then
          options[1] = first
        elseif type(first) == "table" then
          options = first
        end
      end
      local node_options = {}
      for key, value in pairs(options) do
        if key ~= "depends_on" then node_options[key] = value end
      end
      local watcher_watch_ids = {}
      if name == "ballad.plugins.watcher" and method_name == "watch" then
        node_options.reactions = {}
        for index, reaction in ipairs(options.reactions or {}) do
          local reaction_options = {}
          for key, value in pairs(reaction) do reaction_options[key] = value end
          reaction_options.watch = {}
          for _, target in ipairs(reaction.watch or {}) do
            if getmetatable(target) ~= NodeHandle then
              error("watcher reaction watch entries must be pipeline node handles")
            end
            table.insert(reaction_options.watch, target._id)
            table.insert(watcher_watch_ids, target._id)
          end
          node_options.reactions[index] = reaction_options
        end
        if options.initial then
          local initial_options = {}
          for key, value in pairs(options.initial) do initial_options[key] = value end
          node_options.initial = initial_options
        end
      end
      local node_cacheable = method_contract.cacheable
      if options.cacheable ~= nil and method_contract.cache_scope ~= "native" then
        node_cacheable = options.cacheable
      end
      local node = graph:add_node({
        plugin = name,
        method = method_name,
        role = method_contract.role or "transform",
        label = method_contract.label,
        inputs = inputs,
        options = node_options,
        effects = method_contract.effects or {},
        progress_weight = method_contract.progress_weight,
        cacheable = node_cacheable,
        parallel_safe = method_contract.parallel_safe,
        enabled = options.enabled,
      })
      pipeline_ctx:_attach_controls(node)
      local dependencies = options.depends_on
      if dependencies then
        local handles = getmetatable(dependencies) == NodeHandle and { dependencies } or dependencies
        if type(handles) ~= "table" then
          error("depends_on must be a pipeline node handle or an array of node handles")
        end
        for _, handle in ipairs(handles) do
          if getmetatable(handle) ~= NodeHandle then
            error("depends_on entries must be pipeline node handles")
          end
          table.insert(node.inputs, handle._id)
          graph.edges[handle._id] = graph.edges[handle._id] or {}
          table.insert(graph.edges[handle._id], node.id)
        end
      end
      if name == "ballad.plugins.watcher" and method_name == "watch" then
        for _, input_id in ipairs(watcher_watch_ids) do
          local present = false
          for _, existing_id in ipairs(node.inputs) do
            if existing_id == input_id then present = true; break end
          end
          if not present then
            table.insert(node.inputs, input_id)
            graph.edges[input_id] = graph.edges[input_id] or {}
            table.insert(graph.edges[input_id], node.id)
          end
        end
      end
      local extra_meta = nil
      local prepare_fn = contract[method_name .. "_prepare"]
      if prepare_fn then
        local ok, meta = pcall(prepare_fn, options)
        if ok then
          extra_meta = meta
        else
          if diagnostic.is(meta) then error(meta, 0) end
          error("Plugin '" .. name .. "' " .. method_name .. "_prepare failed: " .. tostring(meta))
        end
      end
      return NodeHandle.new(node.id, graph, extra_meta, pipeline_ctx)
    end
  end
  if name == "moonstone" or name == "ballad.plugins.moonstone" then
    self.registry = {
      package = function(...)
        return self:registry_package(...)
      end,
      source_package = function(project, opts)
        opts = opts or {}
        if opts.materialize == nil or opts.collect ~= nil or opts.include_add ~= nil then
          opts = conventions.source_package(project, opts)
        end
        return self:registry_source_package(project, opts)
      end,
      helper = function(...)
        return self:registry_helper(...)
      end,
      native_package = function(...)
        return self:registry_native_package(...)
      end,
      -- release({ node_a, node_b, ... }, opts): one descriptor, every artifact.
      release = function(parts, opts)
        if type(parts) ~= "table" or #parts == 0 then
          error("moonstone.registry.release expects a non-empty array of registry package nodes")
        end
        local release_opts = {}
        for key, value in pairs(opts or {}) do release_opts[key] = value end
        local rest = {}
        for index = 2, #parts do rest[#rest + 1] = parts[index] end
        if #rest > 0 then release_opts.depends_on = rest end
        return self:registry_release(parts[1], release_opts)
      end,
      runtime = function(...)
        return self:registry_runtime(...)
      end,
      external = function(...)
        return self:registry_external(...)
      end,
    }
  end
  return self
end

---@class PipelineContext
---@field _graph Graph
---@field _host Host
---@field _plugins table<string, PluginProxy>
---@field _metadata table<string, any>
---@field _warnings string[]
---@field _assets table<string, Asset>
local PipelineContext = {}
PipelineContext.__index = PipelineContext

local run_sequence = 0

local function next_run_id()
  run_sequence = run_sequence + 1
  return os.date("%Y%m%d-%H%M%S") .. "-" .. string.format("%03d", run_sequence)
end

local function native_assets_from_cache(graph, entry)
  local assets = graph_mod.AssetSet.new()
  for _, asset_info in ipairs(entry.assets or {}) do
    assets:add(graph:add_asset({
      kind = asset_info.kind,
      source_path = asset_info.source_path,
      virtual_path = asset_info.virtual_path,
      output_path = asset_info.output_path,
      content = asset_info.content,
      generated = asset_info.generated,
      metadata = asset_info.metadata,
    }))
  end
  return assets
end

local function path_lists_overlap(left, right)
  for _, a in ipairs(left or {}) do
    for _, b in ipairs(right or {}) do
      if a == b then return true end
    end
  end
  return false
end

function PipelineContext.new(graph, host, jobs, invocation_args)
  local args = {}
  for index, value in ipairs(invocation_args or {}) do args[index] = value end
  local self = setmetatable({
    _graph = graph,
    _host = host,
    _plugins = {},
    _metadata = {},
    _warnings = {},
    _assets = {},
    _run_id = next_run_id(),
    _jobs = jobs or 1,
    _pending_tasks = {},
    _control_stack = {},
    _control_names = {},
  }, PipelineContext)
  self.invocation = { args = args }
  graph.metadata.invocation = { args = args }
  graph.metadata.controls = {}
  self.source = {}
  self.sink = {}
  self.task = {}
  self.control = {}
  self.source.directory = function(dir_path, opts)
    return self:_core_node("ballad.core.source", "directory", {}, opts or { path = dir_path }, function(o) o.path = o.path or dir_path end)
  end
  self.source.files = function(patterns, opts)
    opts = opts or {}
    opts.patterns = patterns
    return self:_core_node("ballad.core.source", "files", {}, opts)
  end
  self.source.stdin = function(opts)
    return self:_core_node("ballad.core.source", "stdin", {}, opts or {})
  end
  self.sink.directory = function(input, opts)
    return self:_core_node("ballad.core.sink", "directory", { input }, opts or {})
  end
  self.sink.stdout = function(input, opts)
    return self:_core_node("ballad.core.sink", "stdout", { input }, opts or {})
  end
  self.sink.file_graph = function(input, opts)
    return self:_core_node("ballad.core.sink", "file_graph", { input }, opts or {})
  end
  self.sink.artifact = function(input, opts)
    return self:_core_node("ballad.core.sink", "artifact", { input }, opts or {})
  end
  ---Terminal sink for tasks that do not produce output directories or artifacts.
  ---Accepts 0, 1, or 2 arguments: p.sink.none(), p.sink.none(input), p.sink.none(opts), or p.sink.none(input, opts).
  ---@param input? NodeHandle|table optional pipeline node handle or options table
  ---@param opts? table optional sink options
  ---@return NodeHandle
  self.sink.none = function(input, opts)
    if type(input) == "table" and getmetatable(input) ~= NodeHandle then
      opts = input
      input = nil
    end
    local inputs = input and { input } or {}
    return self:_core_node("ballad.core.sink", "none", inputs, opts or {})
  end
  ---Declare reusable native work. Call p.task.run(action) in a finite pipeline,
  ---or pass it to watcher.watch({ reactions = { { run = action } } }).
  self.task.native = function(opts)
    return require("ballad.native_action").new(opts)
  end
  self.task.run = function(action, opts)
    local native_action = require("ballad.native_action")
    if not native_action.is_action(action) then error("task.run expects a task.native action") end
    opts = opts or {}
    local handle = self:_core_node("ballad.core.action", "native", {}, {
      action = action:to_table(),
      label = opts.label or action.opts.description or action.opts.id,
    })
    if opts.depends_on then
      local dependencies = getmetatable(opts.depends_on) == NodeHandle and { opts.depends_on } or opts.depends_on
      if type(dependencies) ~= "table" then error("task.run depends_on must be a node handle or array") end
      local node = self._graph.nodes[handle._id]
      for _, dependency in ipairs(dependencies) do
        if getmetatable(dependency) ~= NodeHandle then error("task.run depends_on entries must be node handles") end
        table.insert(node.inputs, dependency._id)
        self._graph.edges[dependency._id] = self._graph.edges[dependency._id] or {}
        table.insert(self._graph.edges[dependency._id], node.id)
      end
    end
    return handle
  end
  self.control.value = function(name, value, opts)
    return self:_control_value(name, value, opts)
  end
  self.control.all = function(...)
    return self:_control_combine("all", { ... })
  end
  self.control.any = function(...)
    return self:_control_combine("any", { ... })
  end
  self.control.not_ = function(predicate, opts)
    return self:_control_combine("not", { predicate }, opts)
  end
  self.control.when = function(predicate, callback)
    return self:_control_branch(predicate, callback, "when")
  end
  self.control.unless = function(predicate, callback)
    if not control_mod.is_predicate(predicate) or control_mod.context(predicate) ~= self then
      error("control.unless expects a predicate created by this pipeline")
    end
    local inverse = self:_control_combine("not", { predicate })
    return self:_control_branch(inverse, callback, "unless")
  end
  self.control.require = function(name, predicate, spec)
    return self:_control_requirement(name, predicate, spec)
  end
  return self
end

local function require_control_predicate(context, value, subject)
  if not control_mod.is_predicate(value) or control_mod.context(value) ~= context then
    error(subject .. " expects a predicate created by this pipeline")
  end
  return value
end

function PipelineContext:_claim_control_name(name, kind)
  if type(name) ~= "string" or name == "" then error(kind .. " requires a non-empty name") end
  local previous = self._control_names[name]
  if previous then
    error("control name `" .. name .. "` is already used by " .. previous
      .. "; values, named predicates, and requirements share one namespace")
  end
  self._control_names[name] = kind
end

function PipelineContext:_record_control(node, entry)
  entry.id = node.id
  self._graph.metadata.controls[#self._graph.metadata.controls + 1] = entry
end

function PipelineContext:_control_value(name, value, opts)
  opts = opts or {}
  if type(opts) ~= "table" then error("control.value options must be a table") end
  self:_claim_control_name(name, "control.value")
  control_mod.validate_serializable(value, "control value " .. name)
  value = control_mod.copy_serializable(value)
  local source = opts.source or "explicit"
  if source ~= "explicit" and source ~= "invocation" and source ~= "project" and source ~= "requirement" then
    error("control value " .. name .. " has unsupported source " .. tostring(source))
  end
  local node = self._graph:add_node({
    plugin = "ballad.core.control",
    method = "value",
    role = "control",
    label = name,
    options = { name = name, value = value, source = source },
    cacheable = false,
    parallel_safe = true,
  })
  self:_record_control(node, { kind = "value", name = name, value = value, source = source })
  return control_mod.new_value(self, {
    node_id = node.id, name = name, value = value, source = source,
    identity = { kind = "value", name = name, value = value, source = source },
  })
end

function PipelineContext:_control_predicate(operator, operands, detail, opts)
  opts = opts or {}
  if type(opts) ~= "table" then error("control predicate options must be a table") end
  if detail.expected ~= nil then detail.expected = control_mod.copy_serializable(detail.expected) end
  local ids = {}
  local names = {}
  local operand_identities = {}
  for index, operand in ipairs(operands or {}) do
    if not control_mod.is_value(operand) and not control_mod.is_predicate(operand) then
      error("control " .. operator .. " operand " .. tostring(index) .. " is not a control value or predicate")
    end
    if control_mod.context(operand) ~= self then error("control predicates cannot combine different pipelines") end
    ids[#ids + 1] = control_mod.node_id(operand)
    names[#names + 1] = control_mod.name(operand) or control_mod.expression(operand) or control_mod.node_id(operand)
    operand_identities[#operand_identities + 1] = control_mod.identity(operand)
  end
  local expression = opts.expression
  if not expression then
    if operator == "eq" then
      expression = tostring(names[1]) .. " == " .. control_mod.describe(detail.expected)
    elseif operator == "one_of" then
      expression = tostring(names[1]) .. " in declared values"
    elseif operator == "present" then
      expression = tostring(names[1]) .. " is present"
    elseif operator == "not" then
      expression = "not (" .. tostring(names[1]) .. ")"
    else
      expression = operator .. "(" .. table.concat(names, ", ") .. ")"
    end
  end
  local name = opts.name
  if name ~= nil then self:_claim_control_name(name, "control predicate") end
  local label = name or expression
  local options = {
    name = name,
    operator = operator,
    expression = expression,
    expected = detail.expected,
    result = detail.result == true,
    operands = operand_identities,
  }
  local node = self._graph:add_node({
    plugin = "ballad.core.control",
    method = "predicate",
    role = "control",
    label = label,
    controls = ids,
    control_conditions = { options },
    options = options,
    cacheable = false,
    parallel_safe = true,
  })
  self:_record_control(node, {
    kind = "predicate", name = name, label = label, operator = operator,
    expression = expression, expected = detail.expected, result = detail.result == true,
    operands = operand_identities,
  })
  return control_mod.new_predicate(self, {
    node_id = node.id, name = name, value = detail.result == true, expression = expression,
    identity = options,
  })
end

function PipelineContext:_control_combine(operator, operands, opts)
  if opts ~= nil and type(opts) ~= "table" then error("control." .. operator .. " options must be a table") end
  if operator == "not" and #operands ~= 1 then error("control.not_ expects one predicate") end
  if operator ~= "not" and #operands == 0 then error("control." .. operator .. " expects at least one predicate") end
  local result = operator == "all"
  if operator == "any" then result = false end
  for index, operand in ipairs(operands) do
    operand = require_control_predicate(self, operand, "control." .. operator .. " operand " .. tostring(index))
    local operand_result = control_mod.result(operand)
    if operator == "all" then result = result and operand_result
    elseif operator == "any" then result = result or operand_result
    else result = not operand_result end
  end
  return self:_control_predicate(operator, operands, { result = result }, opts)
end

function PipelineContext:_control_branch(predicate, callback, kind)
  predicate = require_control_predicate(self, predicate, "control." .. kind)
  if type(callback) ~= "function" then error("control." .. kind .. " expects a callback") end
  self._control_stack[#self._control_stack + 1] = predicate
  local ok, result = pcall(callback, self)
  self._control_stack[#self._control_stack] = nil
  if not ok then error(result, 0) end
  return result
end

function PipelineContext:_control_requirement(name, predicate, spec)
  predicate = require_control_predicate(self, predicate, "control.require")
  self:_claim_control_name(name, "control.require")
  local diag = diagnostic.new(spec or { message = "Requirement " .. name .. " was not satisfied" })
  local options = {
    name = name,
    passed = control_mod.result(predicate),
    diagnostic = {
      code = diag.code, subject = diag.subject, message = diag.message,
      expected = diag.expected, actual = diag.actual, hint = diag.hint,
    },
  }
  control_mod.validate_serializable(options.diagnostic, "requirement diagnostic " .. name)
  options.diagnostic = control_mod.copy_serializable(options.diagnostic)
  local node = self._graph:add_node({
    plugin = "ballad.core.control",
    method = "requirement",
    role = "control",
    label = name,
    controls = { control_mod.node_id(predicate) },
    control_conditions = { control_mod.identity(predicate) },
    options = options,
    cacheable = false,
    parallel_safe = true,
  })
  self:_attach_controls(node)
  self:_record_control(node, {
    kind = "requirement", name = name, passed = control_mod.result(predicate),
    diagnostic = options.diagnostic,
  })
  return NodeHandle.new(node.id, self._graph, { passed = control_mod.result(predicate), name = name }, self)
end

function PipelineContext:_attach_controls(node)
  for _, predicate in ipairs(self._control_stack or {}) do
    local present = false
    for _, control_id in ipairs(node.controls) do
      if control_id == control_mod.node_id(predicate) then present = true; break end
    end
    if not present then
      local predicate_id = control_mod.node_id(predicate)
      node.controls[#node.controls + 1] = predicate_id
      node.control_conditions[#node.control_conditions + 1] = control_mod.identity(predicate)
      self._graph.edges[predicate_id] = self._graph.edges[predicate_id] or {}
      table.insert(self._graph.edges[predicate_id], node.id)
    end
    if not control_mod.result(predicate) then node.enabled = false end
  end
end

function PipelineContext:_core_node(plugin, method, inputs, opts, mutate_opts)
  opts = opts or {}
  if mutate_opts then mutate_opts(opts) end
  if plugin == "ballad.core.sink" and opts.product ~= nil then
    if type(opts.product) ~= "string" or not opts.product:match("^[a-z][a-z0-9_-]*$") then
      error("sink product names must match ^[a-z][a-z0-9_-]*$")
    end
  end
  local input_ids = {}
  for _, inp in ipairs(inputs or {}) do
    if type(inp) == "table" and getmetatable(inp) == NodeHandle then
      require_selected_child(inp, plugin .. "." .. method)
      table.insert(input_ids, inp._id)
    elseif inp ~= nil then
      error(method .. " expects pipeline node handles as inputs")
    end
  end
  local role = plugin == "ballad.core.source" and "source"
    or (plugin == "ballad.core.action" and "transform"
    or (plugin == "ballad.core.control" and "control" or "sink"))
  local node = self._graph:add_node({
    plugin = plugin,
    method = method,
    role = role,
    label = opts.label or method,
    inputs = input_ids,
    options = opts,
    effects = (role == "sink" or plugin == "ballad.core.action") and { "write" } or { "read" },
    progress_weight = opts.progress_weight or 1,
    cacheable = false,
    parallel_safe = method ~= "stdout",
    enabled = opts.enabled,
  })
  self:_attach_controls(node)
  return NodeHandle.new(node.id, self._graph, nil, self)
end

---Import a plugin. Prefer `ballad.plugins.*`; string literal overloads are provided
---for existing partituras such as `p:use("moonstone")`.
---@overload fun(self: PipelineContext, plugin_ref: MoonstonePluginContract): MoonstonePlugin
---@overload fun(self: PipelineContext, plugin_ref: LayoutPluginContract): LayoutPlugin
---@overload fun(self: PipelineContext, plugin_ref: LovePluginContract): LovePlugin
---@overload fun(self: PipelineContext, plugin_ref: RegistryPluginContract): RegistryPlugin
---@overload fun(self: PipelineContext, plugin_ref: NvimPluginContract): NvimPlugin
---@overload fun(self: PipelineContext, plugin_ref: RuntimePluginContract): RuntimePlugin
---@overload fun(self: PipelineContext, plugin_ref: WatcherPluginContract): WatcherPlugin
---@overload fun(self: PipelineContext, plugin_ref: LuaPluginContract): LuaPlugin
---@overload fun(self: PipelineContext, plugin_ref: MoonstoneInputPluginContract): MoonstoneInputPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'moonstone'|'ballad.plugins.moonstone'): MoonstonePlugin
---@overload fun(self: PipelineContext, plugin_ref: 'layout'|'ballad.plugins.layout'): LayoutPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'love'|'ballad.plugins.love'): LovePlugin
---@overload fun(self: PipelineContext, plugin_ref: 'registry'|'ballad.plugins.registry'): RegistryPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'nvim'|'ballad.plugins.nvim'): NvimPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'runtime'|'ballad.plugins.runtime'): RuntimePlugin
---@overload fun(self: PipelineContext, plugin_ref: 'watcher'|'ballad.plugins.watcher'): WatcherPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'lua'|'ballad.plugins.lua'): LuaPlugin
---@overload fun(self: PipelineContext, plugin_ref: 'input.moonstone'|'ballad.plugins.input.moonstone'): MoonstoneInputPlugin
---@param plugin_ref string|PluginContract
---@return PluginProxy
function PipelineContext:use(plugin_ref)
  if plugin_ref == "emit" or plugin_ref == "ballad.plugins.emit" then
    error("emit plugin removed; use p.sink.*")
  end
  if type(plugin_ref) == "table" and plugin_ref.name == "ballad.plugins.emit" then
    error("emit plugin removed; use p.sink.*")
  end
  local plugin_name, contract = self._host:resolve(plugin_ref)
  if not self._plugins[plugin_name] then
    self._plugins[plugin_name] = PluginProxy.new(plugin_name, self._graph, self._host, self, contract)
  end
  return self._plugins[plugin_name]
end

---@param pattern_or_patterns string|string[]
---@return AssetSet
function PipelineContext:files(pattern_or_patterns)
  local patterns = type(pattern_or_patterns) == "table" and pattern_or_patterns or { pattern_or_patterns }
  local fs = require("ballad.fs")
  local assets = graph_mod.AssetSet.new()
  for _, pat in ipairs(patterns) do
    for _, f in ipairs(fs.list_files(".")) do
      if f:match(pat) then
        local asset = self._graph:add_asset({
          kind = "file",
          source_path = f,
          virtual_path = f,
        })
        assets:add(asset)
      end
    end
  end
  return assets
end

---@param path string
---@param opts? table
---@return Asset
function PipelineContext:asset(path, opts)
  opts = opts or {}
  return self._graph:add_asset({
    kind = opts.kind or "file",
    source_path = path,
    virtual_path = opts.virtual_path or path,
    output_path = opts.output_path,
    metadata = opts.metadata,
  })
end

---@param path string
---@param content string
---@param opts? table
---@return Asset
function PipelineContext:generated(path, content, opts)
  opts = opts or {}
  return self._graph:add_asset({
    kind = opts.kind or "generated",
    virtual_path = path,
    output_path = opts.output_path or path,
    content = content,
    generated = true,
    metadata = opts.metadata,
  })
end

function PipelineContext:node(plugin, method, inputs, opts)
  opts = opts or {}
  local input_ids = {}
  for _, inp in ipairs(inputs or {}) do
    if type(inp) == "table" and getmetatable(inp) == NodeHandle then
      require_selected_child(inp, plugin .. "." .. method)
      table.insert(input_ids, inp._id)
    end
  end
  local node = self._graph:add_node({
    plugin = plugin,
    method = method,
    inputs = input_ids,
    options = opts,
  })
  self:_attach_controls(node)
  return NodeHandle.new(node.id, self._graph, nil, self)
end

---@param key string
---@param value any
function PipelineContext:metadata(key, value)
  self._metadata[key] = value
  self._graph.metadata[key] = value
end

---@param message string
function PipelineContext:warn(message)
  table.insert(self._warnings, message)
  print("Warning: " .. message)
end

---@param message string
---@return never
function PipelineContext:fail(message)
  if diagnostic.is(message) then diagnostic.raise(message) end
  if type(message) == "table" then diagnostic.raise(message) end
  diagnostic.raise({ code = "pipeline_failure", message = tostring(message) })
end

---Normalize a tool path: absolute paths pass through, relative names are resolved via PATH.
---@param tool string
---@return string|nil normalized path or nil if not found
local function resolve_tool(tool)
  return require("ballad.native_runner").find_tool(tool)
end

---@class NativeTaskOpts
---@field tool? string executable tool name or path (e.g. "zip", "moonc", "gcc")
---@field cmd? string raw multi-segment command string (e.g. "moon run scripts/build.lua" or "moonc -t dist src/")
---@field args? string[] arguments list (when cmd is not used)
---@field inputs? string[]|AssetSet[] input files, directory paths, glob patterns (e.g. "src/*.moon"), or asset sets to track for cache invalidation
---@field outputs? string[] output file or directory paths produced by the task
---@field cwd? string working directory for process execution (defaults to ".")
---@field env? table<string, string> environment variables for process execution
---@field cacheable? boolean whether task output can be cached (defaults to true)
---@field parallel_safe? boolean whether task can run in parallel with non-overlapping tasks (defaults to true)
---@field description? string human-readable description for progress reports and events

---Execute a native tool or command line subprocess.
---@param opts NativeTaskOpts options table defining tool/cmd, args, inputs, outputs, cwd, env, and caching
---@return AssetSet asset set representing produced outputs
function PipelineContext:native_task(opts)
  opts = opts or {}
  local task_opts = {}
  for key, value in pairs(opts) do task_opts[key] = value end
  task_opts.control_conditions = self._metadata._current_control_conditions or opts.control_conditions
  opts = task_opts
  local tool = opts.tool or (opts.cmd and opts.cmd:match("^%S+")) or error("native_task: missing required field 'tool' or 'cmd'")
  local args = opts.args or {}
  local cmd_opt = opts.cmd
  local outputs = opts.outputs or {}
  local inputs = opts.inputs or {}
  local cwd = opts.cwd or "."
  local env = opts.env or {}
  local cacheable = opts.cacheable ~= false
  local parallel_safe = opts.parallel_safe ~= false
  local description = opts.description or cmd_opt or (tool .. " " .. table.concat(args, " "))

  local cache = require("ballad.cache")
  local cache_key = nil
  if cacheable then
    cache_key = cache.compute_native_key(opts, self._metadata._current_plugin, self._metadata._current_method)
    local entry = cache.read(cache_key)
    if entry and cache.outputs_valid(entry) then
      print("Cache hit: native task (" .. description .. ")")
      return native_assets_from_cache(self._graph, entry)
    end
  end

  -- Deferred parallel execution
  if self._jobs > 1 and parallel_safe and not require("ballad.process").is_windows() then
    return self:_native_task_deferred(opts, cache_key)
  end
  if self._jobs > 1 and parallel_safe and not self._windows_parallel_warning then
    self._windows_parallel_warning = true
    self:warn("Windows native tasks run sequentially: standard Lua has no portable background-process API")
  end

  -- Resolve tool
  local resolved_tool = resolve_tool(tool)
  if not resolved_tool then
    local task_id = self._graph:add_native_task({
      kind = "native",
      plugin = self._metadata._current_plugin or "unknown",
      method = self._metadata._current_method or "unknown",
      tool = tool,
      args = args,
      cwd = cwd,
      env = env,
      inputs = inputs,
      outputs = outputs,
      cacheable = cacheable,
      parallel_safe = parallel_safe,
      description = description,
      status = "failed",
      exit_code = nil,
      stderr = "tool not found: " .. tool,
      missing_outputs = {},
    })
    local run_id = self._run_id or os.date("%Y%m%d-%H%M%S")
    write_event(run_id, {
      type = "task_failed",
      kind = "native",
      id = task_id,
      stderr = "tool not found: " .. tool,
    })
    local fs = require("ballad.fs")
    local event_dir = ".ballad/runs/" .. run_id
    fs.write_file(require("ballad.path").join(event_dir, "graph.json"), self._graph:to_json())
    error(
      "Native task failed: tool not found: " .. tool .. "\n\n" ..
      "Task: " .. (opts.id or description) .. "\n" ..
      "Hint: Install the helper or configure the plugin to use a different tool."
    )
  end

  -- Ensure cwd exists
  local fs = require("ballad.fs")
  local path = require("ballad.path")
  if not fs.is_dir(cwd) then
    error("Native task failed: cwd does not exist: " .. cwd)
  end

  -- Ensure output parent directories exist
  for _, out in ipairs(outputs) do
    local parent = path.dirname(out)
    if parent ~= "." and parent ~= "" then
      fs.mkdir(parent)
    end
  end

  -- native_runner is the sole subprocess boundary. Structured { tool, args,
  -- cwd, env } tasks work on both platforms; legacy cmd strings are diagnosed
  -- rather than silently interpreted as cmd.exe syntax on Windows.
  local native_result = require("ballad.native_runner").run(opts)
  local cmd = native_result.cmd or cmd_opt or tool
  local exit_code = native_result.exit_code
  local ok = exit_code == 0
  local stdout_text = native_result.stdout or ""
  local stderr_text = native_result.stderr or ""
  local missing_outputs = native_result.missing_outputs or {}

  -- Record task in graph
  local task = {
    kind = "native",
    plugin = self._metadata._current_plugin or "unknown",
    method = self._metadata._current_method or "unknown",
    tool = tool,
    resolved_tool = resolved_tool,
    args = args,
    cwd = cwd,
    env = env,
    inputs = inputs,
    outputs = outputs,
    cacheable = cacheable,
    parallel_safe = parallel_safe,
    description = description,
    status = ok and (#missing_outputs == 0 and "success" or "incomplete") or "failed",
    exit_code = exit_code,
    stdout = stdout_text,
    stderr = stderr_text,
    missing_outputs = missing_outputs,
  }
  local task_id = self._graph:add_native_task(task)

  -- Write event
  local run_id = self._run_id or os.date("%Y%m%d-%H%M%S")
  local event_dir = ".ballad/runs/" .. run_id
  write_event(run_id, {
    type = "task_started",
    kind = "native",
    id = task_id,
    tool = tool,
  })
  write_event(run_id, {
    type = ok and (#missing_outputs == 0 and "task_finished" or "task_incomplete") or "task_failed",
    kind = "native",
    id = task_id,
    exit_code = exit_code,
    stdout = stdout_text ~= "" and stdout_text or nil,
    stderr = stderr_text ~= "" and stderr_text or nil,
    missing_outputs = #missing_outputs > 0 and missing_outputs or nil,
  })

  -- Fail if needed
  if not ok or #missing_outputs > 0 then
    fs.write_file(path.join(event_dir, "graph.json"), self._graph:to_json())
  end
  if not ok then
    error(
      "Native task failed: " .. (opts.id or description) .. "\n\n" ..
      "Tool:\n  " .. tool .. "\n\n" ..
      "Command:\n  " .. cmd .. "\n\n" ..
      "Cwd:\n  " .. cwd .. "\n\n" ..
      "Exit code:\n  " .. tostring(exit_code) .. "\n\n" ..
      (stdout_text ~= "" and ("Stdout:\n  " .. stdout_text .. "\n\n") or "") ..
      (stderr_text ~= "" and ("Stderr:\n  " .. stderr_text .. "\n\n") or "") ..
      "Declared outputs:\n  " .. table.concat(outputs, "\n  ")
    )
  end

  if #missing_outputs > 0 then
    error(
      "Native task completed but did not produce declared output:\n\n" ..
      "Task:\n  " .. (opts.id or description) .. "\n\n" ..
      "Missing outputs:\n  " .. table.concat(missing_outputs, "\n  ")
    )
  end

  -- Return AssetSet with generated assets for outputs
  local assets = graph_mod.AssetSet.new()
  for _, out in ipairs(outputs) do
    local asset = self._graph:add_asset({
      kind = "generated",
      virtual_path = out,
      output_path = out,
      generated = true,
      metadata = {
        plugin = self._metadata._current_plugin,
        method = self._metadata._current_method,
        native_task_id = task_id,
      },
    })
    assets:add(asset)
  end

  if cacheable and cache_key then
    cache.store(cache_key, assets, outputs)
  end

  return assets
end

function PipelineContext:_native_task_deferred(opts, cache_key)
  local native_runner = require("ballad.native_runner")
  local path = require("ballad.path")
  local fs = require("ballad.fs")
  local dkjson = require("dkjson")

  local tool = opts.tool or (opts.cmd and opts.cmd:match("^%S+")) or error("native_task: missing tool or cmd")
  local outputs = opts.outputs or {}
  local inputs = opts.inputs or {}

  for _, pending in ipairs(self._pending_tasks) do
    local pending_outputs = pending.opts.outputs or {}
    if path_lists_overlap(outputs, pending_outputs) or path_lists_overlap(inputs, pending_outputs) or path_lists_overlap(pending.opts.inputs or {}, outputs) then
      self:_flush_pending_tasks()
      break
    end
  end

  -- Validate tool exists before deferring
  local resolved_tool = native_runner.find_tool(tool)
  if not resolved_tool then
    error(
      "Native task failed: tool not found: " .. tool .. "\n\n" ..
      "Task: " .. (opts.id or opts.description or "native task") .. "\n" ..
      "Hint: Install the helper or configure the plugin to use a different tool."
    )
  end

  local stdout_file = os.tmpname()
  local stderr_file = os.tmpname()
  local exit_file = os.tmpname()
  os.remove(exit_file)

  local cwd = opts.cwd or "."
  if not fs.is_dir(cwd) then
    error("Native task failed: cwd does not exist: " .. cwd)
  end
  for _, out in ipairs(outputs) do
    local parent = path.dirname(out)
    if parent ~= "." and parent ~= "" then
      fs.mkdir(parent)
    end
  end

  -- Record pending task in graph
  local task = {
    kind = "native",
    plugin = self._metadata._current_plugin or "unknown",
    method = self._metadata._current_method or "unknown",
    tool = tool,
    resolved_tool = resolved_tool,
    args = opts.args,
    cwd = cwd,
    env = opts.env or {},
    inputs = opts.inputs or {},
    outputs = outputs,
    cacheable = opts.cacheable ~= false,
    parallel_safe = true,
    description = opts.description or (tool .. " " .. table.concat(opts.args or {}, " ")),
    status = "pending",
  }
  local task_id = self._graph:add_native_task(task)

  -- Write task_started event
  local run_id = self._run_id or os.date("%Y%m%d-%H%M%S")
  write_event(run_id, {
    type = "task_started",
    kind = "native",
    id = task_id,
    tool = tool,
    worker = 1,
  })

  local assets = graph_mod.AssetSet.new()
  for _, out in ipairs(outputs) do
    local asset = self._graph:add_asset({
      kind = "generated",
      virtual_path = out,
      output_path = out,
      generated = true,
      metadata = {
        plugin = self._metadata._current_plugin,
        method = self._metadata._current_method,
        native_task_id = task_id,
        pending = true,
      },
    })
    assets:add(asset)
  end

  local spawned, spawn_err = native_runner.spawn_background(opts, stdout_file, stderr_file, exit_file)
  if not spawned then
    error("Native task failed to start: " .. tostring(spawn_err))
  end

  table.insert(self._pending_tasks, {
    opts = opts,
    task_id = task_id,
    stdout_file = stdout_file,
    stderr_file = stderr_file,
    exit_file = exit_file,
    assets = assets,
    cache_key = cache_key,
  })

  return assets
end

function PipelineContext:_flush_pending_tasks()
  if #self._pending_tasks == 0 then return end

  local native_runner = require("ballad.native_runner")
  local fs = require("ballad.fs")
  local cache = require("ballad.cache")
  local run_id = self._run_id or os.date("%Y%m%d-%H%M%S")

  local pending = {}
  for _, t in ipairs(self._pending_tasks) do
    table.insert(pending, t)
  end
  self._pending_tasks = {}

  -- Poll until all tasks complete
  while #pending > 0 do
    for i = #pending, 1, -1 do
      local task = pending[i]
      local result = native_runner.poll_background(task.stdout_file, task.stderr_file, task.exit_file)
      if result then
        -- Update graph task status
        for _, nt in ipairs(self._graph.native_tasks) do
          if nt.id == task.task_id then
            local missing_outputs = {}
            if result.exit_code == 0 then
              for _, out in ipairs(task.opts.outputs) do
                if not fs.read_file(out) and not fs.is_dir(out) then
                  table.insert(missing_outputs, out)
                end
              end
            end
            nt.status = (result.exit_code == 0 and #missing_outputs == 0) and "success" or "failed"
            nt.exit_code = result.exit_code
            nt.stdout = result.stdout
            nt.stderr = result.stderr
            nt.missing_outputs = missing_outputs
            break
          end
        end

        -- Write event
        write_event(run_id, {
          type = (result.exit_code == 0) and "task_finished" or "task_failed",
          kind = "native",
          id = task.task_id,
          exit_code = result.exit_code,
          stdout = result.stdout ~= "" and result.stdout or nil,
          stderr = result.stderr ~= "" and result.stderr or nil,
          worker = 1,
        })

        -- Fail if needed
        if result.exit_code ~= 0 then
          os.remove(task.stdout_file)
          os.remove(task.stderr_file)
          os.remove(task.exit_file)
          error(
            "Native task failed: " .. (task.opts.id or task.opts.description or "native task") .. "\n\n" ..
            "Tool:\n  " .. task.opts.tool .. "\n\n" ..
            "Exit code:\n  " .. tostring(result.exit_code) .. "\n\n" ..
            (result.stdout ~= "" and ("Stdout:\n  " .. result.stdout .. "\n\n") or "") ..
            (result.stderr ~= "" and ("Stderr:\n  " .. result.stderr .. "\n\n") or "")
          )
        end

        local missing_outputs = {}
        for _, out in ipairs(task.opts.outputs or {}) do
          if not fs.read_file(out) and not fs.is_dir(out) then
            table.insert(missing_outputs, out)
          end
        end
        if #missing_outputs > 0 then
          os.remove(task.stdout_file)
          os.remove(task.stderr_file)
          os.remove(task.exit_file)
          error(
            "Native task completed but did not produce declared output:\n\n" ..
            "Task:\n  " .. (task.opts.id or task.opts.description or "native task") .. "\n\n" ..
            "Missing outputs:\n  " .. table.concat(missing_outputs, "\n  ")
          )
        end

        if task.cache_key and task.assets then
          cache.store(task.cache_key, task.assets, task.opts.outputs or {})
        end

        if task.assets then
          for _, asset in ipairs(task.assets.assets or {}) do
            if asset.metadata then asset.metadata.pending = nil end
          end
        end

        -- Clean up temp files
        os.remove(task.stdout_file)
        os.remove(task.stderr_file)
        os.remove(task.exit_file)

        table.remove(pending, i)
      end
    end
    if #pending > 0 then
      os.execute("sleep 0.1")
    end
  end
end

local function glob_match(value, glob)
  return require("ballad.glob").matches(value, glob)
end

local function collect_input_assets(input_results)
  local assets = graph_mod.AssetSet.new()
  for _, set in ipairs(input_results or {}) do
    for _, asset in ipairs(set.assets or {}) do
      local is_project_metadata = asset.kind == "project" and asset.virtual_path == nil
      if asset.kind ~= "files" and not is_project_metadata then
        assets:add(asset)
      end
    end
  end
  return assets
end

local function write_asset_to_directory(fs, path, asset, out_dir, incremental)
  local rel = asset.virtual_path or asset.output_path or asset.source_path or asset.id
  rel = rel:gsub("^/", "")
  local dest = path.join(out_dir, rel)
  if asset.content ~= nil then
    fs.mkdir(path.dirname(dest))
    if not incremental or fs.read_file(dest) ~= asset.content then
      fs.write_file(dest, asset.content)
    end
  elseif asset.source_path then
    local content = incremental and fs.read_file(asset.source_path)
    if incremental and content == nil then error("cannot read sink source: " .. asset.source_path) end
    if not incremental or fs.read_file(dest) ~= content then
      fs.copy_file(asset.source_path, dest)
    end
  elseif asset.output_path and asset.output_path ~= dest then
    local content = incremental and fs.read_file(asset.output_path)
    if incremental and content == nil then error("cannot read sink source: " .. asset.output_path) end
    if not incremental or fs.read_file(dest) ~= content then
      fs.copy_file(asset.output_path, dest)
    end
  end
  if asset.metadata and asset.metadata.executable then
    fs.chmod(dest, "+x")
  end
  asset.output_path = dest
end

local function file_graph_for(input_results)
  local files = {}
  local layout = nil
  for _, set in ipairs(input_results or {}) do
    for _, asset in ipairs(set.assets or {}) do
      if asset.kind == "files" and asset.metadata then
        layout = asset.metadata.layout or layout
      end
      local is_project_metadata = asset.kind == "project" and asset.virtual_path == nil
      if asset.kind ~= "files" and not is_project_metadata then
        table.insert(files, {
          id = asset.id,
          kind = asset.kind,
          source = asset.source_path,
          dest = asset.virtual_path,
          virtual_path = asset.virtual_path,
          output_path = asset.output_path,
          generated = asset.generated,
          metadata = asset.metadata,
        })
      end
    end
  end
  table.sort(files, function(a, b) return (a.virtual_path or a.id) < (b.virtual_path or b.id) end)
  return { layout = layout, files = files }
end

local function core_handler(plugin, method)
  local fs = require("ballad.fs")
  local path = require("ballad.path")
  local process = require("ballad.process")
  local dkjson = require("dkjson")

  if plugin == "ballad.core.control" then
    return function(ctx, _, opts)
      if method == "requirement" and not opts.passed then
        local value = diagnostic.new(opts.diagnostic or {})
        value.node = ctx.node.id .. " (requirement " .. tostring(opts.name) .. ")"
        diagnostic.raise(value)
      end
      return graph_mod.AssetSet.new()
    end
  elseif plugin == "ballad.core.action" and method == "native" then
    return function(ctx, _, opts)
      local native_action = require("ballad.native_action")
      local action_opts = native_action.new(opts.action):to_table()
      action_opts.control_conditions = ctx.node.control_conditions or {}
      local action = native_action.new(action_opts)
      local result = native_action.run(action)
      local task_id = ctx.graph:add_native_task({
        kind = "native_action",
        plugin = "ballad.core.action",
        method = "native",
        action_id = action.opts.id,
        tool = action.opts.tool or (action.opts.cmd and action.opts.cmd:match("^%S+")),
        inputs = action.opts.inputs or {},
        outputs = action.opts.outputs or {},
        cacheable = action.opts.cacheable ~= false,
        status = result.cache_hit and "cached" or "success",
      })
      local assets = graph_mod.AssetSet.new()
      for _, output in ipairs(action.opts.outputs or {}) do
        assets:add(ctx.graph:add_asset({
          kind = "generated",
          virtual_path = output,
          output_path = output,
          generated = true,
          metadata = {
            action_id = action.opts.id,
            native_task_id = task_id,
            cache_hit = result.cache_hit,
            native_action = true,
          },
        }))
      end
      return assets
    end
  elseif plugin == "ballad.core.transform" and method == "orbit_product" then
    return function(ctx, input_results, opts)
      local assets = graph_mod.AssetSet.new()
      for _, asset in ipairs((input_results[1] and input_results[1].assets) or {}) do
        local metadata = asset.metadata or {}
        if metadata.orbit == opts.orbit and metadata.orbit_product == opts.product then
          assets:add(asset)
        end
      end
      if assets:count() == 0 then
        ctx.fail("child '" .. opts.orbit .. "' did not report a materialized product named '" .. opts.product .. "'")
      end
      return assets
    end
  elseif plugin == "ballad.core.source" then
    if method == "directory" then
      return function(ctx, _, opts)
        local root = opts.path or opts.root or "."
        local assets = graph_mod.AssetSet.new()
        for _, source in ipairs(fs.list_files(root)) do
          assets:add(ctx.graph:add_asset({
            kind = "file",
            source_path = source,
            virtual_path = path.relative(source, root),
            metadata = opts.metadata,
          }))
        end
        return assets
      end
    elseif method == "files" then
      return function(ctx, _, opts)
        local patterns = type(opts.patterns) == "table" and opts.patterns or { opts.patterns }
        local root = opts.root or "."
        local assets = graph_mod.AssetSet.new()
        for _, source in ipairs(fs.list_files(root)) do
          local rel = path.relative(source, root)
          for _, pattern in ipairs(patterns) do
            if glob_match(rel, pattern) then
              assets:add(ctx.graph:add_asset({ kind = "file", source_path = source, virtual_path = rel, metadata = opts.metadata }))
              break
            end
          end
        end
        return assets
      end
    elseif method == "stdin" then
      return function(ctx, _, opts)
        local content = io.read("*a") or ""
        local assets = graph_mod.AssetSet.new()
        assets:add(ctx.graph:add_asset({ kind = opts.kind or "generated", virtual_path = opts.name or "stdin", content = content, generated = true, metadata = opts.metadata }))
        return assets
      end
    end
  elseif plugin == "ballad.core.sink" then
    if method == "directory" then
      return function(ctx, input_results, opts)
        local out_dir = opts.out or opts.path or "dist/ballad"
        local input_assets = collect_input_assets(input_results)
        if opts.incremental then
          require("ballad.directory_sink").prepare(out_dir, input_assets.assets, opts.file_graph)
        else
          fs.remove_tree(out_dir)
          fs.mkdir(out_dir)
        end
        for _, asset in ipairs(input_assets.assets) do
          write_asset_to_directory(fs, path, asset, out_dir, opts.incremental)
        end
        if opts.file_graph then
          local filename = path.join(out_dir, "file-graph.json")
          local content = dkjson.encode(file_graph_for(input_results)) .. "\n"
          if not opts.incremental or fs.read_file(filename) ~= content then fs.write_file(filename, content) end
        end
        local result = graph_mod.AssetSet.new()
        result:add(ctx.graph:add_asset({ kind = "sink", virtual_path = out_dir, output_path = out_dir, generated = true, metadata = { kind = "directory", count = input_assets:count() } }))
        return result
      end
    elseif method == "stdout" then
      return function(ctx, input_results, opts)
        local payload = opts.file_graph and file_graph_for(input_results) or file_graph_for(input_results).files
        print(dkjson.encode(payload))
        local result = graph_mod.AssetSet.new()
        result:add(ctx.graph:add_asset({ kind = "sink", virtual_path = "stdout", metadata = { kind = "stdout" } }))
        return result
      end
    elseif method == "file_graph" then
      return function(ctx, input_results, opts)
        local out = opts.out or opts.path or "file-graph.json"
        fs.mkdir(path.dirname(out))
        fs.write_file(out, dkjson.encode(file_graph_for(input_results)) .. "\n")
        local result = graph_mod.AssetSet.new()
        result:add(ctx.graph:add_asset({ kind = "sink", virtual_path = out, output_path = out, generated = true, metadata = { kind = "file_graph" } }))
        return result
      end
    elseif method == "artifact" then
      return function(ctx, input_results, opts)
        local input_assets = collect_input_assets(input_results)
        local chosen = nil
        for _, asset in ipairs(input_assets.assets) do
          if asset.output_path or asset.source_path then chosen = asset end
        end
        if not chosen then ctx.fail("sink.artifact requires an input asset with source_path or output_path") end
        local source = chosen.output_path or chosen.source_path
        local out = opts.out or source
        if out ~= source then
          if fs.is_dir(source) then
            fs.copy_tree(source, out)
          else
            fs.copy_file(source, out)
          end
        end
        local result = graph_mod.AssetSet.new()
        result:add(ctx.graph:add_asset({ kind = "sink", virtual_path = out, output_path = out, generated = true, metadata = { kind = "artifact", source = source } }))
        return result
      end
    elseif method == "none" then
      return function(ctx, input_results, opts)
        local result = graph_mod.AssetSet.new()
        result:add(ctx.graph:add_asset({ kind = "sink", virtual_path = "none", metadata = { kind = "none" } }))
        return result
      end
    end
  end
  return nil
end

---@class Pipeline
---@field _graph Graph
---@field _host Host
---@field _context PipelineContext
local Pipeline = {}
Pipeline.__index = Pipeline

function Pipeline.new(host, jobs, invocation_args)
  local g = graph_mod.Graph.new()
  local ctx = PipelineContext.new(g, host, jobs, invocation_args)
  return setmetatable({
    _graph = g,
    _host = host,
    _context = ctx,
  }, Pipeline)
end

function Pipeline:context()
  return self._context
end

function Pipeline:graph()
  return self._graph
end

function Pipeline:plan(debug_dir)
  local fs = require("ballad.fs")
  local path = require("ballad.path")
  local dkjson = require("dkjson")

  local sinks = self._graph:terminal_sinks()
  if #sinks == 0 then
    local disabled = {}
    for id, node in pairs(self._graph.nodes) do
      if node.role == "sink" and node.enabled == false then
        disabled[#disabled + 1] = id .. " (" .. tostring(node.options.product or node.label or node.method) .. ")"
      end
    end
    table.sort(disabled)
    if #disabled > 0 then
      error("Pipeline has no selected sink; every declared sink was disabled by controls:\n  "
        .. table.concat(disabled, "\n  "))
    end
    error("Pipeline requires at least one explicit sink (use p.sink.*)")
  end

  local has_children = {}
  for parent_id, children in pairs(self._graph.edges) do
    for _, child_id in ipairs(children) do
      local child = self._graph.nodes[child_id]
      if child and child.enabled ~= false then
        has_children[parent_id] = true
      end
    end
  end
  local dangling = {}
  for id, node in pairs(self._graph.nodes) do
    if node.enabled ~= false and node.role == "transform" and not has_children[id] then
      table.insert(dangling, id .. " (" .. node.plugin .. "." .. node.method .. ")")
    end
  end
  table.sort(dangling)
  if #dangling > 0 then
    error("Pipeline has dangling transform leaf node(s); connect them to p.sink.* or remove them:\n  " .. table.concat(dangling, "\n  "))
  end

  local reachable = {}
  local function visit(id)
    if reachable[id] then return end
    local node = self._graph.nodes[id]
    if not node or node.enabled == false then return end
    reachable[id] = true
    for _, input_id in ipairs(node.inputs or {}) do
      visit(input_id)
    end
    for _, control_id in ipairs(node.controls or {}) do
      visit(control_id)
    end
  end
  for _, sink in ipairs(sinks) do visit(sink.id) end
  for id, node in pairs(self._graph.nodes) do
    if node.role == "control" and node.enabled ~= false then visit(id) end
  end
  for id in pairs(reachable) do
    local node = self._graph.nodes[id]
    for _, input_id in ipairs(node.inputs or {}) do
      local input = self._graph.nodes[input_id]
      if input and input.enabled == false then
        error("Enabled node " .. id .. " (" .. node.plugin .. "." .. node.method
          .. ") depends on disabled node " .. input_id
          .. "; place the consumer under the same control branch")
      end
    end
  end

  local control_order = {}
  local work_order = {}
  for _, id in ipairs(self._graph:topological_order()) do
    if reachable[id] then
      if self._graph.nodes[id].role == "control" then
        table.insert(control_order, id)
      else
        table.insert(work_order, id)
      end
    end
  end
  local order = {}
  for _, id in ipairs(control_order) do order[#order + 1] = id end
  for _, id in ipairs(work_order) do order[#order + 1] = id end

  local total_weight = 0
  for _, id in ipairs(order) do
    local node = self._graph.nodes[id]
    total_weight = total_weight + (node.progress_weight or 1)
  end
  local plan = { order = order, sinks = {}, total_progress_weight = total_weight, reachable = reachable }
  for _, sink in ipairs(sinks) do
    table.insert(plan.sinks, { id = sink.id, method = sink.method, label = sink.label, options = sink.options })
  end
  self._graph.metadata.plan = {
    order = order,
    sink_count = #sinks,
    total_progress_weight = total_weight,
  }
  if debug_dir then
    fs.write_file(path.join(debug_dir, "plan.json"), dkjson.encode(plan) .. "\n")
  end
  return plan
end

function Pipeline:execute()
  local fs = require("ballad.fs")
  local path = require("ballad.path")
  local dkjson = require("dkjson")
  local cache = require("ballad.cache")

  local run_id = self._context._run_id
  local debug_dir = ".ballad/runs/" .. run_id
  fs.mkdir(debug_dir)
  local function write_debug_graph()
    fs.write_file(path.join(debug_dir, "graph.json"), self._graph:to_json())
  end
  local function flush_pending_tasks()
    local ok, err = pcall(function()
      self._context:_flush_pending_tasks()
    end)
    if not ok then
      write_debug_graph()
      error(err, 0)
    end
  end
  local plan = self:plan(debug_dir)
  local order = plan.order

  for _, node_id in ipairs(order) do
    local node = self._graph.nodes[node_id]
        local input_results = {}
    for _, input_id in ipairs(node.inputs) do
      local result = self._graph:node_result(input_id)
      if result and getmetatable(result) == graph_mod.AssetSet then
        table.insert(input_results, result)
      else
        table.insert(input_results, graph_mod.AssetSet.new())
      end
    end

    -- Cache check for cacheable nodes
    local cached_result = nil
    if node.cacheable then
      -- Verify input files still exist before trusting cache
      local inputs_stale = false
      for _, asset_set in ipairs(input_results) do
        for _, asset in ipairs(asset_set.assets) do
          if asset.source_path and not fs.read_file(asset.source_path) and not fs.is_dir(asset.source_path) then
            inputs_stale = true
          end
          if asset.output_path and not fs.read_file(asset.output_path) and not fs.is_dir(asset.output_path) then
            inputs_stale = true
          end
        end
      end
      if not inputs_stale then
        local contract = self._host:contract(node.plugin)
        local plugin_version = contract and contract.version or "unknown"
        local key = cache.compute_key(node, input_results, plugin_version)
        local entry = cache.read(key)
        if entry and cache.outputs_valid(entry) then
        -- Restore cached AssetSet
        cached_result = graph_mod.AssetSet.new()
        for _, asset_info in ipairs(entry.assets or {}) do
          local asset = self._graph:add_asset({
            kind = asset_info.kind,
            source_path = asset_info.source_path,
            virtual_path = asset_info.virtual_path,
            output_path = asset_info.output_path,
            content = asset_info.content,
            generated = asset_info.generated,
            metadata = asset_info.metadata,
          })
          cached_result:add(asset)
        end

        -- Write skipped event
        write_event(run_id, {
          type = "task_skipped",
          kind = "node",
          id = node_id,
          reason = "cache_hit",
          plugin = node.plugin,
          method = node.method,
        })

        print("Cache hit: " .. node_id .. " (" .. node.plugin .. "." .. node.method .. ")")
        self._graph:set_node_result(node_id, cached_result)
        if coroutine.isyieldable() then
          coroutine.yield()
        end
        goto continue
        end
      end
    end

    -- Flush pending parallel tasks before non-parallel-safe nodes
    if not node.parallel_safe then
      flush_pending_tasks()
    end

    local handler = core_handler(node.plugin, node.method) or self._host:handler(node.plugin, node.method)
    if not handler then
      write_debug_graph()
      error("No handler for " .. node.plugin .. "." .. node.method)
    end

    local ctx = {
      graph = self._graph,
      node = node,
      warn = function(msg) self._context:warn(msg) end,
      fail = function(msg) self._context:fail(msg) end,
      metadata = function(key, value) self._context:metadata(key, value) end,
      native_task = function(_, opts) return self._context:native_task(opts) end,
      fs = plugin_fs,
    }

    self._context._metadata._current_plugin = node.plugin
    self._context._metadata._current_method = node.method
    self._context._metadata._current_control_conditions = node.control_conditions or {}

    write_event(run_id, {
      type = "task_started",
      kind = "node",
      id = node_id,
      plugin = node.plugin,
      method = node.method,
    })
    local node_started_at = os.clock()

    local ok, result = pcall(handler, ctx, input_results, node.options)
    local node_duration_ms = (os.clock() - node_started_at) * 1000
    if not ok then
      write_event(run_id, {
        type = "task_failed",
        kind = "node",
        id = node_id,
        plugin = node.plugin,
        method = node.method,
        error = diagnostic.is(result) and diagnostic.render(result) or tostring(result),
        duration_ms = node_duration_ms,
      })
      write_debug_graph()
      if diagnostic.is(result) then error(result, 0) end
      error("Pipeline node " .. node_id .. " (" .. node.plugin .. "." .. node.method .. ") failed: " .. tostring(result))
    end

    if result and getmetatable(result) ~= graph_mod.AssetSet then
      write_event(run_id, {
        type = "task_failed",
        kind = "node",
        id = node_id,
        plugin = node.plugin,
        method = node.method,
        error = "did not return an AssetSet",
        duration_ms = node_duration_ms,
      })
      write_debug_graph()
      error("Node " .. node_id .. " did not return an AssetSet")
    end

    write_event(run_id, {
      type = "task_finished",
      kind = "node",
      id = node_id,
      plugin = node.plugin,
      method = node.method,
      duration_ms = node_duration_ms,
      asset_count = result and result.assets and #result.assets or 0,
    })

    self._graph:set_node_result(node_id, result)

    if result and result.assets then
      for _, asset in ipairs(result.assets) do
        if asset.metadata and asset.metadata.pending then
          flush_pending_tasks()
          break
        end
      end
    end

	    -- Store cache entry on success
    if node.cacheable then
      local outputs = {}
      if result and result.assets then
        for _, asset in ipairs(result.assets) do
          if asset.output_path then
            table.insert(outputs, asset.output_path)
          end
        end
      end
      local contract = self._host:contract(node.plugin)
      local plugin_version = contract and contract.version or "unknown"
      local key = cache.compute_key(node, input_results, plugin_version)
      cache.store(key, result, outputs)
    end

    -- Cooperative checkpoint for a caller that wrapped this whole call in a
    -- coroutine (e.g. `hydronium build`'s in-process consumer, which needs
    -- to redraw between nodes without ballad knowing anything about UI).
    -- A no-op for every existing caller: `p:execute()` from ballad's own
    -- cli.lua and from partiture.load's other consumers runs on the main
    -- coroutine, where coroutine.isyieldable() is false, so this never
    -- yields there and behavior is unchanged. Placed immediately before the
    -- loop's trailing label (not after it) -- Lua only allows `goto
    -- continue` to jump into an already-open local's scope when the label
    -- is the LAST statement of the block; a statement after it turns that
    -- into a compile error (see the cache-hit branch's own `goto continue`
    -- above, which reaches this same checkpoint via its own call just below).
    if coroutine.isyieldable() then
      coroutine.yield()
    end
    ::continue::
  end

  -- Final flush of any remaining pending tasks
  flush_pending_tasks()

  write_debug_graph()
  print("Graph debug written to " .. debug_dir .. "/graph.json")

  local sink_results = {}
  for _, sink in ipairs(self._graph:sink_nodes()) do
    table.insert(sink_results, {
      node = sink,
      result = sink.result,
    })
  end
  return sink_results
end

function pipeline.new(host, jobs, invocation_args)
  return Pipeline.new(host, jobs, invocation_args)
end

return pipeline
