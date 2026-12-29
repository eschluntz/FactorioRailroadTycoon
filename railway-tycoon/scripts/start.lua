-- What a new game starts with: rail and power-line technology, a chest of parts, and no crash site.

local start = {}

-- Railways to build with, and big electric poles to wire the sites to a power plant.
local START_TECHNOLOGIES = { "railway", "automated-rail-transportation", "electric-energy-distribution-1" }

local KIT = {
  { name = "rail", count = 300 },
  { name = "locomotive", count = 4 },
  { name = "cargo-wagon", count = 4 },
  { name = "train-stop", count = 10 },
  { name = "rail-signal", count = 50 },
  { name = "rail-chain-signal", count = 50 },
  { name = "big-electric-pole", count = 50 },
  { name = "medium-electric-pole", count = 50 },
  { name = "coal", count = 500 },
  { name = "landfill", count = 500 },
  { name = "cliff-explosives", count = 30 },
  { name = "car", count = 1 },
}

local function research_with_prerequisites(technology)
  if technology.researched then
    return
  end
  for _, prerequisite in pairs(technology.prerequisites) do
    research_with_prerequisites(prerequisite)
  end
  technology.researched = true
end

function start.remove_enemies(surface)
  local settings = surface.map_gen_settings
  local control = settings.autoplace_controls and settings.autoplace_controls["enemy-base"]
  if control then
    control.size = 0
    surface.map_gen_settings = settings
  end
  for _, entity in pairs(surface.find_entities_filtered({ force = "enemy" })) do
    entity.destroy()
  end
end

function start.research(force)
  for _, name in ipairs(START_TECHNOLOGIES) do
    research_with_prerequisites(force.technologies[name] or error("no technology named " .. name))
  end
end

function start.fill_kit(chest)
  local inventory = chest.get_inventory(defines.inventory.chest)
  for _, stack in ipairs(KIT) do
    inventory.insert(stack)
  end
end

-- Every player starts wearing modular armor with a personal roboport in it, and
-- carrying construction robots, so they can build from blueprints and ghosts from the
-- first minute. None of the research behind these is unlocked: the player can use what
-- they are given but cannot make more until they have earned the technology.
local ARMOR = "modular-armor"
local ARMOR_EQUIPMENT = {
  { name = "personal-roboport-equipment", count = 1 },
  { name = "battery-equipment", count = 2 },
  { name = "solar-panel-equipment", count = 17 }, -- fills the rest of the 5x5 grid
}
local ROBOTS = { name = "construction-robot", count = 20 }
local REPAIR_PACKS = { name = "repair-pack", count = 100 } -- one stack

function start.equip(player)
  local armor = player.get_inventory(defines.inventory.character_armor)
  if not armor or not armor.is_empty() then
    return
  end
  armor.insert({ name = ARMOR })
  local grid = armor[1].grid
  for _, equipment in ipairs(ARMOR_EQUIPMENT) do
    for _ = 1, equipment.count do
      grid.put({ name = equipment.name })
    end
  end
  player.insert(ROBOTS)
  player.insert(REPAIR_PACKS)
end

-- The freeplay scenario normally drops a crashed ship on the spawn point, where the home base now is.
function start.configure_freeplay()
  if remote.interfaces["freeplay"] then
    remote.call("freeplay", "set_disable_crashsite", true)
    remote.call("freeplay", "set_custom_intro_message", { "railway-tycoon.intro" })
  end
end

return start
