-- Example adapter for caller-supplied Fennel searcher and cache evidence.
-- It does not inspect files, invoke Fennel, or infer unobserved cache state.

local function field(value, key)
  if type(value) ~= "table" then return nil end
  return rawget(value, key)
end

local function identify(input)
  return field(input, "searcher_family") == "fennel"
end

local function inspect(input)
  return {
    module = field(input, "module"),
    searcher_family = "fennel",
    selected_source = field(input, "selected_source"),
    cache_status = field(field(input, "cache"), "status"),
    evidence_source = "caller-supplied",
  }
end

local function cache(input)
  local value = field(input, "cache")
  if type(value) ~= "table" then return { observed = false } end
  return {
    observed = true,
    status = field(value, "status"),
    cache_path = field(value, "path"),
    invalidation_reason = field(value, "invalidation_reason"),
    evidence_source = "caller-supplied",
  }
end

local function findings(input)
  local status = field(field(input, "cache"), "status")
  local finding
  if status == "corrupt" then
    finding = {
      id = "fennel.cache.corrupt",
      severity = "warning",
      message = "The application reported a corrupt Fennel cache entry.",
      action = "Use the application's supported cache invalidation procedure and retry.",
    }
  elseif status == "unavailable" then
    finding = {
      id = "fennel.cache.unavailable",
      severity = "warning",
      message = "The application reported that its Fennel cache is unavailable.",
      action = "Check the cache directory and the application's reported filesystem error.",
    }
  elseif status == "stale" then
    finding = {
      id = "fennel.cache.stale",
      severity = "warning",
      message = "The application reported that the Fennel cache entry is stale.",
      action = "Check whether the cache key covers the source and compilation inputs.",
    }
  end
  if finding == nil then return {} end
  return { finding }
end

return {
  api_version = 1,
  id = "fennel-cache-evidence",
  label = "Fennel searcher and cache evidence",
  semantics = {
    selection = "The application-provided searcher determines resolution order.",
    cache = "Cache status is accepted only as caller-supplied evidence.",
  },
  limitations = {
    "Does not run a Fennel searcher or compiler.",
    "Does not read source files or inspect an arbitrary cache implementation.",
    "Does not verify caller-supplied paths or cache status.",
  },
  identify = identify,
  inspect = inspect,
  cache = cache,
  findings = findings,
}
