local rules = require("rules")

local function reference(est, prov, proven, no_match, relevant, uncertain, unknown)
  if est == 1 then prov = 0 end
  if proven == 1 and est == 1 and relevant == 0 then return "blocked" end
  if no_match == 1 and relevant == 0 then return "blocked" end
  if prov == 1 or uncertain == 1 or unknown == 1 or relevant == 1 then
    return "uncertain"
  end
  return "located"
end

return {
  name = "property 22: outcome classifier is total and respects precedence",
  run = function()
    local checked = 0
    for est = 0, 1 do
      for prov = 0, 1 do
        for proven = 0, 1 do
          for no_match = 0, 1 do
            for relevant = 0, 1 do
              for uncertain = 0, 1 do
                for unknown = 0, 1 do
                  local selection = est == 1 and "established"
                    or (prov == 1 and "provisional" or nil)
                  local actual = rules.outcome_of({
                    selection = selection,
                    proven_failure = proven == 1,
                    no_match = no_match == 1,
                    has_relevant_limit = relevant == 1,
                    has_uncertain_finding = uncertain == 1,
                    unknown_symbols = unknown == 1,
                  })
                  local expected = reference(est, prov, proven, no_match,
                    relevant, uncertain, unknown)
                  assert(actual == expected,
                    table.concat({ est, prov, proven, no_match, relevant,
                      uncertain, unknown }, ",") .. " -> " .. actual)
                  assert(actual == "located" or actual == "blocked"
                    or actual == "uncertain")
                  checked = checked + 1
                end
              end
            end
          end
        end
      end
    end
    assert(checked == 128, "exhaustive outcome space was not covered")
  end,
}
