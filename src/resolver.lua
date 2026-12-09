-- Ordered module-resolution model for stock Lua runtimes described by runtime.lua.
-- This module is pure: all file inspection is performed by an injected
-- platform adapter, and it never calls a loader, searcher or package.loadlib.

local util = require("util")
local runtime = require("runtime")

local M = {}

local function is_component_byte(b)
  return (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    or (b >= 48 and b <= 57) or b == 95 or b == 45
end

-- Validate the CLI module name grammar. Returns true, or nil and an error
-- record with a 1-based byte offset and a message.
function M.validate_name(name)
  local n = #name
  if n == 0 then
    return nil, { offset = 1, message = "module name is empty; it must be 1-255 bytes" }
  end
  if n > 255 then
    return nil, { offset = 256, message = "module name is " .. n
      .. " bytes; the limit is 255 bytes" }
  end
  for i = 1, n do
    local b = name:byte(i)
    if b ~= 46 and not is_component_byte(b) then
      return nil, {
        offset = i,
        message = string.format("invalid byte 0x%02x at position %d; "
          .. "components allow ASCII letters, digits, '_' and '-'",
          b, i),
      }
    end
  end
  if name:byte(1) == 46 then
    return nil, { offset = 1, message = "module name starts with an empty component (leading '.')" }
  end
  if name:byte(n) == 46 then
    return nil, { offset = n + 1, message = "module name ends with an empty component (trailing '.')" }
  end
  local dot = name:find("..", 1, true)
  if dot ~= nil then
    return nil, {
      offset = dot + 1,
      message = "module name has an empty component at position " .. (dot + 1) .. " ('..')",
    }
  end
  return true
end

local function split_lines(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  return lines
end
M.split_lines = split_lines

function M.parse_config(config)
  local lines = split_lines(config)
  if #lines < 5 or #lines[1] ~= 1 or #lines[2] ~= 1 or #lines[3] ~= 1 then
    return nil, "package.config does not have the five stock lines"
  end
  return {
    dirsep = lines[1],
    sep = lines[2],
    mark = lines[3],
    execdir = lines[4],
    igmark = lines[5],
  }
end

-- Lua 5.1-5.3 skip runs of path separators. Lua 5.4/5.5 keep empty templates;
-- an empty path is one empty template in those versions.
function M.split_templates(version, path, sep)
  local templates = {}
  local profile = type(version) == "table" and version or runtime.for_version(version)
  if profile == nil or not profile.preserve_empty_path_templates then
    if path == "" then
      return templates
    end
    local i = 1
    local n = #path
    while i <= n do
      while i <= n and path:byte(i) == sep:byte(1) do
        i = i + 1
      end
      if i > n then
        break
      end
      local start = i
      while i <= n and path:byte(i) ~= sep:byte(1) do
        i = i + 1
      end
      templates[#templates + 1] = path:sub(start, i - 1)
    end
    return templates
  end
  local i = 1
  while true do
    local found = path:find(sep, i, true)
    if found == nil then
      templates[#templates + 1] = path:sub(i)
      break
    end
    templates[#templates + 1] = path:sub(i, found - 1)
    i = found + #sep
  end
  return templates
end

local function literal_pattern(s)
  return (s:gsub("([^%w])", "%%%1"))
end
M.literal_pattern = literal_pattern

function M.to_path(name, dirsep)
  return (name:gsub("%.", function()
    return dirsep
  end))
end

function M.substitute(template, mark, name_with_dirsep)
  if mark == "" then
    return template
  end
  return (template:gsub(literal_pattern(mark), function()
    return name_with_dirsep
  end))
end

function M.entry_points(name, igmark, profile)
  return runtime.entry_points(name, igmark, profile)
end

local function stage_template_count(templates)
  return #templates
end

-- Build the lazy candidate iterator. It yields one record per attempted
-- template and also fills a limits table for per-stage template budgets.
function M.candidate_iter(ctx)
  local stages = {
    { id = "lua", path = ctx.path, name = ctx.name_path },
    { id = "c", path = ctx.cpath, name = ctx.name_path },
  }
  if ctx.is_dotted then
    stages[#stages + 1] = { id = "croot", path = ctx.cpath, name = ctx.root_name }
  end
  local limits = {}
  local state = { stage_index = 1, index = 0, templates = nil, truncated = false }
  local budget = ctx.template_budget or 256

  local function advance_stage()
    local stage = stages[state.stage_index]
    if stage == nil then
      return false
    end
    state.templates = M.split_templates(ctx.profile or ctx.version, stage.path, ctx.config.sep)
    state.index = 0
    state.truncated = false
    if stage_template_count(state.templates) > budget then
      limits[#limits + 1] = {
        stage = stage.id,
        stage_index = state.stage_index,
        skipped = #state.templates - budget,
        budget = budget,
      }
      state.truncated = true
    end
    return true
  end

  return function()
    while true do
      if state.templates == nil then
        if not advance_stage() then
          return nil
        end
      end
      local limit = budget
      if #state.templates < limit then
        limit = #state.templates
      end
      if state.index >= limit then
        if state.stage_index >= #stages then
          return nil
        end
        state.stage_index = state.stage_index + 1
        state.templates = nil
      else
        state.index = state.index + 1
        local stage = stages[state.stage_index]
        local template = state.templates[state.index]
        local path = M.substitute(template, ctx.config.mark, stage.name)
        return {
          stage = stage.id,
          stage_index = state.stage_index,
          template_index = state.index,
          template = template,
          path = path,
          name_used = stage.name,
          mark_present = ctx.config.mark ~= "" and template:find(ctx.config.mark, 1, true) ~= nil,
        }
      end
    end
  end, limits
end

local function candidate_state_from_class(class)
  if class.kind == "missing" then
    return "missing"
  elseif class.kind == "unreadable" then
    return "unreadable"
  else
    return "uninspected"
  end
end

local function is_readable_class(class)
  return (class.kind == "regular" or class.kind == "dir") and class.readable == true
end

local function selection_is_filesystem(resolution)
  return resolution.selected_kind == "selected" or resolution.selected_kind == "provisional"
end
M.selection_is_filesystem = selection_is_filesystem

-- Resolve one module name. `ctx` fields:
-- version, name, path, cpath, config, loaded, preload, searchers_ok,
-- template_budget, path_budget.
function M.resolve(ctx, adapter)
  local resolution = {
    name = ctx.name,
    version = ctx.version,
    candidates = {},
    limits = {},
    relevant_limits = {},
    selected = nil,
    selected_kind = nil,
    searchers_ok = ctx.searchers_ok,
    entry_point = nil,
    fallback_entry_point = nil,
    preload_non_function = false,
    loaded_false = false,
    no_match = false,
    first_uninspectable = nil,
  }
  resolution.entry_point, resolution.fallback_entry_point =
    M.entry_points(ctx.name, ctx.config.igmark, ctx.profile)

  local loaded_value = rawget(ctx.loaded, ctx.name)
  if loaded_value ~= nil and loaded_value ~= false then
    resolution.selected_kind = "loaded"
    resolution.selected = { stage = "loaded" }
  elseif loaded_value == false then
    resolution.loaded_false = true
  end

  if resolution.selected_kind == nil then
    local preload_value = rawget(ctx.preload, ctx.name)
    if type(preload_value) == "function" then
      resolution.selected_kind = "preload"
      resolution.selected = { stage = "preload" }
    elseif preload_value ~= nil then
      resolution.preload_non_function = true
    end
  end

  local iter, iter_limits = M.candidate_iter(ctx)
  local winner = nil
  local root_candidates = {}
  local root_searcher_done = false
  local uninspectable_seen = false
  local first_uninspectable = nil
  local fatal = nil

  local previous_stage = 0
  for candidate in iter do
    if candidate.stage_index ~= previous_stage then
      for _, cutoff in ipairs(iter_limits) do
        if cutoff.stage_index < candidate.stage_index and winner == nil
          and resolution.selected_kind == nil then
          uninspectable_seen = true
        end
      end
      previous_stage = candidate.stage_index
    end
    local state
    local class
    if candidate.path == "" then
      state = "missing"
      class = { kind = "missing", blocks = false }
    elseif #candidate.path > (ctx.path_budget or 4096) then
      state = "uninspected"
      class = {
        kind = "uninspected", blocks = true, size = nil,
        limit = "Candidate path is " .. #candidate.path .. " bytes, over the "
          .. (ctx.path_budget or 4096) .. " byte inspection budget.",
      }
    else
      class = adapter:classify(candidate.path)
      if class.popen_failed then
        fatal = class.error or class.limit
      elseif class.tool_error then
        fatal = class.tool_error.message
      end
      if is_readable_class(class) then
        if resolution.selected_kind == "loaded" or resolution.selected_kind == "preload" then
          state = "shadowed"
        elseif resolution.selected_kind == "provisional" then
          -- An earlier candidate may stop or miss at runtime. Later files are
          -- not proven shadowed when that earlier behavior is unknown.
          state = "possible"
        elseif candidate.stage == "croot" and winner == nil then
          -- findfile returns the first readable root library. If that file
          -- lacks the requested entry point, the searcher returns a miss; it
          -- does not try a later root-library template.
          if root_searcher_done then
            state = "shadowed"
          else
            state = uninspectable_seen and "possible" or "entrypoint_unconfirmed"
            root_candidates[#root_candidates + 1] = candidate
            root_searcher_done = true
          end
        elseif winner == nil then
          if uninspectable_seen then
            state = "provisional"
            winner = candidate
            resolution.selected_kind = "provisional"
            resolution.selected = nil
          else
            state = "selected"
            winner = candidate
            resolution.selected_kind = "selected"
            resolution.selected = { stage = candidate.stage, path = candidate.path,
                                    template_index = candidate.template_index }
          end
        elseif resolution.selected_kind == "selected" then
          state = "shadowed"
        else
          state = "possible"
        end
      else
        state = candidate_state_from_class(class)
        if resolution.selected_kind == nil and class.blocks and winner == nil then
          if not uninspectable_seen then
            first_uninspectable = { candidate = candidate, class = class }
          end
          uninspectable_seen = true
        end
      end
    end

    if class.blocks and winner == nil and resolution.selected_kind == nil then
      uninspectable_seen = true
      first_uninspectable = first_uninspectable or { candidate = candidate, class = class }
    end

    if class.limit ~= nil then
      resolution.limits[#resolution.limits + 1] = class.limit
      if class.blocks and winner == nil and resolution.selected_kind == nil then
        resolution.relevant_limits[#resolution.relevant_limits + 1] = class.limit
      elseif class.blocks and resolution.selected_kind == "provisional" then
        resolution.relevant_limits[#resolution.relevant_limits + 1] = class.limit
      end
    end

    resolution.candidates[#resolution.candidates + 1] = {
      stage = candidate.stage,
      path = candidate.path,
      state = state,
      template_index = candidate.template_index,
      mark_present = candidate.mark_present,
      class = class,
    }
  end

  for _, cutoff in ipairs(iter_limits) do
    local text = "Search stage '" .. cutoff.stage .. "' has more than " .. cutoff.budget
      .. " templates; " .. cutoff.skipped .. " template(s) after the first "
      .. cutoff.budget .. " were not inspected."
    resolution.limits[#resolution.limits + 1] = text
    local relevant = false
    if resolution.selected_kind == nil then
      relevant = true
    elseif resolution.selected_kind == "provisional" then
      relevant = true
    elseif selection_is_filesystem(resolution) then
      local selected = resolution.selected
      if cutoff.stage_index < ({ lua = 1, c = 2, croot = 3 })[selected.stage] then
        relevant = true
      elseif cutoff.stage == selected.stage and selected.template_index > cutoff.budget then
        relevant = true
      end
    end
    if relevant then
      resolution.relevant_limits[#resolution.relevant_limits + 1] = text
    end
  end

  resolution.root_candidates = {}
  for _, candidate in ipairs(root_candidates) do
    for _, record in ipairs(resolution.candidates) do
      if record.stage == candidate.stage and record.path == candidate.path
        and record.template_index == candidate.template_index then
        resolution.root_candidates[#resolution.root_candidates + 1] = record
        break
      end
    end
  end
  if winner ~= nil then
    -- Store the classified candidate record, not the raw iterator record, so
    -- the rule engine can see the file kind and size.
    resolution.winner = winner
    for _, record in ipairs(resolution.candidates) do
      if record.stage == winner.stage and record.path == winner.path
        and record.template_index == winner.template_index then
        resolution.winner = record
        break
      end
    end
  end
  if resolution.selected_kind == nil then
    if uninspectable_seen then
      resolution.first_uninspectable = first_uninspectable
    elseif #resolution.root_candidates == 0 then
      resolution.no_match = true
    end
  end
  if resolution.selected_kind == nil and #resolution.root_candidates > 0 then
    resolution.selected_kind = "candidate_unconfirmed"
  end
  resolution.fatal = fatal
  return resolution
end

return M
