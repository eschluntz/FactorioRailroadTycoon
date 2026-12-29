-- In-game test suite for Railway Tycoon. Run it with tests/run.sh.
--
-- It starts a real freeplay game with the mod, takes the home cell and the two rings of
-- cells the mod builds around it before the first tick, lays track from every site to a
-- power plant (rails carry power), parks stocked trains at every platform, and then checks that goods
-- actually flow: ore into wagons, inputs into machines, products into wagons, science
-- into labs, rails into the depot, coal into boilers. Every single machine has to
-- produce, and each site's output rate at its station is measured over a minute of
-- steady running and compared with what it should deliver. Two trains are driven on
-- schedules into a drop-off and a pick-up platform to prove the stops line up with the
-- inserters.

local GENERATE_TICK = 5
local SETUP_TICK = 20
local RINGS = 3 -- the test covers the home cell and this many rings of cells around it
local GROUND_TICK = 200
local WIRE_TICK = 3600 -- a minute on its own solar for the home base, then everything gets power
local RATE_TICK = 9000
local FLOW_TICK = 12600
local END_TICK = 21600
-- After everything else, some sites are upgraded and their output measured again.
local UPGRADE_SETTLE, UPGRADE_MEASURE = 7200, 3600
local SAMPLE = 600
local RENDER_TICK = 9000

-- "full" or "quick" from --test-arg; "render" when run.sh has enabled its marker mod.
local MODE = script.test_arg or (script.active_mods["railway-tycoon-render"] and "render")

-- Every factory type must turn up within three rings of home, and the three ores that
-- rails and red science need must each have a mine there.
local EXPECTED_TYPES = {
  "home", "power-plant", "smelter", "iron-gear-wheel", "electronic-circuit", "transport-belt",
  "inserter", "automation-science-pack", "logistic-science-pack", "lab",
  "iron-ore", "copper-ore", "coal",
  -- and, in the third ring, the blue science chain
  "plastic-bar", "sulfur", "advanced-circuit", "engine-unit", "chemical-science-pack",
}

-- The pre-built sites sit idle until their recipes are researched, so the test
-- researches what a player would have by the time they are making blue science.
local RESEARCH_FIRST = { "oil-processing", "plastics", "sulfur-processing", "advanced-circuit", "chemical-science-pack" }

-- Smelters are not filtered, so the test feeds each one something different.
local SMELTING = {
  { cargo = "iron-ore", output = "iron-plate" },
  { cargo = "copper-ore", output = "copper-plate" },
  { cargo = "iron-plate", output = "steel-plate" },
}

local RAIL_POLE = "railway-tycoon-rail-pole"

local MACHINE_TYPES = { "assembling-machine", "furnace", "mining-drill", "lab", "generator" }

local function out(line)
  helpers.write_file("railway-tycoon-test.log", line .. "\n", true)
end

