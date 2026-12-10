local elf = require("elf")
local util = require("util")
local M = {}

local MAX_OBJECTS, MAX_EDGES, MAX_PROBES, MAX_DEPTH = 10, 48, 32, 3
local MAX_FILE, MAX_DIRS, MAX_SYMBOLS = 64 * 1024 * 1024, 16, 128

local function same_file(a, b)
  return b and a.kind == "regular" and b.kind == "regular" and b.readable
    and a.identity ~= nil and a.identity == b.identity and a.size == b.size
end

local function usable(class)
  return class and class.kind == "regular" and class.readable and class.identity
    and type(class.size) == "number" and class.size >= 0 and class.size <= MAX_FILE
end

local function parse_cache(output)
  if type(output) ~= "string" or #output > 262144 then return nil end
  local count = tonumber(output:match("^(%d+) libs found in cache "))
  if not count or count > 4096 then return nil end
  local index, parsed = {}, 0
  for line in output:gmatch("[^\n]+") do
    if line:sub(1, 1) == "\t" then
      local name, path = line:match("^\t(%S+) %([^\r\n]*%) => (/.*)$")
      if not name or #name > 4096 or #path > 4096 or path:find("[%z\1-\31\127]") then return nil end
      local paths = index[name] or {}
      if #paths <= 4 then paths[#paths + 1] = path end
      index[name] = paths
      parsed = parsed + 1
    end
  end
  if parsed == count then return index end
end
M.parse_cache = parse_cache

