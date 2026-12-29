-- The first of the two things this mod adds to the game's prototypes: an invisible electric pole.
-- The control script keeps one under every piece of rail, so that whatever the player
-- joins by rail is joined electrically too. It supplies no power to anything itself; it
-- only carries it. Nothing vanilla is changed.

local pole = table.deepcopy(data.raw["electric-pole"]["medium-electric-pole"])
pole.name = "railway-tycoon-rail-pole"
pole.hidden = true
pole.flags = {
  "placeable-neutral", "placeable-off-grid", "not-on-map", "not-blueprintable", "not-deconstructable",
  "not-upgradable", "not-repairable", "not-flammable", "hide-alt-info", "not-in-kill-statistics",
}
pole.minable = nil
pole.placeable_by = nil
pole.fast_replaceable_group = nil
pole.next_upgrade = nil
pole.corpse = nil
pole.dying_explosion = nil
pole.water_reflection = nil
pole.radius_visualisation_picture = nil
pole.active_picture = nil
pole.light = nil
pole.open_sound = nil
pole.close_sound = nil
pole.working_sound = nil
pole.selectable_in_game = false
pole.collision_mask = { layers = {} }
pole.collision_box = { { -0.1, -0.1 }, { 0.1, 0.1 } }
pole.selection_box = { { -0.1, -0.1 }, { 0.1, 0.1 } }
pole.drawing_box_vertical_extension = 0
pole.supply_area_distance = 0
-- No reach at all: the game never wires this pole to anything by itself. The control
-- script makes every connection, and its wires are not held to reach. See rail_power.
pole.maximum_wire_distance = 0
pole.draw_copper_wires = false
pole.draw_circuit_wires = false
pole.track_coverage_during_drag_building = false
pole.pictures = {
  layers = { { filename = "__core__/graphics/empty.png", priority = "low", width = 1, height = 1, direction_count = 1 } },
}
local point = { copper = { 0, 0 }, red = { 0, 0 }, green = { 0, 0 } }
pole.connection_points = { { shadow = point, wire = point } }

data:extend({ pole })

-- Version 0.1.2 upgraded a site by swapping its machines and inserters for faster
-- copies. Sites now grow instead (scripts/upgrade.lua), and nothing builds these copies
-- any more. They stay defined so that a game saved by 0.1.2 loads with its machines in
-- place; the upgrade module then swaps them back for the ordinary ones.
local LEVELS = { 2, 3 }
local MACHINES = {
  { "assembling-machine", "assembling-machine-2", "crafting_speed" },
  { "assembling-machine", "chemical-plant", "crafting_speed" },
  { "assembling-machine", "oil-refinery", "crafting_speed" },
  { "furnace", "electric-furnace", "crafting_speed" },
  { "lab", "lab", "researching_speed" },
  { "mining-drill", "electric-mining-drill", "mining_speed" },
  { "mining-drill", "pumpjack", "mining_speed" },
}
local INSERTERS = { "fast-inserter", "long-handed-inserter" }

local function levelled(type, name, level)
  local copy = table.deepcopy(data.raw[type][name])
  copy.name = "railway-tycoon-" .. name .. "-" .. level
  copy.localised_name = { "railway-tycoon.levelled-name", { "entity-name." .. name }, tostring(level) }
  copy.localised_description = { "railway-tycoon.levelled-description", tostring(level) }
  copy.placeable_by = { item = name, count = 1 }
  copy.next_upgrade = nil
  copy.hidden_in_factoriopedia = true
  copy.flags = copy.flags or {}
  table.insert(copy.flags, "not-blueprintable")
  return copy
end

local function times(energy, factor)
  local amount, unit = energy:match("^([%d%.]+)%s*(%a+)$")
  return (tonumber(amount) * factor) .. unit
end

for _, level in ipairs(LEVELS) do
  for _, machine in ipairs(MACHINES) do
    local copy = levelled(machine[1], machine[2], level)
    copy[machine[3]] = (copy[machine[3]] or 1) * level
    copy.energy_usage = times(copy.energy_usage, level)
    data:extend({ copy })
  end
  for _, name in ipairs(INSERTERS) do
    local copy = levelled("inserter", name, level)
    -- Carrying two or three items a swing moves two or three times as much.
    copy.stack_size_bonus = (copy.stack_size_bonus or 0) + level - 1
    data:extend({ copy })
  end
end

-- Upgrade previews. Before a player buys a site its next level, the new parts are shown
-- as ghosts. They have to belong to the player's own team to be drawn for them, and
-- ghosts of ordinary entities would send the team's construction robots out to build
-- them. So the ghosts are of copies made here, which look the same but can only be
-- placed with an item that does not exist anywhere in the game. Nothing ever builds
-- one of these for real.
--
-- scripts/upgrade.lua shows a ghost for anything that has a copy here.
local PREVIEWED = {
  "transport-belt", "fast-transport-belt", "express-transport-belt",
  "underground-belt", "fast-underground-belt", "express-underground-belt",
  "splitter", "fast-splitter", "express-splitter",
  "fast-inserter", "long-handed-inserter", "bulk-inserter",
  "assembling-machine-2", "assembling-machine-3", "electric-furnace", "lab", "electric-mining-drill",
  "oil-refinery", "chemical-plant", "offshore-pump", "pipe", "pipe-to-ground",
  "medium-electric-pole", "small-lamp", "wooden-chest", "radar",
}
data:extend({
  {
    type = "item",
    name = "railway-tycoon-preview-token",
    icon = "__base__/graphics/icons/blueprint.png",
    stack_size = 1,
    hidden = true,
    hidden_in_factoriopedia = true,
  },
})
for _, name in ipairs(PREVIEWED) do
  for _, prototypes_of_type in pairs(data.raw) do
    local original = prototypes_of_type[name]
    if original and original.collision_box and original.type ~= "item" then
      local copy = table.deepcopy(original)
      copy.name = "railway-tycoon-preview-" .. name
      copy.localised_name = { "entity-name." .. name }
      copy.placeable_by = { item = "railway-tycoon-preview-token", count = 1 }
      copy.next_upgrade = nil
      copy.hidden = true
      copy.hidden_in_factoriopedia = true
      data:extend({ copy })
      break
    end
  end
end
