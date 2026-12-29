-- Upgrading sites: money buys a site a second and a third level, and it grows.
--
-- A factory's layout is drawn afresh for each level (scripts/layouts.lua), each level
-- making as much again as the first: more blocks of machines away from the station, a
-- longer block, a mirror image sharing the belts, or faster assemblers, depending on the
-- kind of factory. A mine gets another line of drills north or south of the ones it has,
-- on whatever ore is left. An upgrade builds whatever differs between the drawing of the
-- level the site is at and the drawing of the next.
--
-- The new ground is cleared first: trees, rocks and cliffs go and water is filled in.
-- Buildings in the way are overwritten. Whatever the player had there is picked up into
-- the inventory of whoever bought the upgrade, so nothing is lost. Before buying, the
-- player sees the new parts as ghosts on the ground, for as long as the train stop's
-- window is open, and a red box round everything of theirs that would be picked up.
--
-- The station is treated gently, because players rebuild stations to suit themselves.
-- Nothing there is ever moved or removed. Belts and inserters still standing where the
-- site put them are swapped for faster ones in place, and a platform gets its second
-- wagon's inserters and chests only if the player has not rebuilt it: the first wagon's
-- chests are where they were and the second wagon's ground is empty.
--
-- The player opens any train stop at a site to see its level and buy the next one.
-- The price is per machine added, so a big mine costs more to upgrade than a small one.

local Canvas = require("scripts.canvas")
local catalog = require("scripts.catalog")
local layouts = require("scripts.layouts")
local money = require("scripts.money")
local util = require("util")
local world = require("scripts.world")

local upgrade = {}

-- Dollars for each machine: for a factory, each machine it had at level 1, since every
-- level adds that much output again however it does it; for a mine, each drill added.
local PRICE_PER_MACHINE = { [2] = 500, [3] = 1000 }
local BELT_PER_MINUTE = 900 -- a full ordinary belt, the unit output is shown in
-- What a pick-up platform can load in a minute at each level: one wagon's six fast
-- inserters, then two wagons', then two wagons' bulk inserters. The last is as measured
-- in game: taking things off a moving belt, bulk inserters do little better than fast ones.
local PLATFORM_PER_MINUTE = { 828, 1656, 1900 }

local PANEL = "railway_tycoon_site"
local PREVIEW = "railway-tycoon-preview-" -- display-only copies of entities; see data.lua
local RAIL_POLE = "railway-tycoon-rail-pole"
local RED = { r = 1, g = 0.2, b = 0.2 }

-- Things standing on the ground that cannot simply be picked up.
local VEHICLE = {
  ["locomotive"] = true, ["cargo-wagon"] = true, ["fluid-wagon"] = true, ["artillery-wagon"] = true,
  ["car"] = true, ["spider-vehicle"] = true,
}
local IS_NATURE = {}
for _, type in ipairs(world.NATURE) do
  IS_NATURE[type] = type ~= "resource"
end
local RAIL = {
  ["straight-rail"] = true, ["curved-rail-a"] = true, ["curved-rail-b"] = true, ["half-diagonal-rail"] = true,
  ["rail-ramp"] = true, ["elevated-straight-rail"] = true, ["elevated-curved-rail-a"] = true,
  ["elevated-curved-rail-b"] = true, ["elevated-half-diagonal-rail"] = true,
}

function upgrade.level(site)
  return site.level or 1
end

-- Planning ------------------------------------------------------------------------

