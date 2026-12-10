local diagnostics = dofile(arg[1] .. "/src/diagnostics.lua")

return {
  name = "property 25: context snapshot redaction is deterministic and non-mutating",
  run = function(pbt)
    pbt.check("prop25_context_redaction", { pbt.int(1, 1000000) }, 100,
      function(suffix)
        local prefix = "/private/user" .. tostring(suffix)
        local module_name = "private_module_" .. tostring(suffix)
        local environment = { LUA_PATH = false, LUA_CPATH = false }
        for minor = 1, 5 do
          environment["LUA_PATH_5_" .. minor] = false
          environment["LUA_CPATH_5_" .. minor] = false
        end
        local snapshot = assert(diagnostics.snapshot_context({
          cwd = prefix .. "/project", environment = environment,
        }))
        snapshot.package.path = prefix .. "/project/?.lua"
        snapshot.package.loaded[#snapshot.package.loaded + 1] = {
          name = module_name, value_type = "table", truthy = true,
        }
        local before = assert(diagnostics.encode_snapshot(snapshot))
        local redacted = assert(diagnostics.redact_snapshot(snapshot, {
          path_prefixes = { prefix },
        }))
        local first = assert(diagnostics.encode_snapshot(redacted))
        local second = assert(diagnostics.encode_snapshot(assert(
          diagnostics.redact_snapshot(snapshot, { path_prefixes = { prefix } }))))
        assert(first == second, "redaction output must be deterministic")
        assert(not first:find(prefix, 1, true), "redacted output retained its path prefix")
        assert(not first:find(module_name, 1, true), "redacted output retained its module name")
        assert(first:find("<redacted-path-1>", 1, true) ~= nil)
        assert(first:find("<module-", 1, true) ~= nil)
        assert(assert(diagnostics.encode_snapshot(snapshot)) == before,
          "redaction mutated its input snapshot")
        local decoded = assert(diagnostics.decode_snapshot(first))
        assert(decoded.redacted == true)
        local placeholder_found = false
        for _, entry in ipairs(decoded.package.loaded) do
          if entry.name:find("<module-", 1, true) == 1 then placeholder_found = true end
        end
        assert(placeholder_found, "loaded module names need stable placeholders")
      end)
  end,
}
