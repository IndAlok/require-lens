-- Bounded graphs built from literal require-call evidence and static resolution.

local resolver = require("resolver")
local rules = require("rules")

local M = {}

local NODE_LIMIT = 32
local EDGE_LIMIT = 64
local CHILD_SOURCE_SCAN_LIMIT = 8
local MAX_DEPTH = 3

local function copy_context(ctx, name, source_dependencies)
  local child = {}
  for key, value in pairs(ctx) do child[key] = value end
  child.name = name
  child.name_path = resolver.to_path(name, ctx.config.dirsep)
  child.is_dotted = name:find(".", 1, true) ~= nil
  child.root_name = name:match("^([^.]+)")
  child.source_dependencies = source_dependencies == true
  return child
end

local function node_status(resolution)
  if resolution.fatal ~= nil then return "uncertain" end
  if resolution.selected_kind == "loaded" then return "loaded" end
  if resolution.selected_kind == "preload" then return "preloaded" end
  if resolution.selected_kind == "selected" then return "candidate" end
  if resolution.no_match then return "missing" end
  return "uncertain"
end

local function selected_copy(resolution)
  if type(resolution.selected) ~= "table" then return nil end
  local selected = { stage = resolution.selected.stage }
  if type(resolution.selected.path) == "string" then
    selected.path = resolution.selected.path
  end
  return selected
end

local function direct_node(id, name, depth, resolution)
  return {
    id = id,
    module = name,
    depth = depth,
    status = node_status(resolution),
    selected = selected_copy(resolution),
  }
end

local function analysis_scan_status(analysis)
  if type(analysis) ~= "table" then return "not-applicable" end
  if analysis.status == "partial" then return "partial" end
  if analysis.status == "unavailable" then return "unavailable" end
  return "not-applicable"
end

local function recursive_node(id, name, depth, resolution, scan_status)
  return {
    id = id,
    module = name,
    depth = depth,
    status = node_status(resolution),
    selected = selected_copy(resolution),
    scan_status = scan_status or "not-applicable",
  }
end

local function build_direct(ctx, root_resolution, adapter, root_report)
  local graph = {
    method = "bounded-literal-call-static-resolution",
    complete = false,
    truncated = false,
    depth = 1,
    limits = { nodes = NODE_LIMIT, edges = EDGE_LIMIT },
    nodes = { direct_node(1, ctx.name, 0, root_resolution) },
    edges = {},
    limitations = {
      "Only direct literal require calls from the selected source are resolved.",
      "The lexical scan may include conditional calls or calls with a shadowed require name.",
      "Computed names, aliases, runtime-only dependencies, and transitive dependencies are not covered.",
      "A located candidate is not proof that require() can load it.",
    },
  }
  local analysis = root_report.source_analysis
  if type(analysis) ~= "table" or analysis.status ~= "partial" then
    return graph
  end
  graph.truncated = analysis.truncated == true

  local ids = { [ctx.name] = 1 }
  for _, dependency in ipairs(analysis.literal_requires) do
    if #graph.edges >= EDGE_LIMIT then
      graph.truncated = true
      break
    end
    local name = dependency.module
    local known = ids[name]
    if known ~= nil then
      graph.edges[#graph.edges + 1] = {
        from = 1,
        to = known,
        module = name,
        line = dependency.line,
        relation = name == ctx.name and "cycle" or "shared",
        status = graph.nodes[known].status,
      }
    elseif #graph.nodes >= NODE_LIMIT then
      graph.truncated = true
      graph.edges[#graph.edges + 1] = {
        from = 1,
        to = nil,
        module = name,
        line = dependency.line,
        relation = "node_limit",
        status = "uncertain",
      }
    else
      local child_ctx = copy_context(ctx, name, false)
      local child_resolution = resolver.resolve(child_ctx, adapter)
      local child_status = node_status(child_resolution)
      local target = #graph.nodes + 1
      if child_resolution.fatal ~= nil then
        graph.truncated = true
        graph.edges[#graph.edges + 1] = {
          from = 1,
          to = nil,
          module = name,
          line = dependency.line,
          relation = "inspection_error",
          status = "uncertain",
        }
      else
        graph.nodes[target] = direct_node(target, name, 1, child_resolution)
        ids[name] = target
        graph.edges[#graph.edges + 1] = {
          from = 1,
          to = target,
          module = name,
          line = dependency.line,
          relation = "new",
          status = child_status,
        }
      end
    end
  end
  return graph
end

local function eligible_source(resolution)
  return resolution.selected_kind == "selected"
    and type(resolution.selected) == "table"
    and resolution.selected.stage == "lua"
end

local function scan_child(ctx, resolution, adapter, runtime)
  if not eligible_source(resolution) then return nil end
  local child_ctx = copy_context(ctx, resolution.name, true)
  local child_report = rules.diagnose(child_ctx, resolution, adapter, runtime)
  return child_report.source_analysis
end

