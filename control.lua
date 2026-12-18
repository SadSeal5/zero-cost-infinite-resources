local startup = settings.startup
local enable_solid = startup["zcir-infinite-solid-ores"].value
local enable_fluids = startup["zcir-infinite-fluids"].value
local min_yield_percent = math.min(100, math.max(1, startup["zcir-minimum-yield"].value))
-- 0 disables the cap; otherwise it can never sit below the minimum yield.
local max_yield_percent = startup["zcir-maximum-yield"] and startup["zcir-maximum-yield"].value or 0
if max_yield_percent > 0 then
  max_yield_percent = math.max(max_yield_percent, min_yield_percent)
end

local blacklist = {}
do
  local blacklist_str = startup["zcir-resource-blacklist"] and startup["zcir-resource-blacklist"].value or ""
  for entry in string.gmatch(blacklist_str, "([^,%s;'\"\\]+)") do
    blacklist[string.lower(entry)] = true
  end
end

local function is_fluid_resource(prototype)
  if prototype.resource_category == "basic-fluid" then
    return true
  end
  local mineable = prototype.mineable_properties
  if mineable and mineable.products then
    for _, prod in pairs(mineable.products) do
      if prod.type == "fluid" then
        return true
      end
    end
  end
  return false
end

-- Returns the amount cap for a solid infinite resource, or nil when uncapped.
local function get_solid_cap(prototype)
  if max_yield_percent <= 0 then
    return nil
  end
  local normal = prototype.normal_resource_amount or 1000
  return math.max(1, math.floor(normal * (max_yield_percent / 100)))
end

-- Clamps map-generated solid ore amounts so yield (amount / normal) cannot
-- exceed the configured maximum.
local function cap_entity(entity, cap)
  if entity.amount > cap then
    entity.amount = cap
  end
  if entity.initial_amount and entity.initial_amount > cap then
    entity.initial_amount = cap
  end
end

local function is_managed_solid(entity)
  local prototype = entity.prototype
  return prototype.infinite_resource
    and not blacklist[string.lower(entity.name)]
    and not is_fluid_resource(prototype)
end

local PREFIX = "[Zero-Cost Infinite Resources] "
local HELP_MSG = PREFIX .. "Usage: /refill-infinite-resources [<radius 1-1000> | surface [<surface_name>] | <surface_name> | all] (console/headless requires explicit parameters)"
local NO_GROUND_MSG = PREFIX .. "Space platforms do not have ground resource patches."
local CHUNK_SIZE = 32
-- Per-tick budget for background scans, so large sweeps never freeze the game.
local CHUNKS_PER_TICK = 64
local ENTITIES_PER_TICK = 20000

-- Sends a message to the calling player, or to stdout, RCON and the log when
-- the command came from the server console. `rcon.print` only reaches the
-- caller while the command handler is still running.
local function reply(player, msg)
  if player and player.valid then
    player.print(msg)
  else
    print(msg)
    if rcon then rcon.print(msg) end
    log(msg)
  end
end

local function get_player_ground_surface(player)
  local surface = player.surface
  if surface and surface.platform and player.physical_surface and not player.physical_surface.platform then
    surface = player.physical_surface
  end
  return surface
end

local function get_default_headless_surface()
  local target = game.surfaces[1]
  if not target or target.platform then
    local candidates = {}
    for _, s in pairs(game.surfaces) do
      if not s.platform then
        table.insert(candidates, s)
      end
    end
    table.sort(candidates, function(a, b) return a.index < b.index end)
    target = candidates[1]
  end
  return target
end

local function find_surface_by_name(name)
  return game.surfaces[name] or game.surfaces[string.lower(name)]
end

-- Refills or caps one resource entity. Idempotent, so an entity that overlaps
-- two chunks is safe to visit twice: only real changes are counted.
local function refill_entity(entity, job)
  if not (entity.valid and entity.prototype.infinite_resource and not blacklist[string.lower(entity.name)]) then
    return
  end
  if job.radius then
    local pos = entity.position
    local dx, dy = pos.x - job.center.x, pos.y - job.center.y
    if dx * dx + dy * dy > job.radius * job.radius then
      return
    end
  end
  local is_fluid = is_fluid_resource(entity.prototype)
  if not ((is_fluid and enable_fluids) or (not is_fluid and enable_solid)) then
    return
  end
  local normal = entity.prototype.normal_resource_amount or 1000
  local target = math.max(entity.amount, entity.initial_amount or 0, normal)
  local cap = not is_fluid and get_solid_cap(entity.prototype) or nil
  if cap and target > cap then
    target = cap
  end
  -- target >= amount unless the cap lowered it.
  if entity.amount < target then
    entity.amount = target
    job.refilled = job.refilled + 1
  elseif entity.amount > target then
    entity.amount = target
    job.capped = job.capped + 1
  end
  if entity.initial_amount ~= target then
    entity.initial_amount = target
  end