function M.build(ctx, resolution, adapter, self_id, environment, redact)
  local report = { kind = "native-dependencies", schema_version = 2, status = "unavailable",
    model = "static-candidates", redacted = not not redact, objects = {}, edges = {},
    symbols = {}, limits = {} }
  local limitations = {}
  local function limit(text)
    if not limitations[text] then
      limitations[text] = true
      report.limits[#report.limits + 1] = text
    end
  end
  local root = resolution.winner
  if not root and resolution.selected_kind == "candidate_unconfirmed" then
    root = resolution.root_candidates and resolution.root_candidates[1]
  end
  if not root or (root.stage ~= "c" and root.stage ~= "croot") then
    report.status = resolution.first_uninspectable and "unavailable" or "not_applicable"
    limit("no native filesystem candidate established")
    return report
  end
  if resolution.selected_kind == "provisional" or root.stage == "croot" then
    limit("root is a provisional native candidate")
  end

  local labels, counts = {}, {}
  local function label(group, raw)
    if not redact or not raw then return raw end
    labels[group] = labels[group] or {}
    if not labels[group][raw] then
      counts[group] = (counts[group] or 0) + 1
      labels[group][raw] = "<" .. group .. "-" .. counts[group] .. ">"
    end
    return labels[group][raw]
  end
  local queue, seen = {}, {}
  local function add_object(path, class, depth, inherited, parent)
    local id = #report.objects + 1
    report.objects[id] = { id = id, path = label("file", path), state = "uninspected" }
    queue[id] = { path = path, class = class, depth = depth, inherited = inherited,
      parent = parent, id = id }
    if class and class.identity then seen[class.identity] = id end
    return id
  end
  add_object(root.path, root.class, 0, {})
  local wanted = { [resolution.entry_point] = true }
  if resolution.fallback_entry_point then wanted[resolution.fallback_entry_point] = true end
  if resolution.bytecode_entry_point then wanted[resolution.bytecode_entry_point] = true end
  local probes = 0
  local cwd, cache
  local function edge(node, needed, kind, source, state, path)
    if #report.edges >= MAX_EDGES then limit("edge limit"); return nil end
    local e = { from = node.id, needed = label("library", needed), kind = kind,
      source = source, state = state, path = label("file", path) }
    report.edges[#report.edges + 1] = e
    return e
  end
  local function add_symbol(node, row)
    local role = row.ndx == "UND" and "import" or "definition"
    if role == "definition" and not ((row.bind == "GLOBAL" or row.bind == "WEAK"
        or row.bind == "UNIQUE") and (row.vis == "DEFAULT" or row.vis == "PROTECTED")) then return end
    if #report.symbols == MAX_SYMBOLS then limit("symbol limit"); return end
    report.symbols[#report.symbols + 1] = { object = node.id, name = label("symbol", row.name),
      role = role, binding = ({ GLOBAL=true, WEAK=true, UNIQUE=true, LOCAL=true })[row.bind]
        and row.bind or "other", version = label("version", row.version),
      type = ({ FUNC=true, IFUNC=true, OBJECT=true, NOTYPE=true, TLS=true })[row.type]
        and row.type or "other" }
  end
  local function directories(raw, origin, source, env)
    local dirs = {}
    if raw == nil or raw == "" then return dirs end
    if #raw > 4096 then limit("search path byte limit"); return dirs end
    if env then raw = raw:gsub(";", ":") end
    local count = 0
    for item in (raw .. ":"):gmatch("(.-):") do
      count = count + 1
      if count > MAX_DIRS then limit("search directory limit"); break end
      local path = elf.expand_origin(item, origin)
      if path and path:sub(1, 1) == "/" and not path:find("[%z\1-\31\127]") then
        dirs[#dirs + 1] = { path = path, source = source }
      else limit("relative, empty or unsupported-token search component omitted") end
    end
    return dirs
  end
  local env_dirs = directories(environment, nil, "environment", true)
  local function probe(node, name, kind, candidate, inherited)
    local e = edge(node, name, kind, candidate.source, "limited", candidate.path)
    if not e then return false end
    if probes >= MAX_PROBES then limit("candidate probe limit"); return false end
    probes = probes + 1
    local class = adapter:classify(candidate.path)
    if usable(class) then
      local existing = seen[class.identity]
      if existing then
        e.to, e.state = existing, "seen"
        local p = node
        while p do
          if p.id == existing then e.state = "cycle"; break end
          p = p.parent
        end
        limit("repeated identities not expanded through alternative search contexts")
      elseif #report.objects < MAX_OBJECTS then
        e.state, e.to = "candidate", add_object(candidate.path, class, node.depth + 1, inherited, node)
      else limit("object limit") end
    elseif class and class.kind == "missing" then e.state = "missing"
    else e.state = "uninspected"; limit("unreadable, unidentified or oversized object") end
    return true
  end

  local function macho_path(name, loader, executable)
    if name:sub(1, 1) == "/" then return name, "pathname" end
    for _, pair in ipairs({ { "@loader_path", loader, "loader_path" },
                             { "@executable_path", executable, "executable_path" } }) do
      local token = pair[1]
      if pair[2] and (name == token or name:sub(1, #token + 1) == token .. "/") then
        return pair[2]:gsub("/$", "") .. name:sub(#token + 1), pair[3]
      end
    end
  end

  local function foreign(node, info)
    local object = report.objects[node.id]
    object.format, object.state = info.format, "inspected"
    object.install_name, object.targets = label("library", info.install_name), info.targets
    if info.export_limit then limit("PE forwarded-export evidence unavailable or limited") end
    if info.forwarders then
      object.forwarders = {}
      for _, f in ipairs(info.forwarders) do
        object.forwarders[#object.forwarders + 1] = { symbol = label("symbol", f.symbol),
          target = label("forwarder", f.target) }
      end
    end
    if node.id == 1 then report.status = "inspected" end
    local app_dir, loader, rpaths = nil, nil, {}
    if info.format == "Mach-O" then
      app_dir = elf.absolute_directory(ctx.executable)
      loader = elf.absolute_directory(node.path)
      if not loader and adapter.cwd then
        if cwd == nil then cwd = adapter:cwd(node.path) or false end
        if cwd and cwd:sub(1, 1) == "/" then loader = elf.absolute_directory(cwd .. "/" .. node.path) end
      end
      local have = {}
      local function remember(path, source)
        if not path then limit("relative or unsupported Mach-O rpath omitted")
        elseif not have[path] then
          if #rpaths >= MAX_DIRS then limit("search directory limit"); return end
          have[path] = true
          rpaths[#rpaths + 1] = { path = path, source = source }
        end
      end
      for _, dep in ipairs(info.dependencies) do
        if dep.kind == "rpath" then remember(macho_path(dep.name, loader, app_dir), "image_rpath") end
      end
      for _, item in ipairs(node.inherited) do remember(item.path, "ancestor_rpath") end
      limit("dyld candidates only; executable rpaths, shared cache, platform policy and actual load order not established")
    else
      local executable = ctx.executable or ""
      if executable:match("^[a-zA-Z]:[/\\]") then app_dir = executable:match("^(.*)[/\\]") end
      limit("PE application-directory candidates only; KnownDLLs, activation contexts, API-set hosts and process search policy not inspected")
    end

    for _, dep in ipairs(info.dependencies) do
      if #report.edges >= MAX_EDGES then limit("edge limit"); break end
      local candidates, source, state = {}, "declaration", "unresolved"
      if dep.kind == "rpath" then
        state = "declared"
      elseif node.depth >= MAX_DEPTH then
        state = "limited"; limit("depth limit")
      elseif info.format == "Mach-O" then
        local suffix = dep.name:match("^@rpath/(.+)$")
        if suffix then
          for _, item in ipairs(rpaths) do
            candidates[#candidates + 1] = { path = item.path:gsub("/$", "") .. "/" .. suffix, source = item.source }
          end
        else
          local path, how = macho_path(dep.name, loader, app_dir)
          if path then candidates[1] = { path = path, source = how } end
        end
      else
        local lower = dep.name:lower()
        if lower:match("^api%-[%w%-]+%-l%d+%-%d+%-%d+%.dll$") or lower:match("^ext%-[%w%-]+%-l%d+%-%d+%-%d+%.dll$") then
          source, state = "api_set_name", "contract_name"
        elseif app_dir and not dep.name:find("[/\\:*?\"<>|%z\1-\31]")
            and dep.name ~= "." and dep.name ~= ".." then
          candidates[1] = { path = app_dir .. "\\" .. dep.name, source = "application_directory" }
        end
      end
      if #candidates == 0 then edge(node, dep.name, dep.kind, source, state) end
      for _, candidate in ipairs(candidates) do
        if #candidate.path > 4096 then
          edge(node, dep.name, dep.kind, candidate.source, "limited"); limit("candidate path byte limit")
        elseif not probe(node, dep.name, dep.kind, candidate, rpaths) then break end
      end
    end
  end

  local function inspect(node)
    local object, cl = report.objects[node.id], node.class
    if not usable(cl) then limit("unreadable, unidentified or oversized object"); return end
    local id = elf.identify(adapter:read_header(node.path))
    if id.kind == "not_elf" and adapter.foreign_dependencies then
      local info = adapter:foreign_dependencies(node.path)
      if not info or not same_file(cl, adapter:classify(node.path)) then
        limit("portable dependency metadata unavailable"); return
      end
      foreign(node, info)
      return
    end
    if id.kind ~= "ok" then limit("unrecognized or unavailable ELF header"); return end
    object.format = "ELF"
    if not self_id or self_id.kind ~= "ok" then limit("target ELF identity unavailable"); return end
    local comparison = elf.compare_identity(id, self_id)
    if not comparison.matches or not comparison.is_dyn then
      if same_file(cl, adapter:classify(node.path)) then object.state = "incompatible"
      else limit("object changed during inspection") end
      return
    end
    local parsed = elf.parse_dynamic(adapter:readelf_dynamic(node.path))
    if not parsed.ok or not parsed.has_dynamic then limit("dynamic metadata unavailable"); return end
    local table_ = elf.parse_dynsyms(adapter:readelf_dynsyms(node.path), wanted, node.id == 1 and 32 or nil)
    if not same_file(cl, adapter:classify(node.path)) then
      limit("object changed during inspection"); return
    end
    object.state, object.soname = "inspected", label("library", parsed.soname)
    object.nodeflib = parsed.nodeflib
    if node.id == 1 then report.status = "inspected" end
    if not table_.ok then limit("dynamic symbols unavailable")
    else
      if table_.limited then limit("root import limit") end
      for _, row in ipairs(table_.rows) do
        if node.id == 1 or row.ndx ~= "UND" then add_symbol(node, row) end
        if node.id == 1 and row.ndx == "UND" then wanted[row.name] = true end
      end
    end

    local origin = elf.absolute_directory(node.path)
    if not origin and adapter.cwd then
      if cwd == nil then cwd = adapter:cwd(node.path) or false end
      if cwd and cwd:sub(1, 1) == "/" then origin = elf.absolute_directory(cwd .. "/" .. node.path) end
    end
    local dirs, inherited = {}, {}
    local function append(to, items)
      for _, item in ipairs(items) do
        if #to == MAX_DIRS then limit("search directory limit"); return end
        to[#to + 1] = item
      end
    end
    if #parsed.runpath == 0 and #parsed.rpath == 1 then
      local own = directories(parsed.rpath[1], origin, "rpath")
      append(dirs, own)
      for _, item in ipairs(own) do
        inherited[#inherited + 1] = { path = item.path, source = "ancestor_rpath" }
      end
    elseif #parsed.runpath == 0 and #parsed.rpath > 1 then limit("repeated path tags omitted") end
    append(inherited, node.inherited)
    if #parsed.runpath == 0 then append(dirs, node.inherited) end
    append(dirs, env_dirs)
    if cache == nil and #parsed.needed > 0 and not parsed.nodeflib then
      cache = adapter.loader_cache and parse_cache(adapter:loader_cache(node.path)) or false
    end
    if #parsed.runpath == 1 then append(dirs, directories(parsed.runpath[1], origin, "runpath"))
    elseif #parsed.runpath > 1 then limit("repeated path tags omitted") end

    for _, name in ipairs(parsed.needed) do
      if #report.edges >= MAX_EDGES then limit("edge limit"); break end
      if node.depth >= MAX_DEPTH then
        edge(node, name, "needed", "declaration", "limited"); limit("depth limit")
      else
        local candidates = {}
        if name:find("[/$]") then
          local path = elf.expand_origin(name, origin)
          if path and path:sub(1, 1) == "/" then
            candidates[1] = { path = path, source = "pathname" }
          else limit("relative or unsupported-token dependency omitted") end
        else
          local paths = {}
          for _, item in ipairs(dirs) do
            local path = item.path:gsub("/$", "") .. "/" .. name
            if #path > 4096 then limit("candidate path byte limit")
            elseif not paths[path] then
              candidates[#candidates + 1] = { path = path, source = item.source }
              paths[path] = true
            end
          end
          if parsed.nodeflib then limit("cache omitted for NODEFLIB object")
          elseif not cache then limit("glibc loader cache unavailable or limited")
          else
            for i, path in ipairs(cache[name] or {}) do
              if i > 4 then limit("cache candidates per name limit"); break end
              if not paths[path] then
                candidates[#candidates + 1] = { path = path, source = "glibc_cache" }
                paths[path] = true
              end
            end
          end
        end
        if #candidates == 0 then edge(node, name, "needed", "declaration", "unresolved") end
        for _, candidate in ipairs(candidates) do
          if not probe(node, name, "needed", candidate, inherited) then break end
        end
      end
    end
  end
  local index = 1
  while queue[index] do inspect(queue[index]); index = index + 1 end
  if report.objects[1].format == "ELF" then
    if report.status == "inspected" and ctx.executable then
      local path = ctx.executable
      local class = adapter:classify(path)
      if usable(class) and #report.objects < MAX_OBJECTS then
        local parsed = elf.parse_dynsyms(adapter:readelf_dynsyms(path), wanted)
        if parsed.ok and same_file(class, adapter:classify(path)) then
          local target = { id = #report.objects + 1, format = "ELF", state = "interpreter_symbols",
            path = label("file", path) }
          report.objects[target.id] = target
          for _, row in ipairs(parsed.rows) do
            if row.ndx ~= "UND" then add_symbol(target, row) end
          end
        else limit("requested interpreter symbol table unavailable") end
      else limit("requested interpreter symbol inspection limited") end
    end
    limit("conditional glibc candidates; defaults, hwcaps selection, namespaces, secure execution and actual bindings not established")
  end
  return report
end

local array_keys = { forwarders = true, targets = true, objects = true, symbols = true, edges = true, limits = true }
local function encode(v, key)
  if type(v) == "string" then return '"' .. util.json_escape(v) .. '"' end
  if type(v) ~= "table" then return tostring(v) end
  local parts = {}
  if array_keys[key] then
    for i, x in ipairs(v) do parts[i] = encode(x) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys)
  for i, k in ipairs(keys) do parts[i] = encode(k) .. ":" .. encode(v[k], k) end
  return "{" .. table.concat(parts, ",") .. "}"
end

function M.render(report, format)
  if format == "json" then return encode(report) .. "\n" end
  local lines = { "Native dependency candidates: " .. report.status .. " (static; nothing loaded)" }
  local display = util.to_display
  for _, o in ipairs(report.objects) do
    lines[#lines + 1] = ("  [%d] %s: %s"):format(o.id, display(o.path), o.state)
    for _, f in ipairs(o.forwarders or {}) do
      lines[#lines + 1] = "    forwarded export: " .. display(f.symbol) .. " -> " .. display(f.target)
    end
    if o.install_name then lines[#lines + 1] = "    install name: " .. display(o.install_name) end
    for _, target in ipairs(o.targets or {}) do
      lines[#lines + 1] = "    platform " .. target.platform .. ", minimum " .. target.minimum .. ", SDK " .. target.sdk
    end
  end
  for _, e in ipairs(report.edges) do
    lines[#lines + 1] = ("  [%d] %s %s: %s (%s)%s%s"):format(e.from, e.kind, display(e.needed),
      e.state, e.source, e.path and (" " .. display(e.path)) or "", e.to and (" -> [" .. e.to .. "]") or "")
  end
  for _, s in ipairs(report.symbols) do
    lines[#lines + 1] = ("  [%d] %s %s %s %s%s"):format(s.object, s.role, s.binding, s.type,
      display(s.name), s.version and display(s.version) or "")
  end
  for _, text in ipairs(report.limits) do lines[#lines + 1] = "  Limit: " .. text end
  return table.concat(lines, "\n") .. "\n"
end

return M