local function check(ok, message)
  if ok then
    storage.passed = storage.passed + 1
  else
    storage.failures[#storage.failures + 1] = message
    out("FAIL  " .. message)
  end
  return ok
end

local function count_in(entities, item)
  local total = 0
  for _, entity in pairs(entities) do
    if entity.valid then
      total = total + entity.get_item_count(item)
    end
  end
  return total
end

-- A train the test has parked or driven: { loco, wagons, cargo, fluid, loaded }, where
-- `loaded` is how much cargo it started with.
local function left_in(train)
  local left = 0
  for _, wagon in ipairs(train.wagons) do
    if wagon.valid then
      left = left + (train.fluid and wagon.get_fluid_count(train.cargo) or wagon.get_item_count(train.cargo))
    end
  end
  return left
end

local function fill(train)
  train.loaded = 0
  for _, wagon in ipairs(train.wagons) do
    if train.fluid then
      train.loaded = train.loaded + wagon.insert_fluid({ name = train.cargo, amount = 50000 })
    else
      train.loaded = train.loaded + wagon.insert({ name = train.cargo, count = 40 * prototypes.item[train.cargo].stack_size })
    end
  end
end

-- Everything matching `filter` on the site's own ground. A mine's ground is L-shaped and
-- its bounding box can take in part of the mine next door, so this goes by the
-- rectangles the mod says the site covers.
local function find_in_site(surface, site, filter)
  local found, seen = {}, {}
  for _, rect in ipairs(site.rects) do
    filter.area = rect
    for _, entity in pairs(surface.find_entities_filtered(filter)) do
      local id = entity.unit_number or (entity.name .. entity.position.x .. "," .. entity.position.y)
      if not seen[id] then
        seen[id] = true
        found[#found + 1] = entity
      end
    end
  end
  return found
end

-- Which way a train at this stop is heading, as a unit vector, and the unit vector to
-- its right, which is the side of the track the stop stands on.
local HEADING = {
  [defines.direction.north] = { { 0, -1 }, { 1, 0 } },
  [defines.direction.east] = { { 1, 0 }, { 0, 1 } },
  [defines.direction.south] = { { 0, 1 }, { -1, 0 } },
  [defines.direction.west] = { { -1, 0 }, { 0, -1 } },
}

-- The point `back` tiles behind a stop along its track (measured in game: the track is
-- 2 tiles from the stop, the locomotive's centre 3 tiles back and the wagons' 10 and 17).
local function on_track(stop, back)
  local h, r = HEADING[stop.direction][1], HEADING[stop.direction][2]
  return { stop.position.x - 2 * r[1] - back * h[1], stop.position.y - 2 * r[2] - back * h[2] }
end

-- Park a locomotive and its wagons exactly where a train stopped at this stop would be:
-- one wagon, or two for a platform that has been upgraded to serve two. `cargo` is an
-- item to fill cargo wagons with, or with `fluid` set, a fluid to fill a fluid wagon
-- with (empty wagons if `cargo` is nil). A tanker train is put on a schedule waiting at
-- the stop, because pumps only reach a train that is at a station.
local function park_train(surface, stop_position, cargo, fluid, count)
  local stop = surface.find_entity("train-stop", stop_position)
  local loco = surface.create_entity({ name = "locomotive", position = on_track(stop, 3), direction = stop.direction, force = "player" })
  local wagons = {}
  for i = 1, fluid and 1 or count or 1 do
    wagons[i] = surface.create_entity({
      name = fluid and "fluid-wagon" or "cargo-wagon", position = on_track(stop, 3 + 7 * i), direction = stop.direction, force = "player",
    })
  end
  if not (loco and wagons[1] and wagons[#wagons]) then
    return nil
  end
  local train = { loco = loco, wagons = wagons, cargo = cargo, fluid = fluid, loaded = 0, stop_position = stop_position, count = count }
  if cargo then
    fill(train)
  end
  if fluid then
    loco.get_fuel_inventory().insert({ name = "coal", count = 5 })
    loco.train.schedule = {
      current = 1,
      records = { { station = stop.backer_name, wait_conditions = { { type = "time", ticks = 3600000, compare_type = "and" } } } },
    }
    loco.train.manual_mode = false
  end
  return train
end

-- Keep the parked trains going, as a stream of real trains would. A drop-off train that
-- is nearly empty is replaced by a full one: a fresh train rather than a refill, because
-- the mod does not pay twice for goods put back on a train where it stands. A pick-up
-- train is emptied. Both are counted, in site.delivered and site.shipped. With `renew`
-- every train is replaced at once, by one with that many wagons.
local function service_trains(surface, site, renew)
  for i, train in pairs(site.trains_in or {}) do
    if train.cargo and train.loco.valid then
      local left = left_in(train)
      if left < train.loaded / 4 or renew then
        site.delivered[i] = (site.delivered[i] or 0) + train.loaded - left
        for _, wagon in ipairs(train.wagons) do
          wagon.destroy()
        end
        train.loco.destroy()
        site.trains_in[i] = park_train(surface, train.stop_position, train.cargo, train.fluid, renew or train.count)
      end
    end
  end
  local out = site.train_out
  if out and out.loco.valid then
    for _, wagon in ipairs(out.wagons) do
      if site.fluid_output then
        site.shipped = site.shipped + wagon.get_fluid_count(site.output)
        wagon.clear_fluid_inside()
      else
        site.shipped = site.shipped + wagon.get_item_count(site.output)
        wagon.clear_items_inside()
      end
    end
    if renew and not site.fluid_output then
      for _, wagon in ipairs(out.wagons) do
        wagon.destroy()
      end
      out.loco.destroy()
      site.train_out = park_train(surface, out.stop_position, nil, false, renew)
    end
  end
end

-- How much of its cargo has been unloaded at platform i of a site so far.
local function delivered(site, i)
  local train = site.trains_in[i]
  return (site.delivered[i] or 0) + (train and train.cargo and train.loaded - left_in(train) or 0)
end

-- Trees, rocks, cliffs and water are welcome in the open parts of a site, but not on or
-- right beside anything built. Returns a description of the first piece of nature found
-- crowding the site's entities (or nil), and how many of its entities stand on water.
local function nature_trouble(surface, site)
  local crowding
  for _, thing in pairs(find_in_site(surface, site, { type = { "tree", "cliff", "simple-entity" } })) do
    if not crowding and thing.force.name ~= "player" then
      local near = surface.find_entities_filtered({ position = thing.position, radius = 1, force = "player" })[1]
      if near then
        crowding = ("%s at %.1f,%.1f is touching the %s at %.1f,%.1f"):format(
          thing.name, thing.position.x, thing.position.y, near.name, near.position.x, near.position.y)
      end
    end
  end
  local wet = 0
  for _, entity in pairs(find_in_site(surface, site, { force = "player" })) do
    if entity.type ~= "offshore-pump" and surface.get_tile(entity.position.x, entity.position.y).collides_with("water_tile") then
      if wet == 0 then
        out(("note: %s has a %s standing on water at %.1f,%.1f"):format(site.name, entity.name, entity.position.x, entity.position.y))
      end
      wet = wet + 1
    end
  end
  return crowding, wet
end

local function machines_of(surface, site)
  return find_in_site(surface, site, { force = "player", type = MACHINE_TYPES })
end

local function consumers_of(surface, site)
  local list = {}
  for _, entity in pairs(find_in_site(surface, site, { force = "player" })) do
    -- Solar panels report low power themselves at night; they and accumulators are supply.
    if entity.prototype.electric_energy_source_prototype and entity.type ~= "generator"
      and entity.type ~= "solar-panel" and entity.type ~= "accumulator" then
      list[#list + 1] = entity
    end
  end
  return list
end

-- How much of the site's product has reached its chests and any wagon standing in it,
-- or been taken away by the test's pick-up train.
local function stock(surface, site)
  if site.kind == "home" then
    return surface.find_entity("wooden-chest", site.depot).get_item_count("rail")
  end
  if site.fluid_output then
    local total = site.shipped
    for _, holder in pairs(find_in_site(surface, site, { type = { "storage-tank", "fluid-wagon" } })) do
      total = total + holder.get_fluid_count(site.output)
    end
    return total
  end
  return site.shipped + count_in(find_in_site(surface, site, { type = { "container", "cargo-wagon" } }), site.output)
end

-- What a pick-up platform can load in a minute at each level: one wagon's six fast
-- inserters, then two wagons', then two wagons' bulk inserters, which as measured take
-- little more off a moving belt than fast ones do.
local PLATFORM_PER_MINUTE = { 828, 1656, 1900 }

-- Items per minute the site should deliver at the level it is at. For factories the mod
-- works out the level 1 figure from what its belts and inserters can carry, and each
-- level adds as much again. A smelter depends on what it is fed: its furnaces' speed,
-- capped by the belt of ore coming in, which is as many ordinary belts as its level. A
-- mine makes what its drills dig, up to what its pick-up platform can load.
local function expected_per_minute(surface, site)
  local machines = machines_of(surface, site)
  if site.kind == "oil" then
    return nil -- depends on how rich the field is
  elseif site.kind == "mine" then
    local drill = prototypes.entity["electric-mining-drill"]
    local each = drill.mining_speed / prototypes.entity[site.output].mineable_properties.mining_time * 60
    return math.min(PLATFORM_PER_MINUTE[site.level], #machines * each)
  elseif site.type == "smelter" then
    local recipe = prototypes.recipe[site.output]
    local made = recipe.products[1].amount
    local furnaces = #machines * prototypes.entity["electric-furnace"].get_crafting_speed() / recipe.energy * made * 60
    return math.min(furnaces, site.level * 900 / recipe.ingredients[1].amount * made)
  end
  return site.rate and math.min(site.rate * site.level, PLATFORM_PER_MINUTE[site.level])
end

-- Keep the labs busy with the cheapest thing they can research from red, green and blue
-- science, preferring technologies that need all three so every pack gets used.
local function keep_researching(force)
  if force.current_research then
    return
  end
  local best, best_packs, best_cost = nil, 0, math.huge
  for _, technology in pairs(force.technologies) do
    local packs = technology.research_unit_ingredients
    local cost = technology.research_unit_count * technology.research_unit_energy
    if technology.enabled and not technology.researched and #packs > 0
      and (#packs > best_packs or (#packs == best_packs and cost < best_cost)) then
      local ok = true
      for _, pack in pairs(packs) do
        if pack.name ~= "automation-science-pack" and pack.name ~= "logistic-science-pack"
          and pack.name ~= "chemical-science-pack" then
          ok = false
        end
      end
      for _, prerequisite in pairs(technology.prerequisites) do
        if not prerequisite.researched then
          ok = false
        end
      end
      if ok then
        best, best_packs, best_cost = technology, #packs, cost
      end
    end
  end
  if best then
    force.add_research(best)
  end
end

-- How far behind a stop its track leaves the site: the first even distance at which a
-- rail centred there lies outside the site's bounding box.
local function exit_distance(site, stop)
  for back = 2, 200, 2 do
    local p = on_track(stop, back)
    if p[1] < site.area[1][1] or p[1] > site.area[2][1] or p[2] < site.area[1][2] or p[2] > site.area[2][2] then
      return back
    end
  end
end

-- The strip of ground behind a platform that the drive test lays its extra track on:
-- from just outside the site to 39 tiles further back, two tiles either side of the track.
local function approach_strip(site, stop)
  local out_at = exit_distance(site, stop)
  local from, to = on_track(stop, out_at - 0.5), on_track(stop, out_at + 39)
  local vertical = stop.direction == defines.direction.north or stop.direction == defines.direction.south
  local pad_x, pad_y = vertical and 2 or 0, vertical and 0 or 2
  return {
    { math.min(from[1], to[1]) - pad_x, math.min(from[2], to[2]) - pad_y },
    { math.max(from[1], to[1]) + pad_x, math.max(from[2], to[2]) + pad_y },
  }
end

-- Lay extra track behind a platform and put a train on it, scheduled to that stop.
local function start_drive(surface, site, stop_position, cargo)
  local stop = surface.find_entity("train-stop", stop_position)
  local strip = approach_strip(site, stop)
  for _, entity in pairs(surface.find_entities_filtered({ area = strip })) do
    if entity.valid and entity.type ~= "character" then
      entity.destroy()
    end
  end
  local tiles = {}
  for tx = math.floor(strip[1][1]), math.ceil(strip[2][1]) do
    for ty = math.floor(strip[1][2]), math.ceil(strip[2][2]) do
      tiles[#tiles + 1] = { name = "landfill", position = { tx, ty } }
    end
  end
  surface.set_tiles(tiles)
  local out_at = exit_distance(site, stop)
  local vertical = stop.direction == defines.direction.north or stop.direction == defines.direction.south
  local function lay(back)
    return surface.create_entity({
      name = "straight-rail",
      position = on_track(stop, back),
      direction = vertical and defines.direction.north or defines.direction.east,
      force = "player",
      raise_built = true, -- so the mod treats it as it would a rail the player laid
    })
  end
  for back = out_at, out_at + 30, 2 do
    lay(back)
  end

  -- Rails carry power: three more rails must each get a hidden pole wired through to
  -- the site, and lose it again when the rail is taken up.
  local network = surface.find_entity(RAIL_POLE, on_track(stop, out_at - 2)).electric_network_id
  local extra, covered = {}, 0
  for back = out_at + 32, out_at + 36, 2 do
    extra[#extra + 1] = lay(back)
    local pole = surface.find_entity(RAIL_POLE, on_track(stop, back))
    if pole and pole.electric_network_id == network then
      covered = covered + 1
    end
  end
  check(covered == 3, ("rail power: only %d of 3 newly laid rails joined the site's electric network"):format(covered))
  local left_behind = 0
  for i, rail in ipairs(extra) do
    rail.destroy({ raise_destroy = true })
    if surface.find_entity(RAIL_POLE, on_track(stop, out_at + 30 + 2 * i)) then
      left_behind = left_behind + 1
    end
  end
  check(left_behind == 0, ("rail power: %d hidden poles were left behind when their rails were removed"):format(left_behind))
  local loco = surface.create_entity({ name = "locomotive", position = on_track(stop, out_at + 5), direction = stop.direction, force = "player" })
  local wagon = surface.create_entity({ name = "cargo-wagon", position = on_track(stop, out_at + 12), direction = stop.direction, force = "player" })
  if not check(loco and wagon, "drive test: could not place a train behind " .. site.name) then
    return nil
  end
  loco.get_fuel_inventory().insert({ name = "coal", count = 50 })
  local train = { loco = loco, wagons = { wagon }, cargo = cargo, loaded = 0, stop = stop }
  if cargo then
    fill(train)
  end
  loco.train.schedule = {
    current = 1,
    records = { { station = stop.backer_name, wait_conditions = { { type = "time", ticks = 360000, compare_type = "and" } } } },
  }
  loco.train.manual_mode = false
  train.expected = on_track(stop, 3)
  return train
end

local function strip_is_free(surface, site, stop_position)
  local stop = surface.find_entity("train-stop", stop_position)
  return surface.count_entities_filtered({ area = approach_strip(site, stop), force = "player" }) == 0
end

local function setup()
  local surface = game.surfaces["nauvis"]
  local force = game.forces.player
  storage.passed = 0
  storage.failures = {}
  storage.power_trouble = {}
  storage.seen_working = {}
  storage.power_lines = {} -- the track and poles the test lays to carry power between sites

  local function research(technology)
    for _, prerequisite in pairs(technology.prerequisites) do
      research(prerequisite)
    end
    technology.researched = true
  end
  for _, name in ipairs(RESEARCH_FIRST) do
    check(not force.technologies[name].researched, name .. " is researched at the start; the player should have to earn it")
    research(force.technologies[name])
  end

  storage.researched_at_start = {}
  for name, technology in pairs(force.technologies) do
    storage.researched_at_start[name] = technology.researched
  end

  local sites = remote.call("railway-tycoon", "sites")
  storage.sites = sites
  local by_type, mines, factories = {}, 0, 0
  for _, site in ipairs(sites) do
    by_type[site.type] = (by_type[site.type] or 0) + 1
    if site.kind == "mine" or site.kind == "oil" then
      mines = mines + 1
    else
      factories = factories + 1
    end
  end
  out(("%d sites built on map seed %d: %d factories, %d mines and %d oil fields"):format(
    #sites, surface.map_gen_settings.seed, factories, mines - (by_type["crude-oil"] or 0), by_type["crude-oil"] or 0))
  storage.site_count = #sites
  for _, id in ipairs(EXPECTED_TYPES) do
    check(by_type[id], "no " .. id .. " site within three rings of home")
  end
  -- Anything that did not get built is worth knowing about, whether or not it fails a check.
  for _, cell in ipairs(remote.call("railway-tycoon", "cells")) do
    if math.max(math.abs(cell.cx), math.abs(cell.cy)) <= RINGS then
      if cell.state ~= "done" then
        out(("note: cell %d,%d (%s) is still %s"):format(cell.cx, cell.cy, cell.type, tostring(cell.state)))
      elseif cell.placed == false then
        out(("note: cell %d,%d found no room for its %s"):format(cell.cx, cell.cy, cell.type))
      end
      for _, patch in ipairs(cell.patches or {}) do
        if patch.result == "too small" or patch.result:find("^blocked") or patch.result:find("^no room") then
          out(("note: cell %d,%d has a %s patch of %d tiles with no mine: %s"):format(cell.cx, cell.cy, patch.name, patch.tiles, patch.result))
          if patch.wells then out("      wells " .. serpent.line(patch.wells)) end
        end
      end
    end
  end
  -- Home plus the 35 factories dealt to the three rings; a cell crowded with ore may lose its one.
  check(factories >= 33, "expected at least 33 of the 36 factories within three rings of home, found " .. factories)

  -- Starting conditions.
  for _, name in ipairs({ "railway", "automated-rail-transportation", "electric-energy-distribution-1" }) do
    check(force.technologies[name].researched, name .. " is not researched at the start")
  end
  check(force.recipes["rail"].enabled and force.recipes["locomotive"].enabled and force.recipes["train-stop"].enabled
    and force.recipes["big-electric-pole"].enabled, "rail and power pole recipes are not unlocked at the start")
  check(surface.count_entities_filtered({ force = "enemy" }) == 0, "enemies exist on the map")
  check(surface.count_entities_filtered({ name = "crash-site-spaceship" }) == 0, "the crash site was not disabled")
  local player = game.players[1]
  -- The player starts with a personal roboport and robots, but not the research for them.
  local armor = player and player.get_inventory(defines.inventory.character_armor)
  local grid = armor and armor[1].valid_for_read and armor[1].grid
  check(grid and grid.get_contents()[1] ~= nil and grid.find("personal-roboport-equipment") ~= nil,
    "the player is not wearing armor with a personal roboport")
  check(player and player.get_item_count("construction-robot") == 20, "the player does not start with 20 construction robots")
  check(player and player.get_item_count("repair-pack") == 100, "the player does not start with a stack of repair packs")
  check(remote.call("railway-tycoon", "money").balance == 0, "the game does not start with an empty bank balance")
  check(remote.call("railway-tycoon", "buy", 1, "rail", 1) == 0, "the shop sold a rail before any money was earned")
  for _, name in ipairs({ "construction-robotics", "personal-roboport-equipment", "modular-armor" }) do
    check(not force.technologies[name].researched, name .. " is researched at the start; only the items should be given")
  end
  check(not force.recipes["construction-robot"].enabled, "construction robots can be crafted at the start")
  local character = player and (player.character or player.cutscene_character)
  if check(character, "the test player has no character") then
    local spot = character.position
    local crowding = 0
    for _, entity in pairs(surface.find_entities_filtered({ area = { { spot.x - 2, spot.y - 2 }, { spot.x + 2, spot.y + 2 } }, force = "player" })) do
      if entity.type ~= "character" then
        crowding = crowding + 1
      end
    end
    check(crowding == 0, ("the player spawns among buildings at %.1f,%.1f"):format(spot.x, spot.y))
  end

  local smelters = 0
  local drive_site
  for _, site in ipairs(sites) do
    check(#site.failed == 0, site.name .. ": " .. #site.failed .. " entities could not be placed, first: " .. tostring(site.failed[1]))

    -- Platforms serve one wagon each, from small chests: six wooden ones for each side
    -- of a track that is loaded or unloaded. Only the starter chest is a steel one.
    local sides = (site.stop_out and not site.fluid_output) and 1 or 0
    for _, platform in ipairs(site.platforms) do
      sides = sides + (platform.fluid and 0 or platform.sides)
    end
    local wooden = #find_in_site(surface, site, { name = "wooden-chest" })
    local wanted = 6 * sides + (site.kind == "home" and 2 or 0)
    check(wooden == wanted, ("%s has %d wooden chests, expected %d"):format(site.name, wooden, wanted))
    local steel = #find_in_site(surface, site, { name = "steel-chest" })
    check(steel == (site.kind == "home" and 1 or 0), ("%s has %d steel chests"):format(site.name, steel))
    local lamps = #find_in_site(surface, site, { name = "small-lamp" })
    storage.lamps = (storage.lamps or 0) + lamps
    check(lamps >= 5, ("%s has only %d lamps"):format(site.name, lamps))
    local upgradable = remote.call("railway-tycoon", "upgrade_report", site.id) ~= nil
    check(site.level == 1, site.name .. " does not start at level 1")
    check(upgradable == (site.kind ~= "home" and site.kind ~= "power" and site.kind ~= "oil"),
      site.name .. (upgradable and " can be upgraded, but should not be" or " cannot be upgraded"))
    local machines = #machines_of(surface, site)
    check(machines == site.machines or not upgradable, ("%s has %d machines, but was drawn with %d"):format(site.name, machines, site.machines))

    if site.kind == "home" then
      local kit = surface.find_entity("steel-chest", site.kit)
      check(kit and kit.get_item_count("rail") == 300 and kit.get_item_count("locomotive") == 4
        and kit.get_item_count("cargo-wagon") == 4 and kit.get_item_count("big-electric-pole") == 50,
        "the starter chest does not hold 300 rails, 4 locomotives, 4 cargo wagons and 50 big power poles")
    end
    -- A radar at every site lets the player watch it from the map once it has power.
    -- An oil field is built around whatever wells there are and may have no room.
    local radars = #find_in_site(surface, site, { name = "radar" })
    if site.kind == "oil" and radars == 0 then
      out("note: " .. site.name .. " has no room for a radar")
    else
      check(radars == 1, ("%s has %d radars, expected one"):format(site.name, radars))
    end
    if site.kind == "power" then
      -- A plant starts with a little coal, so that fuelling it is the player's first job.
      local coal = count_in(find_in_site(surface, site, { type = { "container", "boiler", "transport-belt", "inserter" } }), "coal")
      check(coal > 0 and coal <= 500, ("%s starts with %d coal, expected a few hundred at most"):format(site.name, coal))
    end
    if site.type == "smelter" then
      smelters = smelters + 1
      local job = SMELTING[(smelters - 1) % #SMELTING + 1]
      site.platforms[1].item = job.cargo
      site.output = job.output
    end

    -- One site's first platform and pick-up platform are tested by trains that really
    -- drive. They are not restocked, so it must be a site one wagon load lasts a while at.
    local drive = not drive_site and site.kind == "process" and site.type ~= "smelter" and site.stop_out and not site.platforms[1].fluid
      and strip_is_free(surface, site, site.platforms[1].stop) and strip_is_free(surface, site, site.stop_out)
    if drive then
      drive_site = site
    end
    site.trains_in, site.delivered, site.shipped = {}, {}, 0
    for i, platform in ipairs(site.platforms) do
      if not (drive and i == 1) then
        site.trains_in[i] = park_train(surface, platform.stop, platform.item, platform.fluid)
        check(site.trains_in[i], ("%s: could not park a train at drop-off platform %d"):format(site.name, i))
      end
    end
    if site.stop_out and not drive then
      site.train_out = park_train(surface, site.stop_out, nil, site.fluid_output)
      check(site.train_out, site.name .. ": could not park a train at the pick-up platform")
    end
  end

  if check(drive_site, "no process site has room behind it for the drive test") then
    local facing = { [0] = "north", [4] = "east", [8] = "south", [12] = "west" }
    out(("drive test at %s, whose trains head %s"):format(drive_site.name,
      facing[surface.find_entity("train-stop", drive_site.stop_out).direction]))
    storage.drive = {
      site = drive_site,
      trains = {
        ["drop-off"] = start_drive(surface, drive_site, drive_site.platforms[1].stop, drive_site.platforms[1].item),
        ["pick-up"] = start_drive(surface, drive_site, drive_site.stop_out, nil),
      },
    }
  end
  out(("lamps: %d across %d sites"):format(storage.lamps, #sites))
  keep_researching(force)
end

-- Power follows the track round curves and along diagonals, and stops where a rail is
-- taken up. Checked on a blank surface with the pieces the rail planner really lays:
-- a north-south rail, the two halves of a curve, and two diagonal rails.
local function check_rail_shapes()
  local surface = game.create_surface("railway-tycoon-test-track", { width = 1, height = 1 })
  surface.request_to_generate_chunks({ 100, 100 }, 2)
  surface.force_generate_chunk_requests()
  local tiles = {}
  for x = 60, 140 do
    for y = 60, 140 do
      tiles[#tiles + 1] = { name = "grass-1", position = { x, y } }
    end
  end
  surface.set_tiles(tiles)
  for _, entity in pairs(surface.find_entities()) do
    entity.destroy()
  end
  local pieces = {
    { "straight-rail", 101, 101, 0 }, { "curved-rail-a", 101, 104, 10 }, { "curved-rail-b", 99, 109, 10 },
    { "straight-rail", 96, 112, 2 }, { "straight-rail", 94, 114, 2 },
  }
  local rails, poles = {}, {}
  for i, piece in ipairs(pieces) do
    rails[i] = surface.create_entity({ name = piece[1], position = { piece[2], piece[3] }, direction = piece[4], force = "player", raise_built = true })
    if not check(rails[i], "rail shapes: could not place " .. piece[1]) then
      return
    end
  end
  local joined = 0
  for i, rail in ipairs(rails) do
    poles[i] = surface.find_entity(RAIL_POLE, rail.position)
    if poles[i] and poles[i].electric_network_id == (poles[1] and poles[1].electric_network_id) then
      joined = joined + 1
    end
  end
  check(joined == #rails, ("rail shapes: only %d of %d rails round a curve share one electric network"):format(joined, #rails))

  -- A pole beside the track draws from it; one far off does not.
  local beside = surface.create_entity({ name = "medium-electric-pole", position = { 103.5, 101.5 }, force = "player", raise_built = true })
  local far_off = surface.create_entity({ name = "medium-electric-pole", position = { 125.5, 101.5 }, force = "player", raise_built = true })
  check(beside.electric_network_id == poles[1].electric_network_id, "rail shapes: a power pole beside the track is not wired to it")
  check(far_off.electric_network_id ~= poles[1].electric_network_id, "rail shapes: a power pole far from the track is wired to it")

  -- Taking up the middle of the curve cuts the line, though the two ends stay close.
  rails[3].destroy({ raise_destroy = true })
  check(poles[1].valid and poles[5].valid and poles[1].electric_network_id ~= poles[5].electric_network_id,
    "rail shapes: power still crosses a gap where a rail was taken up")
  rails[3] = surface.create_entity({ name = "curved-rail-b", position = { 99, 109 }, direction = 10, force = "player", raise_built = true })
  check(rails[3] and poles[1].electric_network_id == poles[5].electric_network_id, "rail shapes: relaying the rail did not restore power")
  game.delete_surface(surface)
end

-- Runs a little after setup, so that the home base has first had to work on its solar
-- field alone.
local function wire()
  local surface = game.surfaces["nauvis"]
  local sites = storage.sites
  check_rail_shapes()

  for _, site in ipairs(sites) do
    if site.kind == "home" then
      local rails = surface.find_entity("wooden-chest", site.depot).get_item_count("rail")
      check(rails > 0, "the home base made no rails on its own solar power")
      out(("home base on solar alone: %d rails in the first %d ticks"):format(rails, game.tick))
    end
  end

  -- Rails carry power, so connect every site to its nearest power plant, and the plants
  -- to each other, the way a player will: by laying track between them. The test lays
  -- straight rails along and then down from one platform's track to another's. Where a
  -- site in between blocks the way and leaves the two unconnected, it falls back on a
  -- line of big electric poles, which a player can also still build.
  local plants = {}
  for _, site in ipairs(sites) do
    if site.kind == "power" then
      plants[#plants + 1] = site
      site.customers = 0
    end
  end
  local function grid_pole(site)
    return site.grid and surface.find_entity("big-electric-pole", site.grid)
  end
  local function connector(pole)
    return pole.get_wire_connector(defines.wire_connector_id.pole_copper, true)
  end
  local function joined(a, b)
    return grid_pole(a).electric_network_id == grid_pole(b).electric_network_id
  end
  -- Where a site's track leaves the site, and whether it runs north-south there.
  local function track_end(site)
    local stop = surface.find_entity("train-stop", site.stop_out or site.platforms[1].stop)
    local vertical = stop.direction == defines.direction.north or stop.direction == defines.direction.south
    return on_track(stop, exit_distance(site, stop)), vertical
  end
  local function lay_rail(x, y, direction)
    local box = { { x - 1, y - 1 }, { x + 1, y + 1 } }
    -- Other track may be crossed, which joins it; anything else is in the way.
    for _, thing in pairs(surface.find_entities_filtered({ area = box, force = "player" })) do
      if thing.type ~= "straight-rail" and thing.name ~= RAIL_POLE then
        return
      end
    end
    for _, thing in pairs(surface.find_entities_filtered({ area = box, type = { "tree", "simple-entity", "cliff", "fish" } })) do
      thing.destroy()
    end
    local tiles = {}
    for _, tile in pairs(surface.find_tiles_filtered({ area = box, collision_mask = "water_tile" })) do
      tiles[#tiles + 1] = { name = "landfill", position = tile.position }
    end
    surface.set_tiles(tiles)
    storage.power_lines[#storage.power_lines + 1] = surface.create_entity({
      name = "straight-rail", position = { x, y }, direction = direction, force = "player", raise_built = true,
    })
  end
  -- Power follows the track, so the line must be one a train could be on: each site's
  -- own track is carried on one rail past the site, then the line runs along and down
  -- between those two rails. Where it turns or meets a track end at right angles the two
  -- rails cross on one spot, which joins them electrically as a real crossing does.
  local function run_rail_line(from_site, to_site)
    local a, a_vertical = track_end(from_site)
    local b, b_vertical = track_end(to_site)
    lay_rail(a[1], a[2], a_vertical and defines.direction.north or defines.direction.east)
    lay_rail(b[1], b[2], b_vertical and defines.direction.north or defines.direction.east)
    for x = a[1], b[1], a[1] <= b[1] and 2 or -2 do
      lay_rail(x, a[2], defines.direction.east)
    end
    for y = a[2], b[2], a[2] <= b[2] and 2 or -2 do
      lay_rail(b[1], y, defines.direction.north)
    end
    return joined(from_site, to_site)
  end
  local function run_power_line(from_site, to_site)
    local from, to = grid_pole(from_site), grid_pole(to_site)
    local dx, dy = to.position.x - from.position.x, to.position.y - from.position.y
    local steps = math.ceil(math.sqrt(dx * dx + dy * dy) / 20)
    local previous = from
    for i = 1, steps do
      local pole = to
      if i < steps then
        local spot = { from.position.x + dx * i / steps, from.position.y + dy * i / steps }
        local clear = surface.find_non_colliding_position("big-electric-pole", spot, 5, 1)
        if not clear then
          -- Open water: a player would put down landfill.
          surface.set_tiles({
            { name = "landfill", position = { spot[1] - 1, spot[2] - 1 } }, { name = "landfill", position = { spot[1], spot[2] - 1 } },
            { name = "landfill", position = { spot[1] - 1, spot[2] } }, { name = "landfill", position = { spot[1], spot[2] } },
          })
          clear = surface.find_non_colliding_position("big-electric-pole", spot, 5, 1) or spot
        end
        pole = surface.create_entity({ name = "big-electric-pole", position = clear, force = "player" })
        storage.power_lines[#storage.power_lines + 1] = pole
      end
      if not (pole and (connector(previous).is_connected_to(connector(pole)) or connector(previous).connect_to(connector(pole)))) then
        return false
      end
      previous = pole
    end
    return true
  end

  -- Before any of that: every piece of a site's own track must already have its hidden
  -- pole, wired into the site, or laying track to a platform would not power anything.
  for _, site in ipairs(sites) do
    if check(grid_pole(site), site.name .. ": no big electric pole to connect power to") then
      local network = grid_pole(site).electric_network_id
      local bare, apart = 0, 0
      for _, rail in ipairs(find_in_site(surface, site, { type = "straight-rail" })) do
        local pole = surface.find_entity(RAIL_POLE, rail.position)
        if not pole then
          bare = bare + 1
        elseif pole.electric_network_id ~= network then
          apart = apart + 1
        end
      end
      check(bare == 0, site.name .. ": " .. bare .. " of its rails have no hidden power pole")
      check(apart == 0, site.name .. ": " .. apart .. " of its rails are not wired into the site")
    end
  end

  local by_rail, by_poles = 0, 0
  local function connect(from_site, to_site)
    if joined(from_site, to_site) or run_rail_line(from_site, to_site) then
      by_rail = by_rail + 1
    else
      by_poles = by_poles + 1
      check(run_power_line(from_site, to_site), from_site.name .. ": could not build a power line to " .. to_site.name)
    end
  end
  for _, site in ipairs(sites) do
    if grid_pole(site) and site.kind ~= "power" then
      local nearest, nearest_distance = nil, math.huge
      for _, plant in ipairs(plants) do
        local distance = (plant.origin.x - site.origin.x) ^ 2 + (plant.origin.y - site.origin.y) ^ 2
        if distance < nearest_distance then
          nearest, nearest_distance = plant, distance
        end
      end
      if nearest then
        connect(site, nearest)
        nearest.customers = nearest.customers + 1
      end
    end
  end
  for i = 2, #plants do
    connect(plants[i], plants[i - 1])
    plants[i].customers = plants[i].customers + 1
    plants[1].customers = plants[1].customers + 1
  end
  out(("power: %d connections made by laying track alone, %d needed a line of poles"):format(by_rail, by_poles))
  check(by_rail >= by_poles, "rail power: most connections needed poles, so laying track is not carrying power")

  for _, site in ipairs(sites) do
    local networks, unpowered = {}, 0
    for _, entity in ipairs(consumers_of(surface, site)) do
      if entity.is_connected_to_electric_network() then
        networks[entity.electric_network_id] = true
      else
        unpowered = unpowered + 1
      end
    end
    check(unpowered == 0, site.name .. ": " .. unpowered .. " machines get no power once the site is wired to a plant")
    check(table_size(networks) <= 1,
      site.name .. ": its machines are split over " .. table_size(networks) .. " electric networks")

  end
end

local function watch_drive()
  for _, drive in pairs(storage.drive and storage.drive.trains or {}) do
    if drive.loco.valid and not drive.arrived then
      local train = drive.loco.train
      if train.state == defines.train_state.wait_station and train.station == drive.stop then
        drive.arrived = {
          tick = game.tick,
          dx = drive.loco.position.x - drive.expected[1],
          dy = drive.loco.position.y - drive.expected[2],
        }
      end
    end
  end
end

-- Runs every SAMPLE ticks. Drills, labs and steam engines have no production counter,
-- so each one seen working is noted; and any machine short of power is counted.
local function sample()
  local surface = game.surfaces["nauvis"]
  for _, site in ipairs(storage.sites) do
    service_trains(surface, site)
    if site.kind ~= "process" then
      for _, machine in pairs(machines_of(surface, site)) do
        if machine.status == defines.entity_status.working then
          storage.seen_working[machine.unit_number] = true
        end
      end
    end
    -- Shortages only count once the grid has been connected and the boilers are up.
    for _, entity in ipairs(game.tick > WIRE_TICK + SAMPLE and not storage.upgrading and consumers_of(surface, site) or {}) do
      local status = entity.status
      if status == defines.entity_status.low_power or status == defines.entity_status.no_power then
        storage.power_trouble[site.name] = (storage.power_trouble[site.name] or 0) + 1
        break
      end
    end
  end
  keep_researching(game.forces.player)
end

-- The map generator can add the odd tree to a chunk a moment after reporting it
-- generated, so the mod clears each site's ground a second time a second after building
-- it. This check runs once that has happened.
local function check_ground()
  local surface = game.surfaces["nauvis"]
  for _, site in ipairs(storage.sites) do
    local crowding, wet = nature_trouble(surface, site)
    check(not crowding, site.name .. ": " .. tostring(crowding))
    check(wet == 0, site.name .. ": " .. wet .. " entities are standing on water")
  end
end

local function check_flow()
  local surface = game.surfaces["nauvis"]
  local force = game.forces.player
  local minutes = (FLOW_TICK - RATE_TICK) / 3600
  out(("%-34s %-10s %9s %9s"):format("site", "producing", "made/min", "expected"))
  for _, site in ipairs(storage.sites) do
    local machines = machines_of(surface, site)
    local produced = 0
    for _, machine in pairs(machines) do
      local counts = machine.type == "assembling-machine" or machine.type == "furnace"
      if (counts and machine.products_finished > 0) or storage.seen_working[machine.unit_number] then
        produced = produced + 1
      end
    end
    -- A power plant nobody is wired to has nothing to do.
    if not (site.kind == "power" and site.customers == 0) then
      check(produced == #machines, ("%s: only %d of %d machines ever produced"):format(site.name, produced, #machines))
    end
    local producing = produced .. "/" .. #machines

    if site.kind == "lab" then
      out(("%-34s %-10s"):format(site.name, producing))
    elseif site.kind == "power" then
      local coal = delivered(site, 1)
      check(coal > 200, site.name .. ": the coal train was not unloaded (" .. coal .. " coal taken off)")
      local megawatts = 0
      for _, engine in pairs(find_in_site(surface, site, { type = "generator" })) do
        megawatts = megawatts + engine.energy_generated_last_tick * 60 / 1e6
      end
      out(("%-34s %-10s %7.1f MW, %d coal unloaded"):format(site.name, producing, megawatts, coal))
    else
      local rate = (stock(surface, site) - site.stock_at_rate_tick) / minutes
      site.measured = rate
      local expected = expected_per_minute(surface, site)
      local what = site.kind == "home" and "rail" or site.output
      check(rate > 0, site.name .. ": no " .. what .. " arrived at its station in a minute of running")
      if expected then
        check(rate >= 0.8 * expected, ("%s: delivers %d/min, well under the %d/min it should"):format(site.name, rate, expected))
      end
      out(("%-34s %-10s %9d %9s  %s"):format(site.name, producing, rate, expected and ("%d"):format(expected) or "-", what))
    end
    if site.train_out then
      local wagon = site.train_out.wagons[1]
      local loaded = site.shipped + (site.fluid_output and wagon.get_fluid_count(site.output) or wagon.get_item_count(site.output))
      check(loaded > 0, site.name .. ": no " .. site.output .. " was loaded onto the train at the pick-up platform")
    end
    -- It is the middle of the night: every lamp should be lit.
    local lamps, lit = find_in_site(surface, site, { name = "small-lamp" }), 0
    for _, lamp in ipairs(lamps) do
      if lamp.status == defines.entity_status.working then
        lit = lit + 1
      end
    end
    check(lit == #lamps, ("%s: only %d of %d lamps are lit at night"):format(site.name, lit, #lamps))
  end

  -- Technologies needing blue science take longer than this check waits, so one that is
  -- under way counts as proof that the labs are using all three kinds of pack.
  local finished, uses = 0, {}
  local function note(technology)
    for _, pack in pairs(technology.research_unit_ingredients) do
      uses[pack.name] = true
    end
  end
  for name, technology in pairs(force.technologies) do
    if technology.researched and not storage.researched_at_start[name] then
      finished = finished + 1
      note(technology)
    end
  end
  local current = force.current_research
  if current and force.research_progress > 0.05 then
    note(current)
  end
  check(finished > 0, "the labs finished no research")
  for _, pack in ipairs({ "automation-science-pack", "logistic-science-pack", "chemical-science-pack" }) do
    check(uses[pack], "the labs researched nothing that needs " .. pack)
  end
  out(("research: %d technologies finished, now %d%% through %s"):format(
    finished, force.research_progress * 100, current and current.name or "nothing"))

  -- More of the map has generated since setup. Sites in chunks nobody has charted yet
  -- are still waiting for their tag; everything near home must have one by now.
  local tagged = 0
  for i, site in ipairs(remote.call("railway-tycoon", "sites")) do
    if site.tagged then
      tagged = tagged + 1
    end
    check(site.tagged or i > #storage.sites, site.name .. ": no map tag although it is near home")
    if i > #storage.sites then
      -- These sites were built as the map generated on its own, the way it does in play.
      local crowding, wet = nature_trouble(surface, site)
      check(not crowding, site.name .. " (generated in play): " .. tostring(crowding))
      check(wet == 0, site.name .. " (generated in play): " .. wet .. " entities are standing on water")
      check(#site.failed == 0, site.name .. " (generated in play): " .. #site.failed .. " entities could not be placed")
    end
  end
  local tags = #force.find_chart_tags(surface)
  check(tags == tagged, ("expected %d map tags, found %d"):format(tagged, tags))

  local drive = storage.drive
  if drive then
    for which, train in pairs(drive.trains) do
      if check(train.arrived, ("drive test: the train never reached the %s platform of %s"):format(which, drive.site.name)) then
        check(train.arrived.dx == 0 and train.arrived.dy == 0,
          ("drive test: train stopped %.2f,%.2f away from where the %s platform expects it"):format(train.arrived.dx, train.arrived.dy, which))
        if train.cargo then
          local left = left_in(train)
          check(left < 0.9 * train.loaded,
            ("drive test: the drop-off platform barely unloaded the train (%d %s left)"):format(left, train.cargo))
        else
          local loaded = train.wagons[1].get_item_count(drive.site.output)
          check(loaded > 0, "drive test: the pick-up platform loaded no " .. drive.site.output)
          out(("%-34s drove in at tick %d and loaded %d %s"):format(drive.site.name, train.arrived.tick, loaded, drive.site.output))
        end
      end
    end
  end
end

-- Money: everything the test's trains have unloaded at the sites must have been paid
-- for at what it is worth, and the pay must buy things.
local function check_money()
  local surface = game.surfaces["nauvis"]
  local function value(item)
    return remote.call("railway-tycoon", "value", item)
  end
  local owed = 0
  for _, site in ipairs(storage.sites) do
    for i, platform in ipairs(site.platforms) do
      if site.trains_in[i] and platform.item then
        owed = owed + delivered(site, i) * value(platform.item)
      end
    end
  end
  local drive = storage.drive and storage.drive.trains["drop-off"]
  if drive and drive.cargo then
    owed = owed + (drive.loaded - left_in(drive)) * value(drive.cargo)
  end

  local book = remote.call("railway-tycoon", "money")
  out(("money: $%d earned for deliveries worth $%d; a rail costs $%d, a locomotive $%d, a cargo wagon $%d"):format(
    book.earned, owed, remote.call("railway-tycoon", "price", "rail"),
    remote.call("railway-tycoon", "price", "locomotive"), remote.call("railway-tycoon", "price", "cargo-wagon")))
  -- A train parked by the test is first looked at a moment after it starts unloading,
  -- so a little of every load goes unpaid.
  check(book.earned > 0.97 * owed and book.earned <= owed + 1,
    ("money: deliveries worth $%d were paid $%d"):format(owed, book.earned))
  check(value("iron-ore") == 1 and value("iron-plate") == 1 and value("steel-plate") == 5 and value("iron-gear-wheel") == 2,
    "money: ore, plates, steel and gears are not worth 1, 1, 5 and 2")

  -- Money is in the production statistics: earned as coins produced, spent as coins
  -- consumed. Nothing but fuel has been bought yet. The statistics keep less precision
  -- than the mod's own books, so the figures agree to a part in a thousand.
  local coins = game.forces.player.get_item_production_statistics(surface)
  check(math.abs(coins.get_input_count("coin") - book.earned) < 0.001 * book.earned,
    ("money: $%d earned but %d coins produced in the statistics"):format(book.earned, coins.get_input_count("coin")))
  check(math.abs(coins.get_output_count("coin") - book.fuel_bill) < 0.001 * book.fuel_bill + 1,
    ("money: $%d spent on fuel but %d coins consumed in the statistics"):format(book.fuel_bill, coins.get_output_count("coin")))

  local player = game.players[1]
  local rails, price = player.get_item_count("rail"), remote.call("railway-tycoon", "price", "rail")
  local got = remote.call("railway-tycoon", "buy", 1, "rail", 10)
  local after = remote.call("railway-tycoon", "money")
  check(got == 10 and player.get_item_count("rail") == rails + 10, "money: buying 10 rails did not put 10 rails in the player's inventory")
  check(math.abs(book.balance - after.balance - 10 * price) < 0.001, "money: 10 rails did not cost 10 times the price of one")
  check(after.earned == book.earned, "money: buying changed the total earned")
  check(remote.call("railway-tycoon", "buy", 1, "transport-belt", 5) == 5 and remote.call("railway-tycoon", "buy", 1, "inserter", 5) == 5,
    "money: the shop would not sell belts and inserters")
  check(remote.call("railway-tycoon", "buy", 1, "nuclear-reactor", 1) == 0, "money: the shop sold something it does not stock")
  after = remote.call("railway-tycoon", "money")
  check(remote.call("railway-tycoon", "buy", 1, "locomotive", 1000000) == 0, "money: the shop sold more than the balance could pay for")
  check(remote.call("railway-tycoon", "money").balance == after.balance, "money: a refused purchase was charged for")
  if not player.force.recipes["fluid-wagon"].enabled then
    check(remote.call("railway-tycoon", "buy", 1, "fluid-wagon", 1) == 0, "money: the shop sold a fluid wagon before it was researched")
  end

  -- Moving goods out of a wagon and back in must pay once, not every time.
  local function earned()
    remote.call("railway-tycoon", "poll")
    return remote.call("railway-tycoon", "money").earned
  end
  local wagon, item, home
  for _, site in ipairs(storage.sites) do
    if site.kind == "home" then
      home = site
    end
    for i, platform in ipairs(site.platforms) do
      local first = site.trains_in[i] and site.trains_in[i].wagons[1]
      if not wagon and first and first.valid and not platform.fluid and platform.item and first.get_item_count(platform.item) >= 500 then
        wagon, item = first, platform.item
      end
    end
  end
  if check(wagon, "money: no parked wagon has 100 of its cargo left to test with") then
    local worth = value(item)
    local start = earned()
    wagon.remove_item({ name = item, count = 50 })
    local once = earned()
    check(math.abs(once - start - 50 * worth) < 0.001, ("money: taking 50 %s out of a wagon paid $%.2f, expected $%.2f"):format(item, once - start, 50 * worth))
    wagon.insert({ name = item, count = 50 })
    check(earned() == once, "money: putting goods back on a train changed what was earned")
    wagon.remove_item({ name = item, count = 50 })
    check(earned() == once, "money: goods put back on a train were paid for a second time")
    wagon.remove_item({ name = item, count = 30 })
    check(math.abs(earned() - once - 30 * worth) < 0.001, "money: goods unloaded after the reloaded ones were not paid for")
  end

  -- A train a little way outside a site still counts as at it; one far off does not.
  local a = home.area
  local middle = (a[1][2] + a[2][2]) / 2
  check(remote.call("railway-tycoon", "site_near", { x = (a[1][1] + a[2][1]) / 2, y = middle }) == home.name,
    "money: a spot inside the home base is not counted as the home base")
  check(remote.call("railway-tycoon", "site_near", { x = a[1][1] - 8, y = middle }) ~= nil,
    "money: a spot 8 tiles outside a site does not count as at any site")
  check(remote.call("railway-tycoon", "site_near", { x = 100000, y = 100000 }) == nil,
    "money: a spot far from every site counts as at one")

  -- Train fuel: a locomotive with an empty fuel slot is kept burning the chosen fuel and
  -- billed for it; one the player has fuelled is left alone and costs nothing.
  local function fuel_bill()
    remote.call("railway-tycoon", "poll")
    return remote.call("railway-tycoon", "money").fuel_bill
  end
  local locomotive
  for _, site in ipairs(storage.sites) do
    local first = site.kind ~= "oil" and site.train_out and site.train_out.loco
    if not locomotive and first and first.valid then
      locomotive = first
    end
  end
  check(remote.call("railway-tycoon", "money").fuel == "coal", "fuel: coal is not the fuel chosen at the start")
  if check(locomotive and locomotive.get_fuel_inventory().is_empty(), "fuel: no parked locomotive with an empty fuel slot to test with") then
    local burner = locomotive.burner
    local coal = prototypes.item["coal"]
    local cost = remote.call("railway-tycoon", "price", "coal")
    local bill = fuel_bill()
    check(bill > 0, "fuel: nothing has been billed for fuel")
    check(burner.currently_burning and burner.currently_burning.name.name == "coal" and burner.remaining_burning_fuel == coal.fuel_value,
      "fuel: a locomotive with an empty fuel slot is not burning automatic coal")
    check(locomotive.get_fuel_inventory().is_empty(), "fuel: automatic fuel was put in the fuel slot as items")

    -- Fed by hand: not topped up, not billed.
    locomotive.get_fuel_inventory().insert({ name = "coal", count = 5 })
    burner.remaining_burning_fuel = coal.fuel_value / 2
    check(fuel_bill() == bill and burner.remaining_burning_fuel == coal.fuel_value / 2,
      "fuel: a locomotive the player fuelled was topped up or billed")
    -- Slot empty again: topped up, and billed for exactly the half it was missing.
    locomotive.get_fuel_inventory().clear()
    local topped = fuel_bill()
    check(math.abs(topped - bill - cost / 2) < 0.001 and burner.remaining_burning_fuel == coal.fuel_value,
      ("fuel: half a piece of coal was billed $%.2f, expected $%.2f"):format(topped - bill, cost / 2))

    if not player.force.recipes["nuclear-fuel"].enabled then
      check(remote.call("railway-tycoon", "set_fuel", "nuclear-fuel") == false and remote.call("railway-tycoon", "money").fuel == "coal",
        "fuel: nuclear fuel could be chosen before it was researched")
    end
    -- Switched off: nothing is topped up.
    check(remote.call("railway-tycoon", "set_fuel", false) == true, "fuel: automatic fuel could not be switched off")
    burner.remaining_burning_fuel = 0
    check(fuel_bill() == topped and burner.remaining_burning_fuel == 0, "fuel: a locomotive was fuelled with automatic fuel switched off")
    check(remote.call("railway-tycoon", "set_fuel", "coal") == true, "fuel: coal could not be chosen")
    out(("fuel: $%d billed so far for automatic coal at $%d a piece"):format(topped, cost))
  end

  remote.call("railway-tycoon", "open_shop", 1)
  local options = player.gui.screen["railway_tycoon_shop"]["fuel"]["options"].children
  check(#options == 5 and options[2].state and options[2].enabled, "fuel: the shop does not offer five fuel choices with coal chosen")
  local shop = player.gui.screen["railway_tycoon_shop"]
  local button = player.gui.top.mod_gui_top_frame and player.gui.top.mod_gui_top_frame.mod_gui_inner_frame["railway_tycoon_money"]
  check(shop and shop.valid, "money: the shop window did not open")
  check(button and button.caption:find("%$") ~= nil, "money: no balance button at the top of the screen")
end

-- Upgrades ------------------------------------------------------------------------

local function balance()
  return remote.call("railway-tycoon", "money").balance
end

-- The test's copy of a site, brought up to date after the mod has changed the site.
local function refresh(site)
  local now = remote.call("railway-tycoon", "sites")[site.id]
  site.level, site.rects, site.area, site.machines = now.level, now.rects, now.area, now.machines
end

-- The preview's ghosts belong to the player's team, so that the player sees them, and
-- are of display-only copies, so that no robot can build them.
local function count_ghosts(surface)
  local count = 0
  for _, ghost in pairs(surface.find_entities_filtered({ name = "entity-ghost", force = "player" })) do
    if ghost.ghost_name:find("^railway%-tycoon%-preview%-") then
      count = count + 1
      local needs = ghost.ghost_prototype.items_to_place_this
      if not (needs and needs[1] and needs[1].name == "railway-tycoon-preview-token") then
        storage.buildable_ghost = ghost.ghost_name
      end
    end
  end
  return count
end

-- Where the chest for tile `row` of a pick-up platform's second wagon stands: beside
-- the track, on the stop's side of it.
local function spare_chest_spot(stop, row)
  local p, r = on_track(stop, row + 0.5), HEADING[stop.direction][2]
  return { p[1] + 2.5 * r[1], p[2] + 2.5 * r[2] }
end

-- Pay for one site's next level and check what that did to it. Returns whether it grew.
local function upgrade_site(surface, site, options)
  local force, player = game.forces.player, game.players[1]
  local report = remote.call("railway-tycoon", "upgrade_report", site.id)
  if not (report and report.possible) then
    out(("note: %s cannot grow to level %d"):format(site.name, site.level + 1))
    return false
  end
  -- A factory is charged for the machines it had at level 1, a mine for the drills added.
  check(report.price == report.basis * (report.level == 2 and 500 or 1000) and report.basis > 0 and report.machines + report.swapped > 0,
    ("%s: level %d costs $%s for %d machines, adding %d and swapping %d"):format(
      site.name, report.level, tostring(report.price), report.basis, report.machines, report.swapped))
  if site.kind ~= "mine" then
    storage.level1_machines = storage.level1_machines or {}
    storage.level1_machines[site.id] = storage.level1_machines[site.id] or site.machines
    -- Counted without the assemblers that make cable or pipes at a platform.
    check(report.basis <= storage.level1_machines[site.id] and report.basis >= storage.level1_machines[site.id] - 2,
      ("%s: is charged for %d machines but had %d at level 1"):format(site.name, report.basis, storage.level1_machines[site.id]))
  end

  -- Things of the player's standing where the site will grow are picked up, and things
  -- at the station are left alone.
  local obstacles, kept, blocking = {}, nil, 0
  if options.obstruct then
    local a = report.area
    for x = math.floor(a[1][1]) + 1, math.floor(a[2][1]) - 1, 3 do
      for y = math.floor(a[1][2]) + 1, math.floor(a[2][2]) - 1, 3 do
        local spot = { x + 0.5, y + 0.5 }
        -- On open ground, away from the station: some sites grow inside the ground they
        -- already cover, so the old outline is no guide to where the new parts go.
        local open = surface.count_entities_filtered({ position = spot, radius = 7, type = "straight-rail" }) == 0
          and surface.count_entities_filtered({ position = spot, radius = 1.5, force = "player" }) == 0
        if open then
          for _, tree in pairs(surface.find_entities_filtered({ position = spot, radius = 1, type = { "tree", "simple-entity" } })) do
            tree.destroy()
          end
          if surface.can_place_entity({ name = "iron-chest", position = spot, force = "player" }) then
            obstacles[#obstacles + 1] = surface.create_entity({ name = "iron-chest", position = spot, force = "player" })
          end
        end
      end
    end
    local stop = surface.find_entity("train-stop", site.stop_out)
    kept = surface.create_entity({ name = "iron-chest", position = spare_chest_spot(stop, 17), force = "player" })
    check(kept, site.name .. ": the second wagon's ground at the pick-up platform is not free at level 1")
    report = remote.call("railway-tycoon", "upgrade_report", site.id)
    -- The test's own power lines may cross this ground too; only the chests are counted.
    for _, thing in ipairs(report.in_the_way) do
      blocking = blocking + (thing.name == "iron-chest" and 1 or 0)
    end
    check(blocking > 0 and blocking <= #obstacles,
      ("%s: %d chests were put where it will grow and %d of them are reported in the way"):format(site.name, #obstacles, blocking))
  end

  -- Opening a train stop at the site shows the plan, with the new parts as ghosts.
  if options.preview then
    player.opened = nil
    player.opened = surface.find_entity("train-stop", site.stop_out)
    local panel = player.gui.relative["railway_tycoon_site"]
    if check(panel, "upgrade: opening a train stop at " .. site.name .. " showed no upgrade panel") then
      local button = panel.children[#panel.children]
      check(panel.caption == site.name and button.type == "button" and button.tags.railway_tycoon_upgrade == site.id,
        "upgrade: the panel beside a train stop has no upgrade button for its site")
    end
    local ghosts = count_ghosts(surface)
    -- Belts and inserters that are only swapped for faster ones get no ghost; at a mine
    -- with a long trunk belt that can be half the new parts.
    check(ghosts > 0.25 * report.added and ghosts <= report.added,
      ("upgrade: the preview of %s shows %d ghosts for %d new parts"):format(site.name, ghosts, report.added))
    check(not storage.buildable_ghost, "upgrade: a preview ghost could be built by robots: " .. tostring(storage.buildable_ghost))
    check(player.get_item_count("railway-tycoon-preview-token") == 0 and not player.force.recipes["railway-tycoon-preview-token"],
      "upgrade: the item that preview ghosts need can be had")
    player.opened = nil
    check(count_ghosts(surface) == 0 and not player.gui.relative["railway_tycoon_site"], "upgrade: closing the train stop left the preview behind")
    player.opened = surface.find_entity("train-stop", site.stop_out)
    check(count_ghosts(surface) == ghosts, "upgrade: opening the train stop again did not bring the preview back")
  end

  local had, chests = balance(), player.get_item_count("iron-chest")
  local result = remote.call("railway-tycoon", "upgrade", site.id, options.obstruct and player.index or nil)
  if not check(result and result.level == report.level,
    ("%s: upgrading to level %d did not work (balance $%d, price $%d)"):format(site.name, report.level, had, report.price)) then
    return false
  end
  check(result.failed == 0, ("%s: %d parts of level %d could not be built"):format(site.name, result.failed, report.level))
  check(math.abs(had - balance() - report.price) < 0.001, ("%s: level %d did not cost its price"):format(site.name, report.level))
  check(count_ghosts(surface) == 0, site.name .. ": the preview was left behind after upgrading")
  refresh(site)
  check(site.level == report.level, site.name .. ": the site's level did not change")

  if options.obstruct then
    local gone = 0
    for _, chest in ipairs(obstacles) do
      if not chest.valid then
        gone = gone + 1
      end
    end
    check(gone == blocking, ("%s: %d chests were in the way and %d were cleared"):format(site.name, blocking, gone))
    check(player.get_item_count("iron-chest") == chests + gone, site.name .. ": what was in the way did not go to the player who bought the upgrade")
    check(kept and kept.valid, site.name .. ": the upgrade removed something the player had built at the station")
    for _, chest in ipairs(obstacles) do
      if chest.valid then
        chest.destroy()
      end
    end
    if kept and kept.valid then
      -- A platform with something of the player's on its second wagon's ground is left
      -- for the player to finish, so the test finishes it: each tile gets a copy of what
      -- stands seven tiles further up the platform, beside the first wagon.
      local stop = surface.find_entity("train-stop", site.stop_out)
      local r = HEADING[stop.direction][2]
      local built_there = surface.count_entities_filtered({ position = kept.position, radius = 3.5, name = { "wooden-chest", "fast-inserter" } })
      check(built_there <= 18, site.name .. ": the upgrade built on a platform's second wagon ground although the player had built there")
      kept.destroy()
      for row = 15, 20 do
        for _, across in ipairs({ 1.5, 2.5, 3.5 }) do
          -- A stop's centre is on the line between its two rows, so tile row n is n - 0.5 back.
          local here, model = on_track(stop, row - 0.5), on_track(stop, row - 0.5 - 7)
          local pattern = surface.find_entities_filtered({ position = { model[1] + across * r[1], model[2] + across * r[2] }, radius = 0.3, force = "player" })[1]
          surface.create_entity({
            name = pattern.name, position = { here[1] + across * r[1], here[2] + across * r[2] }, direction = pattern.direction, force = "player",
          })
        end
      end
    end
  end

  -- The whole site, old and new, is built, set up and on one electric network.
  local machines = machines_of(surface, site)
  check(#machines == site.machines, ("%s: has %d machines at level %d, but was drawn with %d"):format(site.name, #machines, site.level, site.machines))
  local idle = 0
  for _, machine in ipairs(machines) do
    if machine.type == "assembling-machine" and not machine.get_recipe() then
      idle = idle + 1
    end
  end
  check(idle == 0, ("%s: %d machines have no recipe after upgrading"):format(site.name, idle))
  local sides = (site.stop_out and not site.fluid_output) and 1 or 0
  for _, platform in ipairs(site.platforms) do
    sides = sides + (platform.fluid and 0 or platform.sides)
  end
  local wooden = #find_in_site(surface, site, { name = "wooden-chest" })
  check(wooden == 12 * sides, ("%s: has %d platform chests at level %d, expected %d"):format(site.name, wooden, site.level, 12 * sides))
  if site.level == 3 then
    local fast = 0
    for _, chest in ipairs(find_in_site(surface, site, { name = "wooden-chest" })) do
      fast = fast + surface.count_entities_filtered({ position = chest.position, radius = 1.2, name = "fast-inserter" })
    end
    check(fast == 0, ("%s: %d platform inserters are not bulk inserters at level 3"):format(site.name, fast))
  end
  local a = site.area
  local tagged = false
  for _, tag in pairs(force.find_chart_tags(surface, a)) do
    tagged = tagged or tag.text == site.name .. " (level " .. site.level .. ")"
  end
  check(tagged, site.name .. ": its map tag does not show level " .. site.level)

  -- Two-wagon trains from here on.
  service_trains(surface, site, 2)
  return true
end

-- The test's own power source. An upgraded site draws as much as two or three, and the
-- test has every site on the map running flat out already. Whether the plants can keep
-- up is the player's problem to solve, not this check's.
local function add_power(surface)
  local home
  for _, site in ipairs(storage.sites) do
    home = home or (site.kind == "home" and site)
  end
  local grid = surface.find_entity("big-electric-pole", home.grid)
  local spot = surface.find_non_colliding_position("electric-energy-interface", { home.area[1][1] - 20, home.area[1][2] - 20 }, 40, 1)
  local source = surface.create_entity({ name = "electric-energy-interface", position = spot, force = "player" })
  local pole = surface.create_entity({
    name = "medium-electric-pole", position = surface.find_non_colliding_position("medium-electric-pole", spot, 3, 0.5), force = "player",
  })
  pole.get_wire_connector(defines.wire_connector_id.pole_copper, true).connect_to(
    grid.get_wire_connector(defines.wire_connector_id.pole_copper, true), false)
  check(source.electric_network_id == grid.electric_network_id, "upgrade: the test's own power source is not on the grid")
end

-- Get the map ready for sites to grow: see the comments inside.
local function prepare_upgrades(surface)
  if not storage.upgrading then
    storage.upgrading = true
    storage.rates = {}
    add_power(surface)
    -- The track and poles the test laid to carry power run wherever there was room,
    -- including across ground that sites are about to grow onto and through the room
    -- left at platforms for a second wagon. They have done their job; from here on
    -- every site is wired straight to the home base instead.
    for _, thing in ipairs(storage.power_lines) do
      if thing.valid then
        thing.destroy({ raise_destroy = true })
      end
    end
  end
  local function tie_to_home()
    local home_grid
    for _, site in ipairs(storage.sites) do
      if site.kind == "home" then
        home_grid = surface.find_entity("big-electric-pole", site.grid)
      end
    end
    for _, site in ipairs(storage.sites) do
      local grid = site.grid and surface.find_entity("big-electric-pole", site.grid)
      if grid and grid ~= home_grid then
        grid.get_wire_connector(defines.wire_connector_id.pole_copper, true).connect_to(
          home_grid.get_wire_connector(defines.wire_connector_id.pole_copper, true), false)
      end
    end
  end
  tie_to_home()
end

-- Take sites up a level, paying for each from what the deliveries have earned: the
-- first two of every kind to level 2, and later the first of every kind on to level 3.
local function upgrade_round(target)
  local surface = game.surfaces["nauvis"]
  prepare_upgrades(surface)
  local nth, upgraded, spent, obstructed, previewed = {}, 0, balance(), false, false
  for _, site in ipairs(storage.sites) do
    nth[site.type] = (nth[site.type] or 0) + 1
    local driven = storage.drive and storage.drive.site.id == site.id
    local expandable = site.kind == "process" or site.kind == "lab" or site.kind == "chemical" or site.kind == "mine"
    if expandable and not driven and site.level == target - 1 and nth[site.type] <= (target == 2 and 2 or 1) then
      -- One factory has things in the way and at its station; one mine is previewed.
      local options = {
        obstruct = not obstructed and target == 2 and site.kind == "process" and site.stop_out ~= nil,
        preview = not previewed and site.kind == "mine",
      }
      if upgrade_site(surface, site, options) then
        upgraded = upgraded + 1
        obstructed, previewed = obstructed or options.obstruct, previewed or options.preview
      end
    end
  end
  out(("upgrades: %d sites taken to level %d for $%d"):format(upgraded, target, spent - balance()))
  check(upgraded >= 10, ("only %d sites could be upgraded to level %d"):format(upgraded, target))
end

local function snapshot_upgraded(level)
  local surface = game.surfaces["nauvis"]
  for _, site in ipairs(storage.sites) do
    if site.level == level and site.kind ~= "lab" then
      site.stock_at_upgrade = stock(surface, site)
      site.finished_at_upgrade = {}
      for _, machine in ipairs(machines_of(surface, site)) do
        if machine.type == "assembling-machine" or machine.type == "furnace" then
          site.finished_at_upgrade[machine.unit_number] = machine.products_finished
        end
      end
    end
  end
end

local function check_upgrades(level)
  local surface = game.surfaces["nauvis"]
  local minutes = UPGRADE_MEASURE / 3600
  -- By now the shop and the upgrades have been paid for as well as fuel. Whatever was
  -- earned and not spent is the balance, and the statistics must say the same.
  local book = remote.call("railway-tycoon", "money")
  local coins = game.forces.player.get_item_production_statistics(surface)
  local kept = coins.get_input_count("coin") - coins.get_output_count("coin")
  check(math.abs(kept - book.balance) < 0.002 * book.earned,
    ("money: the statistics show %d coins produced and not consumed, but the balance is $%d"):format(kept, book.balance))
  out(("%-34s %-6s %9s %9s %9s"):format("upgraded site", "level", "made/min", "expected", "level 1"))
  for _, site in ipairs(storage.sites) do
    if site.level == level then
      local crowding, wet = nature_trouble(surface, site)
      check(not crowding, site.name .. " (level " .. level .. "): " .. tostring(crowding))
      check(wet == 0, site.name .. " (level " .. level .. "): " .. wet .. " entities are standing on water")
      -- Old and new, the whole site is on one electric network.
      local networks, unpowered = {}, 0
      for _, entity in ipairs(consumers_of(surface, site)) do
        if entity.is_connected_to_electric_network() then
          networks[entity.electric_network_id] = true
        else
          unpowered = unpowered + 1
        end
      end
      check(unpowered == 0 and table_size(networks) == 1,
        ("%s: at level %d, %d things have no power and the rest are on %d networks"):format(site.name, level, unpowered, table_size(networks)))
      if site.kind == "lab" then
        local working = 0
        for _, lab in ipairs(machines_of(surface, site)) do
          working = working + (lab.status == defines.entity_status.working and 1 or 0)
        end
        check(working >= 0.8 * site.machines, ("%s: only %d of %d labs are working at level %d"):format(site.name, working, site.machines, level))
      else
        local rate = (stock(surface, site) - site.stock_at_upgrade) / minutes
        local expected = expected_per_minute(surface, site)
        if not check(rate >= 0.8 * expected, ("%s: at level %d delivers %d/min, well under the %d/min it should"):format(site.name, level, rate, expected)) then
          -- What is lying on its belts and in its platform chests says where it is stuck.
          local on_belts, in_chests = {}, {}
          for _, belt in ipairs(find_in_site(surface, site, { type = { "transport-belt", "underground-belt", "splitter" } })) do
            for line = 1, belt.get_max_transport_line_index() do
              for _, item in ipairs(belt.get_transport_line(line).get_contents()) do
                on_belts[item.name] = (on_belts[item.name] or 0) + item.count
              end
            end
          end
          for _, chest in ipairs(find_in_site(surface, site, { name = "wooden-chest" })) do
            for _, item in ipairs(chest.get_inventory(defines.inventory.chest).get_contents()) do
              in_chests[item.name] = (in_chests[item.name] or 0) + item.count
            end
          end
          out("      on belts " .. serpent.line(on_belts) .. ", in chests " .. serpent.line(in_chests))
          -- And how much each machine made, in the order they stand along the site.
          local made = {}
          for _, machine in ipairs(machines_of(surface, site)) do
            local before = site.finished_at_upgrade[machine.unit_number]
            if before then
              local status = "?"
              for name, value in pairs(defines.entity_status) do
                if value == machine.status then
                  status = name
                end
              end
              made[#made + 1] = { machine.position.y + machine.position.x * 0.001, machine.products_finished - before,
                status .. " " .. machine.name .. " " .. serpent.line(machine.get_fluid_contents()), machine.position.x }
            end
          end
          table.sort(made, function(a, b) return a[1] < b[1] end)
          local parts = {}
          for _, m in ipairs(made) do
            parts[#parts + 1] = ("%d@%.0f,%.0f(%s)"):format(m[2], m[4], m[1], m[3])
          end
          out("      crafts per machine, by position: " .. table.concat(parts, " "))
          for _, pump in ipairs(find_in_site(surface, site, { name = "offshore-pump" })) do
            local status = "?"
            for name, value in pairs(defines.entity_status) do
              if value == pump.status then
                status = name
              end
            end
            local p = pump.position
            local tiles = {}
            for dy = -3, 3 do
              tiles[#tiles + 1] = surface.get_tile(p.x, p.y + dy).name
            end
            local row = {}
            for dx = -3, 3 do
              row[#row + 1] = surface.get_tile(p.x + dx, p.y).name
            end
            out(("      pump at %.1f,%.1f facing %d is %s, holds %s; tiles north to south %s; west to east %s"):format(
              p.x, p.y, pump.direction, status, serpent.line(pump.get_fluid_contents()), table.concat(tiles, ","), table.concat(row, ",")))
          end
          local stop = surface.find_entity("train-stop", site.stop_out)
          out("      stop faces " .. stop.direction .. " at " .. serpent.line(stop.position) .. ", area " .. serpent.line(site.area))
        end
        out(("%-34s %-6d %9d %9d %9d  %s"):format(site.name, level, rate, expected, site.measured or 0, site.output))
        storage.rates[site.id] = storage.rates[site.id] or { name = site.name, [1] = site.measured }
        storage.rates[site.id][level] = rate
      end
    end
  end
end

-- What each upgraded site delivered at each level, in full ordinary belts (900 a minute).
local function report_belts()
  out(("%-34s %8s %8s %8s   belts of output"):format("site", "level 1", "level 2", "level 3"))
  local ids = {}
  for id in pairs(storage.rates) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local r = storage.rates[id]
    local function belts(rate)
      return rate and ("%.2f"):format(rate / 900) or "-"
    end
    out(("%-34s %8s %8s %8s"):format(r.name, belts(r[1]), belts(r[2]), belts(r[3])))
  end
end

local function finish()
  for name, samples in pairs(storage.power_trouble) do
    check(false, name .. ": machines ran short of power in " .. samples .. " samples")
  end
  out(("%d checks passed, %d failed"):format(storage.passed, #storage.failures))
  script.finish_test(#storage.failures == 0)
end

-- Rendering needs graphics, which a headless test run does not have, so run.sh starts
-- a normal windowed game for it. That game has no --test-arg; run.sh enables an empty
-- marker mod instead. The sites get a minute of fast-forwarded running first so the
-- belts and chests in the pictures are full.
local function take_shots()
  local shots, seen = {}, {}
  local zoom = 0.75
  for _, site in ipairs(storage.sites) do
    if not seen[site.type] then
      seen[site.type] = true
      local a = site.area
      shots[#shots + 1] = {
        name = site.type,
        position = { (a[1][1] + a[2][1]) / 2, (a[1][2] + a[2][2]) / 2 },
        resolution = { math.ceil((a[2][1] - a[1][1] + 6) * 32 * zoom), math.ceil((a[2][2] - a[1][2] + 6) * 32 * zoom) },
        zoom = zoom,
      }
    end
  end
  -- The home cell and the ring of eight cells around it.
  shots[#shots + 1] = { name = "overview", position = { 0, 0 }, resolution = { 3000, 3000 }, zoom = 3000 / (576 * 32) }
  shots[#shots + 1] = { name = "overview-wide", position = { 0, 0 }, resolution = { 4000, 4000 }, zoom = 4000 / (1344 * 32) }
  for _, shot in ipairs(shots) do
    game.take_screenshot({
      surface = "nauvis",
      position = shot.position,
      resolution = shot.resolution,
      zoom = shot.zoom,
      path = "railway-tycoon-render/" .. shot.name .. ".jpg",
      quality = 90,
      show_entity_info = true,
      daytime = 0,
      hide_clouds = true,
      force_render = true,
    })
  end
  -- The player's own view with the shop open, to see the balance button and the shop.
  local player = game.players[1]
  if player then
    remote.call("railway-tycoon", "open_shop", player.index)
    game.take_screenshot({
      player = player,
      resolution = { player.display_resolution.width, player.display_resolution.height },
      zoom = 0.5,
      path = "railway-tycoon-render/shop.jpg",
      quality = 90,
      show_gui = true,
      daytime = 0,
      force_render = true,
    })
  end
  game.set_wait_for_screenshots_to_finish()

end

-- Pictures of one site of every kind that can grow, at each level in turn and always
-- framed the same way, on the ground it will cover when fully grown.
local function level_shots(level)
  local surface = game.surfaces["nauvis"]
  if not storage.levels then
    storage.levels = {}
    local seen = {}
    for _, site in ipairs(storage.sites) do
      local driven = storage.drive and storage.drive.site.id == site.id
      local expandable = site.kind == "process" or site.kind == "lab" or site.kind == "chemical" or site.kind == "mine"
      if expandable and not driven and not seen[site.type] then
        local frame = site.reserve and site.reserve[1]
        if site.kind == "mine" then
          local report = remote.call("railway-tycoon", "upgrade_report", site.id)
          if report and report.possible then
            frame = { { site.area[1][1] - 2, site.area[1][2] - 18 }, { site.area[2][1] + 2, site.area[2][2] + 18 } }
          end
        end
        if frame then
          seen[site.type] = true
          site.frame = frame
          storage.levels[#storage.levels + 1] = site
        end
      end
    end
  end
  local zoom = 0.5
  for _, site in ipairs(storage.levels) do
    if level > 1 and site.level == level - 1 then
      local report = remote.call("railway-tycoon", "upgrade_report", site.id)
      if report and report.possible and remote.call("railway-tycoon", "upgrade", site.id) then
        refresh(site)
        service_trains(surface, site, 2)
      end
    end
  end
  storage.level_shots_due = level
end

local function take_level_shots()
  local level = storage.level_shots_due
  local zoom = 0.5
  for _, site in ipairs(storage.levels) do
    if site.level == level then
      local a = site.frame
      game.take_screenshot({
        surface = "nauvis",
        position = { (a[1][1] + a[2][1]) / 2, (a[1][2] + a[2][2]) / 2 },
        resolution = { math.ceil((a[2][1] - a[1][1] + 4) * 32 * zoom), math.ceil((a[2][2] - a[1][2] + 4) * 32 * zoom) },
        zoom = zoom,
        path = ("railway-tycoon-render/levels/%s-%d.jpg"):format(site.type, level),
        quality = 90,
        show_entity_info = true,
        daytime = 0,
        hide_clouds = true,
        force_render = true,
      })
    end
  end
  game.set_wait_for_screenshots_to_finish()
end

-- Night falls, and a second round of pictures is taken once the lamps have come on.
local function nightfall()
  local surface = game.surfaces["nauvis"]
  storage.night = {}
  for _, site in ipairs(storage.sites) do
    if not storage.night[site.type] and (site.type == "smelter" or site.type == "iron-ore" or site.kind == "home"
      or site.type == "lab" or site.type == "power-plant") then
      storage.night[site.type] = site
    elseif site.type == "smelter" and site.level == 1 and not storage.panel_site then
      -- A smelter still at level 1, to show what the player sees before upgrading it.
      storage.panel_site = site
    end
  end
  surface.daytime = 0.5
  surface.freeze_daytime = true
end

local function take_night_shots()
  local zoom = 0.75
  for type, site in pairs(storage.night) do
    local a = site.area
    game.take_screenshot({
      surface = "nauvis",
      position = { (a[1][1] + a[2][1]) / 2, (a[1][2] + a[2][2]) / 2 },
      resolution = { math.ceil((a[2][1] - a[1][1] + 6) * 32 * zoom), math.ceil((a[2][2] - a[1][2] + 6) * 32 * zoom) },
      zoom = zoom,
      path = "railway-tycoon-render/night-" .. type .. ".jpg",
      quality = 90,
      show_entity_info = true,
      hide_clouds = true,
      force_render = true,
    })
  end
  -- The player standing at a level 1 smelter with one of its train stops open.
  local player, shown = game.players[1], storage.panel_site
  if player and shown then
    local surface = game.surfaces["nauvis"]
    local stop = surface.find_entity("train-stop", shown.stop_out)
    player.teleport(surface.find_non_colliding_position("character", stop.position, 8, 0.5))
    player.gui.screen["railway_tycoon_shop"].destroy()
    player.opened = stop
    local a = shown.reserve[1]
    storage.panel_at = { (a[1][1] + a[2][1]) / 2, (a[1][2] + a[2][2]) / 2 }
  end
  game.set_wait_for_screenshots_to_finish()
end

-- A few ticks later, so that the window has been drawn.
local function take_panel_shot()
  local player = game.players[1]
  if player and storage.panel_at then
    -- With the player standing among the ghosts, wearing a roboport: no robot should
    -- have gone to build one, and no alert should be nagging about missing materials.
    local alerts = 0
    for _, by_type in pairs(player.get_alerts({ type = defines.alert_type.no_material_for_construction })) do
      for _, list in pairs(by_type) do
        alerts = alerts + #list
      end
    end
    local surface = game.surfaces["nauvis"]
    out(("preview: %d ghosts shown, %d missing-material alerts, %d robots out, %d of 20 robots still in the inventory"):format(
      count_ghosts(surface), alerts,
      surface.count_entities_filtered({ type = "construction-robot" }), player.get_item_count("construction-robot")))
    game.take_screenshot({
      surface = "nauvis",
      position = storage.panel_at,
      resolution = { 1600, 1600 },
      zoom = 0.5,
      path = "railway-tycoon-render/upgrade-preview.jpg",
      quality = 90,
      show_entity_info = true,
      force_render = true,
    })
    game.take_screenshot({
      player = player,
      position = storage.panel_at,
      resolution = { player.display_resolution.width, player.display_resolution.height },
      zoom = 0.5,
      path = "railway-tycoon-render/upgrade-panel.jpg",
      quality = 90,
      show_gui = true,
      force_render = true,
    })
  end
  game.set_wait_for_screenshots_to_finish()
end

local function step(event)
  local tick = event.tick
  local surface = game.surfaces["nauvis"]
  if tick >= GENERATE_TICK and tick < SETUP_TICK then
    -- The mod builds the home cell and two rings around it before the first tick. The
    -- third ring, where the blue science sites are, is built as the map generates
    -- there; the test hurries that along by generating a chunk in each of its cells.
    if tick == GENERATE_TICK then
      for cx = -RINGS, RINGS do
        for cy = -RINGS, RINGS do
          surface.request_to_generate_chunks({ cx * 192, cy * 192 }, 0)
        end
      end
    end
    surface.force_generate_chunk_requests()
  elseif tick == SETUP_TICK then
    setup()
    if MODE == "render" then
      game.speed = 30
    end
  elseif tick > SETUP_TICK then
    watch_drive()
    if tick % SAMPLE == 0 then
      sample()
    end
    if tick == GROUND_TICK then
      check_ground()
    end
    if tick == WIRE_TICK then
      wire()
    end
    if tick == RATE_TICK then
      for _, site in ipairs(storage.sites) do
        if site.kind ~= "lab" and site.kind ~= "power" then
          site.stock_at_rate_tick = stock(surface, site)
        end
      end
    end
    if MODE == "render" then
      local settle = 600 -- ticks for a site's belts to fill after it has grown
      if tick == RENDER_TICK - 600 then
        -- Clears away the test's own power lines, so that they are not in the pictures.
        prepare_upgrades(surface)
      elseif tick == RENDER_TICK then
        game.speed = 1
        take_shots()
        level_shots(1)
        take_level_shots()
      elseif tick == RENDER_TICK + 10 then
        level_shots(2)
      elseif tick == RENDER_TICK + 10 + settle then
        take_level_shots()
      elseif tick == RENDER_TICK + 20 + settle then
        level_shots(3)
      elseif tick == RENDER_TICK + 20 + 2 * settle then
        take_level_shots()
      elseif tick == RENDER_TICK + 30 + 2 * settle then
        nightfall()
      elseif tick == RENDER_TICK + 210 + 2 * settle then
        take_night_shots()
      elseif tick == RENDER_TICK + 230 + 2 * settle then
        take_panel_shot()
      elseif tick == RENDER_TICK + 260 + 2 * settle then
        -- run.sh waits for this file, then closes the game.
        helpers.write_file("railway-tycoon-render/done.txt", "done\n")
      end
      return
    end
    if tick == FLOW_TICK then
      check_flow()
      check_money()
    end
    -- A full run first watches for power shortages until END_TICK; a quick one goes
    -- straight on to the upgrades.
    local upgrade_tick = MODE == "quick" and FLOW_TICK or END_TICK
    local round = UPGRADE_SETTLE + UPGRADE_MEASURE
    if tick == upgrade_tick then
      upgrade_round(2)
    elseif tick == upgrade_tick + UPGRADE_SETTLE then
      snapshot_upgraded(2)
    elseif tick == upgrade_tick + round then
      check_upgrades(2)
      upgrade_round(3)
    elseif tick == upgrade_tick + round + UPGRADE_SETTLE then
      snapshot_upgraded(3)
    elseif tick == upgrade_tick + 2 * round then
      check_upgrades(3)
      report_belts()
      finish()
    end
  end
end

script.on_event(defines.events.on_tick, function(event)
  if not MODE then
    return
  end
  local ok, err = xpcall(step, debug.traceback, event)
  if not ok then
    out("ERROR " .. tostring(err))
    script.finish_test(false)
  end
end)

-- The freeplay intro is a dialog that pauses the game until someone clicks it away.
script.on_init(function()
  if MODE == "render" and remote.interfaces["freeplay"] then
    remote.call("freeplay", "set_skip_intro", true)
  end
end)
