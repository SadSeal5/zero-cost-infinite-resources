local enable_solid = settings.startup["zcir-infinite-solid-ores"].value
local enable_fluids = settings.startup["zcir-infinite-fluids"].value
local prevent_depletion = settings.startup["zcir-prevent-depletion"].value
local min_yield_percent = math.min(100, math.max(1, settings.startup["zcir-minimum-yield"].value))
local solid_normal = settings.startup["zcir-solid-ore-normal"].value
local fluid_normal = settings.startup["zcir-fluid-normal"].value
local blacklist_str = settings.startup["zcir-resource-blacklist"] and settings.startup["zcir-resource-blacklist"].value or ""

-- Must match the default_value entries in settings.lua.
local DEFAULT_SOLID_NORMAL = 1000
local DEFAULT_FLUID_NORMAL = 300000
local DEFAULT_MIN_YIELD = 100

local blacklist = {}
for entry in string.gmatch(blacklist_str, "([^,%s;'\"\\]+)") do
  blacklist[string.lower(entry)] = true
end

local function is_resource_fluid(resource)
  if resource.category == "basic-fluid" then
    return true
  end
  local minable = resource.minable
  if minable then
    if minable.result and data.raw.fluid and data.raw.fluid[minable.result] then
      return true
    end
    if minable.results then
      for _, product in pairs(minable.results) do
        local prod_name = product.name or product[1]
        local prod_type = product.type or "item"
        if prod_type == "fluid" or (prod_name and data.raw.fluid and data.raw.fluid[prod_name] ~= nil) then
          return true
        end
      end
    end
  end
  return false
end

if data.raw.resource then
  for name, resource in pairs(data.raw.resource) do
    if resource.minable and not blacklist[string.lower(name)] then
      local is_fluid = is_resource_fluid(resource)
      if (is_fluid and enable_fluids) or (not is_fluid and enable_solid) then
        local was_infinite = resource.infinite
        resource.infinite = true
        local default_normal = is_fluid and fluid_normal or solid_normal
        -- Native infinite resources keep their own baselines unless the user
        -- moved the matching setting away from its default.
        local normal_overridden = not was_infinite
          or not resource.normal
          or (is_fluid and fluid_normal ~= DEFAULT_FLUID_NORMAL)
          or (not is_fluid and solid_normal ~= DEFAULT_SOLID_NORMAL)
        if normal_overridden then
          resource.normal = default_normal
        end
        local calculated_min = math.max(1, math.floor(resource.normal * (min_yield_percent / 100)))
        -- A new normal invalidates any preserved minimum, so recompute it too.
        if normal_overridden or not resource.minimum or min_yield_percent ~= DEFAULT_MIN_YIELD then
          resource.minimum = calculated_min
        end
        if resource.minimum > resource.normal then
          resource.minimum = resource.normal
        end
        if prevent_depletion then
          resource.infinite_depletion_amount = 0
        end
        if resource.stage_counts and not is_fluid and #resource.stage_counts > 0 then
          local num_stages = #resource.stage_counts
          local stage_counts = {}
          for i = 1, num_stages do
            stage_counts[i] = math.floor(resource.normal * ((num_stages - i + 1) / num_stages))
          end
          resource.stage_counts = stage_counts
        end
      end
    end
  end
end