end

-- Lists the generated chunks a job has to visit on one surface, as two flat
-- coordinate arrays (cheap to keep in storage while the job runs).
local function collect_chunks(surface, job)
  local xs, ys = {}, {}
  if job.radius then
    local c, r = job.center, job.radius
    for cx = math.floor((c.x - r) / CHUNK_SIZE), math.floor((c.x + r) / CHUNK_SIZE) do
      for cy = math.floor((c.y - r) / CHUNK_SIZE), math.floor((c.y + r) / CHUNK_SIZE) do
        if surface.is_chunk_generated({cx, cy}) then
          xs[#xs + 1], ys[#ys + 1] = cx, cy
        end
      end
    end
  else
    for chunk in surface.get_chunks() do
      if surface.is_chunk_generated(chunk) then
        xs[#xs + 1], ys[#ys + 1] = chunk.x, chunk.y
      end
    end
  end
  return xs, ys
end

-- Processes up to one tick's budget of a job. Returns true once it is done.
local function step_job(job)
  local chunk_budget, entity_budget = CHUNKS_PER_TICK, ENTITIES_PER_TICK
  while chunk_budget > 0 and entity_budget > 0 do
    local surface_index = job.surfaces[job.surface_pos]
    if not surface_index then
      return true
    end
    local surface = game.get_surface(surface_index)
    if not (surface and surface.valid) then
      -- Surface was deleted while the job was waiting: skip it.
      job.surface_pos, job.xs, job.ys = job.surface_pos + 1, nil, nil
    elseif not job.xs then
      job.xs, job.ys = collect_chunks(surface, job)
      job.chunk_pos = 1
    elseif job.chunk_pos > #job.xs then
      job.surface_pos, job.xs, job.ys = job.surface_pos + 1, nil, nil
    else
      local x, y = job.xs[job.chunk_pos] * CHUNK_SIZE, job.ys[job.chunk_pos] * CHUNK_SIZE
      local resources = surface.find_entities_filtered({area = {{x, y}, {x + CHUNK_SIZE, y + CHUNK_SIZE}}, type = "resource"})
      for _, entity in pairs(resources) do
        refill_entity(entity, job)
      end
      job.chunk_pos = job.chunk_pos + 1
      chunk_budget = chunk_budget - 1
      entity_budget = entity_budget - #resources
    end
  end
  -- Budget ran out exactly on the last chunk of the last surface.
  return job.xs ~= nil and job.chunk_pos > #job.xs and job.surfaces[job.surface_pos + 1] == nil
end

local function finish_job(job, in_command)
  local audit_msg = string.format("%s%s executed /refill-infinite-resources (scope: '%s', refilled: %d, capped: %d entities).",
    PREFIX, job.caller, job.scope, job.refilled, job.capped)
  log(audit_msg)
  local player = job.player_index and game.get_player(job.player_index)
  if player and player.valid and player.connected then
    player.print({"command-message.refill-success", tostring(job.refilled), job.scope, tostring(job.capped)})
  elseif not job.player_index then
    print(audit_msg)
    if in_command and rcon then rcon.print(audit_msg) end
  end
end

local on_tick_handler

local function update_tick_handler()
  local active = storage.zcir_jobs and #storage.zcir_jobs > 0
  script.on_event(defines.events.on_tick, active and on_tick_handler or nil)
end

on_tick_handler = function()
  local job = storage.zcir_jobs[1]
  if job and step_job(job) then
    table.remove(storage.zcir_jobs, 1)
    finish_job(job, false)
  end
  if not storage.zcir_jobs[1] then
    update_tick_handler()
  end
end

-- Parses the command parameter into a job, or returns nil after replying.
local function build_job(player, param)
  local lower_param = string.lower(param)
  local job = {
    player_index = player and player.index or nil,
    caller = player and player.name or "<server>",
    surfaces = {},
    surface_pos = 1,
    refilled = 0,
    capped = 0,
  }

  local function use_player_surface()
    local surface = get_player_ground_surface(player)
    if not surface or surface.platform then
      reply(player, NO_GROUND_MSG)
      return nil
    end
    return surface
  end

  local function use_radius(radius)
    if not player then
      reply(nil, PREFIX .. "Error: Radius argument requires an in-game player.")
      return nil
    end
    local surface = use_player_surface()
    if not surface then return nil end
    local pos
    if player.controller_type == defines.controllers.remote and player.surface == surface then
      pos = player.position or player.physical_position
    else
      pos = player.physical_position or player.position
    end
    job.radius = radius
    job.center = {x = pos.x, y = pos.y}
    job.surfaces[1] = surface.index
    job.scope = string.format("radius %g on %s", radius, surface.name)
    return job
  end

  local function use_named_surface(name)
    local surface = find_surface_by_name(name)
    if not surface then
      reply(player, PREFIX .. string.format("Unknown surface '%s'.", name))
      reply(player, HELP_MSG)
      return nil
    end
    if surface.platform then
      reply(player, NO_GROUND_MSG)
      return nil
    end
    job.surfaces[1] = surface.index
    job.scope = string.format("surface %s", surface.name)
    return job
  end

  if param == "" then
    if not player then
      reply(nil, HELP_MSG)
      return nil
    end
    return use_radius(100)
  end

  -- "surface <name>" always means a surface name, so surfaces called "all",
  -- "surface" or "123" can still be targeted.
  local first, rest = string.match(param, "^(%S+)%s+(.-)$")
  if first and string.lower(first) == "surface" then
    return use_named_surface(rest)
  end

  local num = tonumber(param)
  if num then
    if num >= 1 and num <= 1000 then
      return use_radius(num)
    end
    reply(player, HELP_MSG)
    return nil
  end

  if lower_param == "all" then
    local surfaces = {}
    for _, s in pairs(game.surfaces) do
      if not s.platform then
        table.insert(surfaces, s)
      end
    end
    table.sort(surfaces, function(a, b) return a.index < b.index end)
    for i, s in ipairs(surfaces) do
      job.surfaces[i] = s.index
    end
    job.scope = "all"
    return job
  end

  if lower_param == "surface" then
    local surface
    if player then
      surface = use_player_surface()
      if not surface then return nil end
    else
      surface = get_default_headless_surface()
      if not surface then
        reply(nil, PREFIX .. "Error: No ground surfaces found.")
        return nil
      end
    end
    job.surfaces[1] = surface.index
    job.scope = string.format("surface %s", surface.name)
    return job
  end

  return use_named_surface(param)
end

local function refill_resources(command)
  local player = command.player_index and game.get_player(command.player_index)
  if command.player_index and (not player or not player.admin) then
    if player then
      player.print({"cant-run-command-not-admin", "refill-infinite-resources"})
    end
    return
  end

  local param = command.parameter and string.match(command.parameter, "^%s*(.-)%s*$") or ""
  local job = build_job(player, param)
  if not job then
    return
  end

  storage.zcir_jobs = storage.zcir_jobs or {}
  -- Small scans finish within the first tick's budget and report at once.
  if #storage.zcir_jobs == 0 and step_job(job) then
    finish_job(job, true)
    return
  end

  table.insert(storage.zcir_jobs, job)
  update_tick_handler()
  if player then
    player.print({"command-message.refill-queued", job.scope})
  else
    reply(nil, string.format("%sLarge scan started in the background (scope: '%s'). The result will be printed to the console and log when it finishes.", PREFIX, job.scope))
  end
end

commands.add_command(
  "refill-infinite-resources",
  {"command-help.refill-infinite-resources"},
  refill_resources
)

-- Only registered when a cap is active: runs once per generated chunk, never per tick.
if enable_solid and max_yield_percent > 0 then
  script.on_event(defines.events.on_chunk_generated, function(event)
    local surface = event.surface
    if not (surface and surface.valid) or surface.platform then
      return
    end
    local resources = surface.find_entities_filtered({area = event.area, type = "resource"})
    for _, entity in pairs(resources) do
      if entity.valid and is_managed_solid(entity) then
        cap_entity(entity, get_solid_cap(entity.prototype))
      end
    end
  end)
end

script.on_init(function()
  storage.zcir_jobs = {}
  log(PREFIX .. "Initialized. Operating with 0 UPS runtime overhead.")
end)

script.on_load(function()
  -- Resume a background scan that was running when the game was saved.
  if storage.zcir_jobs and #storage.zcir_jobs > 0 then
    script.on_event(defines.events.on_tick, on_tick_handler)
  end
end)

script.on_configuration_changed(function(data)
  storage.zcir_jobs = storage.zcir_jobs or {}
  update_tick_handler()
  if data.mod_startup_settings_changed or (data.mod_changes and data.mod_changes["zero-cost-infinite-resources"]) then
    log(PREFIX .. "Configuration updated. Operating with 0 UPS runtime overhead.")
    game.print(PREFIX .. "Mod active. If upgrading an existing save, run '/refill-infinite-resources' to replenish legacy outposts.")
  end
end)