-- A mine's next line of drills goes on whichever side has the most ore left that is
-- clear of every other site. Returns the mine's args with the line added, and its
-- drawing; or nil and why not.
local function next_mine(site)
  local surface = game.surfaces[site.surface]
  local ox, oy = site.origin.x, site.origin.y
  local reach = 3 * 8 + 8
  local ore = {}
  local area = { { site.area[1][1] - 8, site.area[1][2] - reach }, { site.area[2][1] + 8, site.area[2][2] + reach } }
  for _, patch in pairs(surface.find_entities_filtered({ area = area, type = "resource", name = site.output })) do
    ore[(math.floor(patch.position.x) - ox) * 65536 + math.floor(patch.position.y) - oy] = true
  end
  local def = catalog.get(site.type)
  local blocker
  for _, line in ipairs(layouts.next_mine_lines(site.args, function(x, y)
    return ore[x * 65536 + y]
  end)) do
    local args = util.table.deepcopy(site.args)
    args.lines = args.lines or {}
    args.lines[#args.lines + 1] = { row = line.row, north = line.north, south = line.south }
    local canvas = layouts.mine(def, args)
    blocker = world.near_a_site(world.rects_at(site.origin, canvas), 0, site)
    if not blocker then
      return args, canvas
    end
  end
  if blocker then
    return nil, nil, { "railway-tycoon.upgrade-no-room", blocker.name }
  end
  return nil, nil, { "railway-tycoon.upgrade-no-ore" }
end

-- Work out a site's next level: what would be built, what is in the way and what it
-- costs. Returns nil if the site has no next level at all. Otherwise a plan, whose
-- `problem` is set (to a localised reason) if the upgrade cannot go ahead as things are.
function upgrade.plan(site)
  local level = upgrade.level(site) + 1
  if not layouts.expands(site.kind) or level > layouts.MAX_LEVEL then
    return nil
  end
  local plan = { level = level, added = {}, removed = {}, in_the_way = {}, machines = 0, swapped = 0 }
  if (site.layout or 1) ~= layouts.VERSION then
    plan.problem = { "railway-tycoon.upgrade-old" }
    return plan
  end
  local from = world.canvas_of(site)
  if site.kind == "mine" then
    plan.args, plan.canvas, plan.problem = next_mine(site)
  else
    plan.canvas = layouts.get(site.type, site.quarters, level).canvas
    local blocker = world.near_a_site(world.rects_at(site.origin, plan.canvas), 0, site)
    if blocker then
      plan.problem = { "railway-tycoon.upgrade-no-room", blocker.name }
    end
  end
  if not plan.canvas then
    return plan
  end
  plan.added, plan.removed = plan.canvas:changes_from(from)
  -- Machines the level adds, and machines it swaps for faster ones where they stand.
  local replaced = {}
  for _, e in ipairs(plan.removed) do
    if e.tag == "machine" then
      replaced[e.x .. "," .. e.y] = true
    end
  end
  for _, e in ipairs(plan.added) do
    if e.tag == "machine" and not e.station then
      if replaced[e.x .. "," .. e.y] then
        plan.swapped = plan.swapped + 1
      else
        plan.machines = plan.machines + 1
      end
    end
  end
  plan.basis = plan.machines
  if site.kind ~= "mine" then
    plan.basis = 0
    for _, e in ipairs(layouts.get(site.type, site.quarters, 1).canvas.ents) do
      if e.tag == "machine" and not e.station then
        plan.basis = plan.basis + 1
      end
    end
  end
  plan.price = math.max(1, plan.basis) * PRICE_PER_MACHINE[level]

  -- What stands where the new parts go.
  local surface = game.surfaces[site.surface]
  local seen = {}
  for _, e in ipairs(plan.added) do
    if not e.station then
      for _, thing in ipairs(upgrade.standing_on(surface, site, e)) do
        if not seen[thing.unit_number or thing] and not upgrade.same_ladder(thing, e, site) then
          seen[thing.unit_number or thing] = true
          plan.in_the_way[#plan.in_the_way + 1] = thing
          if VEHICLE[thing.type] then
            plan.problem = plan.problem or { "railway-tycoon.upgrade-vehicle" }
          end
        end
      end
    end
  end
  -- The site's own parts that the new drawing replaces are not the player's.
  local own = {}
  for _, e in ipairs(plan.removed) do
    own[e.name .. "|" .. (site.origin.x + e.x + e.w / 2) .. "|" .. (site.origin.y + e.y + e.h / 2)] = true
  end
  local theirs = {}
  for _, thing in ipairs(plan.in_the_way) do
    if not own[thing.name .. "|" .. thing.position.x .. "|" .. thing.position.y] then
      theirs[#theirs + 1] = thing
    end
  end
  plan.in_the_way = theirs
  return plan
end

-- The team's buildings standing on the tiles a drawn entity would cover.
function upgrade.standing_on(surface, site, e)
  local ox, oy = site.origin.x, site.origin.y
  local found = {}
  -- Well inside the tiles: an offshore pump next door overhangs its own tile a little.
  local box = { { ox + e.x + 0.25, oy + e.y + 0.25 }, { ox + e.x + e.w - 0.25, oy + e.y + e.h - 0.25 } }
  for _, thing in pairs(surface.find_entities_filtered({ area = box, force = "player" })) do
    if thing.name ~= RAIL_POLE and thing.type ~= "character" then
      found[#found + 1] = thing
    end
  end
  return found
end

-- Which of a drawing's pads, the ground beside a platform's second wagon, are still as
-- the site left them: nothing on the pad, and the first wagon's six chests where they
-- were. The second wagon's inserters and chests go in only there. A platform with
-- anything else is one the player has rebuilt, and is theirs to finish.
function upgrade.empty_pads(surface, site, canvas)
  local empty = {}
  for i, pad in ipairs(canvas.pads or {}) do
    local chests = 0
    for _, thing in ipairs(upgrade.standing_on(surface, site,
      { x = pad.intact.x1, y = pad.intact.y1, w = pad.intact.x2 - pad.intact.x1, h = pad.intact.y2 - pad.intact.y1 })) do
      chests = chests + (thing.type == "container" and 1 or 0)
    end
    empty[i] = chests == 6
      and #upgrade.standing_on(surface, site, { x = pad.x1, y = pad.y1, w = pad.x2 - pad.x1, h = pad.y2 - pad.y1 }) == 0
  end
  return empty
end

-- Whether a building is the slower (or the same) kind of the thing drawn at exactly its
-- spot, to be swapped where it stands rather than cleared away.
function upgrade.same_ladder(thing, e, site)
  local a, b = Canvas.RUNG[thing.name], Canvas.RUNG[e.name]
  local same_spot = math.abs(thing.position.x - (site.origin.x + e.x + e.w / 2)) < 0.01
    and math.abs(thing.position.y - (site.origin.y + e.y + e.h / 2)) < 0.01
  if not same_spot then
    return false
  end
  return thing.name == e.name or (a ~= nil and b ~= nil and a.ladder == b.ladder)
end

-- How much the site makes a minute at a level, where that can be known in advance.
-- `machines` is the number of drills a mine would have.
local function output_per_minute(site, level, machines)
  local def = catalog.get(site.type)
  if def.rate then
    return math.min(def.rate * level, PLATFORM_PER_MINUTE[level])
  elseif site.kind == "mine" then
    local drill = prototypes.entity["electric-mining-drill"]
    local each = drill.mining_speed / prototypes.entity[site.output].mineable_properties.mining_time * 60
    return math.min(machines * each, PLATFORM_PER_MINUTE[level])
  end
  return nil
end

-- Building ------------------------------------------------------------------------

-- Put `name` where `entity` is, keeping what it holds and how it is set up.
local function swap(entity, name)
  local surface, kind = entity.surface, entity.type
  local keep = {}
  if kind == "inserter" then
    keep.use_filters = entity.use_filters
    keep.filters = {}
    for slot = 1, entity.filter_slot_count do
      keep.filters[slot] = entity.get_filter(slot)
    end
  elseif kind == "assembling-machine" then
    keep.recipe, keep.quality = entity.get_recipe()
  end
  local build = {
    name = name,
    position = entity.position,
    direction = entity.direction,
    force = entity.force,
    quality = entity.quality,
    type = kind == "underground-belt" and entity.belt_to_ground_type or nil,
    fast_replace = true,
    spill = false,
    create_build_effect_smoke = false,
  }
  local made = surface.create_entity(build)
  if not made then
    return nil
  end
  if keep.use_filters then
    made.use_filters = true
    for slot, filter in pairs(keep.filters) do
      made.set_filter(slot, filter)
    end
  end
  if keep.recipe and not made.get_recipe() then
    made.set_recipe(keep.recipe, keep.quality)
  end
  return made
end

-- Take a building off the ground: into the player's inventory if there is a player,
-- and for good otherwise.
local function clear_away(thing, player)
  if not thing.valid then
    return
  end
  if player and player.valid and thing.prototype.mineable_properties.minable and player.mine_entity(thing, true) then
    return
  end
  if thing.valid then
    thing.destroy({ raise_destroy = true })
  end
end

-- Build a plan. Returns how many of its parts could not be built.
local function apply(site, plan, player)
  local surface, force = game.surfaces[site.surface], game.forces.player
  local ox, oy = site.origin.x, site.origin.y
  local from = world.canvas_of(site)
  plan.canvas:clear_ground(surface, force, ox, oy, world.NATURE, site.keep)
  plan.canvas:flood(surface, ox, oy, #from.ponds + 1)

  -- The site's own parts that the new drawing has something else in place of. Ones that
  -- only change speed are left for the swap below.
  for _, e in ipairs(plan.removed) do
    if not e.station then
      local old = surface.find_entity(e.name, Canvas.world_position(ox, oy, e))
      local swapped = false
      for _, a in ipairs(plan.added) do
        if a.x == e.x and a.y == e.y and Canvas.RUNG[a.name] and Canvas.RUNG[e.name] and Canvas.RUNG[a.name].ladder == Canvas.RUNG[e.name].ladder then
          swapped = true
        end
      end
      if old and not swapped then
        old.destroy({ raise_destroy = true })
      end
    end
  end

  local failed = 0
  local empty_pads = upgrade.empty_pads(surface, site, plan.canvas)
  for _, e in ipairs(plan.added) do
    local there = upgrade.standing_on(surface, site, e)
    local mate
    for _, thing in ipairs(there) do
      if upgrade.same_ladder(thing, e, site) then
        mate = thing
      end
    end
    if mate then
      -- Already there, or there as a slower kind: swap it where it stands. Away from the
      -- station it is also turned to face the way the new drawing has it, since a belt
      -- that ended a trunk at one level carries it on at the next.
      local a, b = Canvas.RUNG[mate.name], Canvas.RUNG[e.name]
      if a and b and a.rung < b.rung then
        mate = swap(mate, e.name)
        failed = failed + (mate and 0 or 1)
      end
      local direction = Canvas.world_direction(e)
      if mate and not e.station and direction and mate.direction ~= direction then
        mate.direction = direction
      end
    elseif e.station then
      -- At the station, only onto empty ground, and for a second wagon's parts only
      -- if all of that ground is empty.
      if #there == 0 and (e.pad == nil or empty_pads[e.pad]) then
        Canvas.place(surface, force, ox, oy, e)
      end
    else
      -- Anywhere else, whatever is in the way goes. Track is left until last, because a
      -- curve's outline covers ground that the rail itself does not.
      local spot = { name = e.name, position = Canvas.world_position(ox, oy, e), direction = Canvas.world_direction(e), force = force }
      for _, thing in ipairs(there) do
        if not RAIL[thing.type] then
          clear_away(thing, player)
        end
      end
      for _, thing in ipairs(there) do
        if thing.valid and not surface.can_place_entity(spot) then
          clear_away(thing, player)
        end
      end
      local made = Canvas.place(surface, force, ox, oy, e)
      if not made then
        failed = failed + 1
      elseif made.type == "mining-drill" and site.kind == "mine" then
        -- A drill should dig up one thing.
        local p = made.position
        for _, ore in pairs(surface.find_entities_filtered({ area = { { p.x - 2.5, p.y - 2.5 }, { p.x + 2.5, p.y + 2.5 } }, type = "resource" })) do
          if ore.name ~= site.output then
            ore.destroy()
          end
        end
      end
    end
  end

  local old_text = world.tag_text(site)
  site.level = plan.level
  site.expanded = true
  site.args = plan.args or site.args
  site.rects = world.rects_at(site.origin, plan.canvas)
  site.area = world.area_at(site.origin, plan.canvas:bbox())
  site.machines = 0
  for _, e in ipairs(plan.canvas.ents) do
    site.machines = site.machines + (e.tag == "machine" and 1 or 0)
  end
  local p = site.tag_position
  for _, tag in pairs(force.find_chart_tags(surface, { { p.x - 1, p.y - 1 }, { p.x + 1, p.y + 1 } })) do
    if tag.text == old_text then
      tag.text = world.tag_text(site)
    end
  end
  return failed
end

-- Buy the site its next level out of the team's balance. `player`, if given, receives
-- whatever of the team's was in the way. Returns the new level and how many parts could
-- not be built, or nil and a localised reason.
function upgrade.buy(site, player)
  local plan = upgrade.plan(site)
  if not plan then
    return nil, { "railway-tycoon.upgrade-none" }
  elseif plan.problem then
    return nil, plan.problem
  end
  if not money.spend(plan.price) then
    return nil, { "railway-tycoon.shop-cannot-afford", money.dollars(plan.price) }
  end
  upgrade.clear_previews(site)
  local failed = apply(site, plan, player)
  game.forces.player.print({ "railway-tycoon.upgrade-done", site.name, plan.level })
  return plan.level, failed
end

-- Preview ---------------------------------------------------------------------------

local function clear_preview(player_index)
  local preview = storage.previews and storage.previews[player_index]
  if not preview then
    return
  end
  for _, ghost in ipairs(preview.ghosts) do
    if ghost.valid then
      ghost.destroy()
    end
  end
  for _, box in ipairs(preview.boxes) do
    if box.valid then
      box.destroy()
    end
  end
  storage.previews[player_index] = nil
end

-- Take down every player's preview of a site, when the site is about to change.
function upgrade.clear_previews(site)
  for index, preview in pairs(storage.previews or {}) do
    if preview.site == site.id then
      clear_preview(index)
    end
  end
end

-- Show a player what a plan would build: the new parts as ghosts, and a red box round
-- each thing of theirs that is in the way. The ghosts are the team's own, or the player
-- would not see them, but they are ghosts of display-only copies that nothing can build.
local function show_preview(player, site, plan)
  clear_preview(player.index)
  storage.previews = storage.previews or {}
  local preview = { site = site.id, ghosts = {}, boxes = {} }
  storage.previews[player.index] = preview
  local surface = game.surfaces[site.surface]
  local ox, oy = site.origin.x, site.origin.y
  local empty_pads = upgrade.empty_pads(surface, site, plan.canvas)
  for _, e in ipairs(plan.added) do
    local there = upgrade.standing_on(surface, site, e)
    local shown = (#there == 0 or not e.station) and (e.pad == nil or empty_pads[e.pad])
    for _, thing in ipairs(there) do
      if upgrade.same_ladder(thing, e, site) then
        shown = false
      end
    end
    if shown and prototypes.entity[PREVIEW .. e.name] then
      preview.ghosts[#preview.ghosts + 1] = surface.create_entity({
        name = "entity-ghost",
        inner_name = PREVIEW .. e.name,
        position = Canvas.world_position(ox, oy, e),
        direction = Canvas.world_direction(e),
        force = "player",
        type = e.ug,
        recipe = e.recipe,
        create_build_effect_smoke = false,
      })
    end
  end
  for _, thing in ipairs(plan.in_the_way) do
    if thing.valid then
      local box = thing.bounding_box
      preview.boxes[#preview.boxes + 1] = rendering.draw_rectangle({
        color = RED, width = 3, filled = false, surface = surface, players = { player },
        left_top = box.left_top, right_bottom = box.right_bottom,
      })
    end
  end
end

-- The screen --------------------------------------------------------------------

local function close(player)
  local panel = player.gui.relative[PANEL]
  if panel then
    panel.destroy()
  end
  clear_preview(player.index)
end

local function belts(per_minute)
  return ("%.2f"):format(per_minute / BELT_PER_MINUTE)
end

-- A panel beside the train stop window, for a stop that stands at a site.
function upgrade.show(player, site)
  close(player)
  local panel = player.gui.relative.add({
    type = "frame",
    name = PANEL,
    direction = "vertical",
    caption = site.name,
    anchor = { gui = defines.relative_gui_type.train_stop_gui, position = defines.relative_gui_position.right },
  })
  local function line(caption, style)
    local label = panel.add({ type = "label", caption = caption, style = style })
    label.style.single_line = false
    label.style.maximal_width = 300
    return label
  end
  if not layouts.expands(site.kind) then
    line({ "railway-tycoon.upgrade-none" })
    return panel
  end
  local level = upgrade.level(site)
  line({ "railway-tycoon.upgrade-level", level, layouts.MAX_LEVEL }, "caption_label")
  local made = output_per_minute(site, level, site.machines or 0)
  if made then
    line({ "railway-tycoon.upgrade-makes", util.format_number(math.floor(made + 0.5)), site.output, belts(made) })
  end
  local plan = upgrade.plan(site)
  if not plan then
    line({ "railway-tycoon.upgrade-full" })
    return panel
  elseif not plan.canvas then
    line(plan.problem)
    return panel
  end

  if plan.machines == 0 and plan.swapped > 0 then
    line({ "railway-tycoon.upgrade-about-swap", plan.level, plan.swapped })
  else
    line({ "railway-tycoon.upgrade-about-" .. (site.kind == "mine" and "mine" or "factory"), plan.level, plan.machines })
  end
  local next_made = output_per_minute(site, plan.level, (site.machines or 0) + plan.machines)
  if next_made then
    line({ "railway-tycoon.upgrade-will-make", util.format_number(math.floor(next_made + 0.5)), site.output, belts(next_made) })
  end
  -- A view of the ground the site would cover, with the new parts shown as ghosts.
  local area = world.area_at(site.origin, plan.canvas:bbox())
  local width, height = area[2][1] - area[1][1] + 6, area[2][2] - area[1][2] + 6
  local camera = panel.add({
    type = "camera",
    position = { (area[1][1] + area[2][1]) / 2, (area[1][2] + area[2][2]) / 2 },
    surface_index = site.surface,
    zoom = math.min(300 / (32 * width), 220 / (32 * height)),
  })
  camera.style.width, camera.style.height = 300, 220
  camera.style.top_margin = 4
  show_preview(player, site, plan)

  local theirs = #plan.in_the_way
  if plan.problem then
    line(plan.problem).style.font_color = RED
  elseif theirs > 0 then
    line({ "railway-tycoon.upgrade-in-the-way", theirs }).style.font_color = RED
  end
  panel.add({
    type = "button",
    caption = { "railway-tycoon.upgrade-buy", plan.level, money.dollars(plan.price) },
    enabled = plan.problem == nil,
    tags = { railway_tycoon_upgrade = site.id },
  }).style.top_margin = 8
  return panel
end

function upgrade.on_gui_opened(event)
  if not (storage.active and storage.money) then
    return
  end
  local player = game.get_player(event.player_index)
  close(player)
  local stop = event.entity
  if stop and stop.valid and stop.type == "train-stop" then
    local site = money.site_at(stop.surface, stop.position)
    if site then
      upgrade.show(player, site)
    end
  end
end

function upgrade.on_gui_closed(event)
  if storage.active and event.entity and event.entity.valid and event.entity.type == "train-stop" then
    close(game.get_player(event.player_index))
  end
end

function upgrade.on_gui_click(event)
  local element = event.element
  if not (storage.active and storage.money and element and element.valid and element.tags) then
    return
  end
  local site = element.tags.railway_tycoon_upgrade and storage.sites[element.tags.railway_tycoon_upgrade]
  if site then
    local player = game.get_player(event.player_index)
    local level, problem = upgrade.buy(site, player)
    if level then
      upgrade.show(player, site)
    else
      player.create_local_flying_text({ text = problem, create_at_cursor = true })
    end
  end
end

-- Plain data about a site's next level, for the remote interface.
function upgrade.report(site)
  local plan = upgrade.plan(site)
  if not plan then
    return nil
  end
  local in_the_way = {}
  for _, thing in ipairs(plan.in_the_way) do
    in_the_way[#in_the_way + 1] = { name = thing.name, position = thing.position }
  end
  return {
    level = plan.level,
    price = plan.price,
    basis = plan.basis,
    machines = plan.machines,
    swapped = plan.swapped,
    possible = plan.canvas ~= nil and plan.problem == nil,
    added = #plan.added,
    in_the_way = in_the_way,
    area = plan.canvas and world.area_at(site.origin, plan.canvas:bbox()) or nil,
  }
end

-- Sites upgraded by version 0.1.2 were sped up where they stood instead of growing.
-- Put them back as they were built and give the money back, so that they can be
-- upgraded properly.
function upgrade.migrate()
  for _, site in ipairs(storage.sites or {}) do
    if site.level and not site.expanded then
      local surface = game.surfaces[site.surface]
      local machines = 0
      for _, rect in ipairs(site.rects) do
        for _, entity in pairs(surface.find_entities_filtered({ area = rect, force = "player" })) do
          local original = entity.name:match("^railway%-tycoon%-(.+)%-[23]$")
          local rung = Canvas.RUNG[entity.name]
          if original then
            machines = machines + (entity.type ~= "inserter" and 1 or 0)
            swap(entity, original)
          elseif rung and rung.rung > 1 and (rung.ladder == Canvas.BELT or rung.ladder == Canvas.UNDERGROUND or rung.ladder == Canvas.SPLITTER) then
            swap(entity, rung.ladder[1])
          end
        end
      end
      local old_text = world.tag_text(site)
      storage.money.balance = storage.money.balance + machines * (500 + (site.level == 3 and 1500 or 0))
      site.level = nil
      local p = site.tag_position
      for _, tag in pairs(game.forces.player.find_chart_tags(surface, { { p.x - 1, p.y - 1 }, { p.x + 1, p.y + 1 } })) do
        if tag.text == old_text then
          tag.text = site.name
        end
      end
    end
  end
end

return upgrade
