local native = require("native_graph")
local elf = require("elf")
local header = "\127ELF\2\1\1" .. string.rep("\0", 9) .. "\3\0\62\0"

local function dynamic(names)
  local rows = { "Dynamic section at offset 0x100 contains " .. (#names + 1) .. " entries:",
                 " 0x1d (RUNPATH) Library runpath: [$ORIGIN]" }
  for _, name in ipairs(names) do rows[#rows + 1] = " 0x01 (NEEDED) Shared library: [" .. name .. "]" end
  return { ok = true, output = table.concat(rows, "\n") }
end

local function graph(map, opts)
  opts = opts or {}
  local function regular(path)
    return { kind = "regular", identity = path, size = 24, readable = true }
  end
  local adapter = {
    classify = function(_, path)
      if path == "/g/unstable" then return regular("/g/replaced") end
      return map[path] and regular(path) or { kind = "missing" }
    end,
    read_header = function() return header end,
    readelf_dynamic = function(_, path) return dynamic(map[path]) end,
    readelf_dynsyms = function()
      return { ok = true, output = "Symbol table '.dynsym' contains 1 entries:\n"
        .. " Num: Value Size Type Bind Vis Ndx Name\n"
        .. " 0: 00000000 0 NOTYPE LOCAL DEFAULT UND\n" }
    end,
    loader_cache = function() return opts.cache end,
  }
  local path = opts.root or "/g/root"
  return native.build({}, { entry_point = "luaopen_root",
    winner = { class = regular(path), stage = "c", path = path } },
    adapter, elf.identify(header), opts.environment, false)
end

return function(T, eq)
  T.test("Native graph depth and shared-object caps", function()
    local chain = graph({ ["/g/root"] = { "a" }, ["/g/a"] = { "b" }, ["/g/b"] = { "c" },
      ["/g/c"] = { "beyond" } })
    eq(#chain.objects, 4); eq(chain.edges[4].state, "limited")
    local names, map = {}, {}
    for i = 1, 60 do
      names[i] = "n" .. i
      map["/g/" .. names[i]] = {}
    end
    map["/g/root"] = names
    local broad = graph(map)
    eq(#broad.objects, 10); eq(#broad.edges, 48)
    local limited = {}; for _, why in ipairs(broad.limits) do limited[why] = true end
    assert(limited["object limit"] and limited["edge limit"] and limited["candidate probe limit"])
  end)

  T.test("Cache paths are candidates, not lib selection", function()
    local cache = "2 libs found in cache `/etc/ld.so.cache'\n"
      .. "\tdep.so (libc6,x86-64) => /shared/dep.so\n\tdep.so (libc6) => /other/dep.so\n"
    local parsed = assert(native.parse_cache(cache))
    eq(#parsed["dep.so"], 2); eq(native.parse_cache(cache:sub(1, -20)), nil)
    local report = graph({ ["/g/root"] = { "dep.so" }, ["/shared/dep.so"] = {} }, { cache = cache })
    eq(report.edges[1].state, "missing")
    eq(report.edges[2].source, "glibc_cache"); eq(report.edges[2].state, "candidate")
    eq(report.edges[3].state, "missing")
    local unstable = graph({ ["/g/unstable"] = { "dep.so" } }, { root = "/g/unstable" })
    eq(unstable.status, "unavailable"); eq(#unstable.edges, 0)
  end)

  T.test("Default symbol version is an ordinary named export", function()
    local row = { ndx = "2", bind = "WEAK", vis = "PROTECTED", type = "FUNC", version = "@@LATEST" }
    eq(elf.is_public_entry(row), true)
    row.version = "@OLDER"; eq(elf.is_public_entry(row), false)
    row.version = nil; row.vis = "HIDDEN"; eq(elf.is_public_entry(row), false)
    local primary = { name = "luaopen_a", ndx = "2", bind = "GLOBAL", vis = "DEFAULT", type = "OBJECT" }
    local fallback = { name = "luaopen_b", ndx = "2", bind = "GLOBAL", vis = "DEFAULT", type = "FUNC" }
    eq(elf.find_entry({primary, fallback}, primary.name, fallback.name).status, "unusual")
  end)

  local function foreign(format, root, exe, files, redact)
    local function classify(path)
      return files[path] and { kind = "regular", identity = path, size = 64, readable = true }
        or { kind = "missing" }
    end
    local adapter = {
      classify = function(_, path) return classify(path) end,
      read_header = function() return format == "PE" and "MZ" or "macho" end,
      foreign_dependencies = function(_, path)
        local data = files[path]
        data.format = format
        return data
      end,
    }
    return native.build({ executable = exe }, { entry_point = "luaopen_demo",
      winner = { path = root, stage = "c", class = classify(root) } }, adapter, nil, nil, redact)
  end

  T.test("Mach-O install names use the path of the image declaring the rpath", function()
    local root, exe = "/app/mod/demo.so", "/app/bin/lua"
    local files = {
      [root] = { dependencies = {
        { kind = "rpath", name = "@loader_path/private" },
        { kind = "load", name = "@rpath/middle.dylib" },
        { kind = "weak_load", name = "@executable_path/weak.dylib" },
      } },
      ["/app/mod/private/middle.dylib"] = {
        install_name = "@rpath/middle.dylib", dependencies = { { kind = "load", name = "@rpath/leaf.dylib" } },
        targets = { { platform = "1", minimum = "12.0.0", sdk = "12.3.0" } } },
      ["/app/mod/private/leaf.dylib"] = { dependencies = { { kind = "load", name = "@loader_path/middle.dylib" } } },
    }
    local r = foreign("Mach-O", root, exe, files, false)
    eq(r.schema_version, 2); eq(r.edges[1].state, "declared")
    eq(r.edges[2].source, "image_rpath"); eq(r.edges[3].path, "/app/bin/weak.dylib")
    eq(r.edges[4].source, "ancestor_rpath"); eq(r.edges[4].path, "/app/mod/private/leaf.dylib")
    eq(r.edges[5].state, "cycle"); eq(r.objects[2].install_name, "@rpath/middle.dylib")
    local clean = native.render(foreign("Mach-O", root, exe, files, true), "json")
    assert(not clean:find("private", 1, true) and not clean:find("middle.dylib", 1, true))
  end)

  T.test("PE contracts, delayed imports and app-directory candidates stay distinct", function()
    local root, exe = [[C:\mods\demo.dll]], [[C:\app\lua.exe]]
    local files = {
      [root] = { forwarders = { { symbol = "luaopen_alias", target = "private.handle" } }, dependencies = {
        { kind = "import", name = "api-ms-win-core-file-l1-2-0.dll" },
        { kind = "delay_import", name = "private.dll" },
        { kind = "import", name = [[other\skip.dll]] },
      } },
      [ [[C:\app\private.dll]] ] = { dependencies = { { kind = "import", name = "second.dll" } } },
    }
    local r = foreign("PE", root, exe, files, false)
    eq(r.edges[1].state, "contract_name"); eq(r.edges[1].path, nil)
    eq(r.edges[2].kind, "delay_import"); eq(r.edges[2].state, "candidate")
    eq(r.edges[2].path, [[C:\app\private.dll]]); eq(r.edges[3].state, "unresolved")
    eq(r.edges[4].state, "missing"); eq(r.edges[4].path, [[C:\app\second.dll]])
    eq(r.objects[1].forwarders[1].target, "private.handle")
    local clean = native.render(foreign("PE", root, exe, files, true), "json")
    assert(not clean:find("luaopen_alias", 1, true) and not clean:find("private", 1, true))
  end)
end