local function reaches(outgoing, start, target)
  local seen, pending = { [start] = true }, { start }
  while #pending > 0 do
    local node = table.remove(pending)
    if node == target then return true end
    for _, next_node in ipairs(outgoing[node] or {}) do
      if not seen[next_node] then
        seen[next_node] = true
        pending[#pending + 1] = next_node
      end
    end
  end
  return false
end

local function build_recursive(ctx, root_resolution, adapter, root_report, runtime, depth_limit)
  local root_analysis = root_report.source_analysis
  local graph = {
    method = "bounded-literal-call-recursive-static-resolution",
    complete = false,
    truncated = type(root_analysis) == "table" and root_analysis.truncated == true or false,
    depth = depth_limit,
    limits = {
      nodes = NODE_LIMIT,
      edges = EDGE_LIMIT,
      child_source_scans = CHILD_SOURCE_SCAN_LIMIT,
    },
    source_scans = 0,
    nodes = { recursive_node(1, ctx.name, 0, root_resolution,
      analysis_scan_status(root_analysis)) },
    edges = {},
    limitations = {
      "Only bounded literal require-call evidence from compiler-accepted Lua source is followed.",
      "Conditional calls, local shadowing, aliases, computed names, and runtime-only dependencies may be missed.",
      "Custom searchers and application initialization are not invoked or modeled.",
      "Each dependency is resolved using the fresh-stock resolver; a candidate is not proof of a successful load.",
      "Child source scans use the target compiler in compile-only mode; module chunks are not invoked.",
      "The graph stops at the requested depth or its node, edge, and child-source budgets.",
    },
  }
  if type(root_analysis) ~= "table" or root_analysis.status ~= "partial" then
    return graph
  end

  local ids = { [ctx.name] = 1 }
  local analyses = { [1] = root_analysis }
  local outgoing = { [1] = {} }
  local current = 1
  local stopped = false
  while current <= #graph.nodes and not stopped do
    local from_node = graph.nodes[current]
    local analysis = analyses[current]
    if from_node.depth < depth_limit and type(analysis) == "table"
      and analysis.status == "partial" then
      for _, dependency in ipairs(analysis.literal_requires) do
        if #graph.edges >= EDGE_LIMIT then
          graph.truncated = true
          stopped = true
          break
        end
        local name = dependency.module
        local known = ids[name]
        if known ~= nil then
          graph.edges[#graph.edges + 1] = {
            from = current,
            to = known,
            module = name,
            line = dependency.line,
            relation = reaches(outgoing, known, current) and "cycle" or "shared",
            status = graph.nodes[known].status,
          }
          outgoing[current][#outgoing[current] + 1] = known
        elseif #graph.nodes >= NODE_LIMIT then
          graph.truncated = true
          graph.edges[#graph.edges + 1] = {
            from = current,
            to = nil,
            module = name,
            line = dependency.line,
            relation = "node_limit",
            status = "uncertain",
          }
        else
          local child_ctx = copy_context(ctx, name, true)
          local child_resolution = resolver.resolve(child_ctx, adapter)
          if child_resolution.fatal ~= nil then
            graph.truncated = true
            graph.edges[#graph.edges + 1] = {
              from = current,
              to = nil,
              module = name,
              line = dependency.line,
              relation = "inspection_error",
              status = "uncertain",
            }
          else
            local target = #graph.nodes + 1
            local target_depth = from_node.depth + 1
            local child_analysis
            local child_scan_status = "not-applicable"
            if target_depth >= depth_limit then
              if eligible_source(child_resolution) then
                child_scan_status = "depth-limit"
              end
            elseif eligible_source(child_resolution) then
              if graph.source_scans >= CHILD_SOURCE_SCAN_LIMIT then
                child_scan_status = "limit"
                graph.truncated = true
              else
                graph.source_scans = graph.source_scans + 1
                child_analysis = scan_child(ctx, child_resolution, adapter, runtime)
                child_scan_status = analysis_scan_status(child_analysis)
                if child_analysis ~= nil and child_analysis.truncated == true then
                  graph.truncated = true
                end
              end
            end
            graph.nodes[target] = recursive_node(target, name, target_depth,
              child_resolution, child_scan_status)
            ids[name] = target
            outgoing[target] = {}
            outgoing[current][#outgoing[current] + 1] = target
            analyses[target] = child_analysis
            graph.edges[#graph.edges + 1] = {
              from = current,
              to = target,
              module = name,
              line = dependency.line,
              relation = "new",
              status = graph.nodes[target].status,
            }
          end
        end
      end
    end
    current = current + 1
  end
  return graph
end

function M.build(ctx, root_resolution, adapter, root_report, runtime, depth_limit, recursive)
  if recursive ~= true then
    return build_direct(ctx, root_resolution, adapter, root_report)
  end
  if type(depth_limit) ~= "number" or depth_limit < 1 or depth_limit > MAX_DEPTH
    or depth_limit ~= math.floor(depth_limit) then
    error("dependency graph depth is outside the supported range")
  end
  return build_recursive(ctx, root_resolution, adapter, root_report, runtime, depth_limit)
end

return M
