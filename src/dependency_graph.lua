-- One-level resolution graph for bounded literal require evidence.

local resolver = require("resolver")

local M = {}

local NODE_LIMIT = 32
local EDGE_LIMIT = 64

local function copy_context(ctx, name)
  local child = {}
  for key, value in pairs(ctx) do child[key] = value end
  child.name = name
  child.name_path = resolver.to_path(name, ctx.config.dirsep)
  child.is_dotted = name:find(".", 1, true) ~= nil
  child.root_name = name:match("^([^.]+)")
  child.source_dependencies = false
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

local function node(id, name, depth, resolution)
  return {
    id = id,
    module = name,
    depth = depth,
    status = node_status(resolution),
    selected = selected_copy(resolution),
  }
end

function M.build(ctx, root_resolution, adapter, root_report)
  local graph = {
    method = "bounded-literal-call-static-resolution",
    complete = false,
    truncated = false,
    depth = 1,
    limits = { nodes = NODE_LIMIT, edges = EDGE_LIMIT },
    nodes = { node(1, ctx.name, 0, root_resolution) },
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
      local child_ctx = copy_context(ctx, name)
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
        graph.nodes[target] = node(target, name, 1, child_resolution)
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

return M
