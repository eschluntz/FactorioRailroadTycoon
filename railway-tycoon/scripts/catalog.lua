-- Every kind of site that can appear on the map.
--
-- kind = "mine":    drills on a natural resource patch, with a pick-up platform.
-- kind = "process": a block of machines with one drop-off platform per ingredient and a
--                   pick-up platform for the product. Assembler sites take their
--                   ingredients and product from the vanilla recipe, so nothing is
--                   rebalanced here.
-- kind = "lab":     a block of labs with a drop-off platform per science pack.
-- kind = "power":   boilers and steam engines fed by a coal drop-off platform.
-- kind = "home":    the starting base that turns iron plates into rails.
--
-- A process site handles up to four solid ingredients and no fluids. Its machine count
-- is worked out from what its belts and inserters can carry, so that no machine stands
-- idle and no belt is left half used; see plan_works.

local catalog = {}

local LANE = 7.5 -- items per second on one lane of a basic transport belt
local FAST_INSERTER = 2.3 -- items per second, before any stack size research
local LONG_INSERTER = 1.15
local PLATFORM_INSERTERS = 6 -- a platform serves one wagon, with an inserter for each of its six tiles
-- A block holds two columns of machines beside the platforms: eight each, or seven
-- when a second input belt has to cross over the top as well.
local BLOCK_MACHINES, BLOCK_MACHINES_FAR = 16, 14

-- Ingredients that are bulky to haul and quick to make. A site that needs one takes
-- what it is made of instead, and makes it at the platform: see layouts' staged platform.
local MADE_ON_SITE = { ["copper-cable"] = true, ["pipe"] = true }
local STAGE_MACHINES = 2

local function pretty(item)
  local s = item:gsub("-", " ")
  return s:sub(1, 1):upper() .. s:sub(2)
end

local function mine(resource)
  return { kind = "mine", resource = resource, output = resource, icon = resource, label = pretty(resource) .. " mine" }
end

-- `grow` says how the site gets bigger when upgraded; see layouts.process.
local function works(recipe, grow)
  return { kind = "process", machine = "assembling-machine-2", recipe = recipe, icon = recipe, grow = grow }
end

local types = {
  ["home"] = { kind = "home", icon = "rail", label = "Home base", platforms = { { item = "iron-plate" } } },
  -- 20 boilers and 40 steam engines: 36 MW, which a full belt of coal keeps going.
  ["power-plant"] = { kind = "power", icon = "steam-engine", label = "Power plant", count = 20, platforms = { { item = "coal", double = true } } },

  ["iron-ore"] = mine("iron-ore"),
  ["copper-ore"] = mine("copper-ore"),
  ["coal"] = mine("coal"),
  ["stone"] = mine("stone"),

  -- One smelter serves iron, copper and steel: it smelts whichever of these the trains
  -- bring. The platform takes nothing else, so it cannot empty a locomotive of its fuel.
  ["smelter"] = {
    kind = "process",
    machine = "electric-furnace",
    count = BLOCK_MACHINES,
    platforms = { { accepts = { "iron-ore", "copper-ore", "iron-plate" }, double = true } },
    has_output = true,
    icon = "electric-furnace",
    label = "Smelter",
  },

  ["iron-gear-wheel"] = works("iron-gear-wheel", "length"),
  -- Copper cable is bulky to haul, so the circuit works takes copper plates and makes
  -- its own cable: modules of three cable assemblers feeding two circuit assemblers
  -- inserter to inserter. See layouts.circuits.
  ["electronic-circuit"] = {
    kind = "process",
    machine = "assembling-machine-2",
    recipe = "electronic-circuit",
    cable = "copper-cable",
    modules = 2,
    icon = "electronic-circuit",
  },
  ["transport-belt"] = works("transport-belt", "length"),
  ["inserter"] = works("inserter", "length"),
  ["automation-science-pack"] = works("automation-science-pack", "tier"),
  ["logistic-science-pack"] = works("logistic-science-pack", "tier"),
  ["advanced-circuit"] = works("advanced-circuit", "tier"),
  ["engine-unit"] = works("engine-unit", "tier"),
  ["chemical-science-pack"] = works("chemical-science-pack", "tier"),

  -- Oil. Crude is pumped at fields on natural oil and is the only fluid that travels by
  -- train. A plastic or sulfur works refines it on site and ships a solid.
  ["crude-oil"] = { kind = "oil", resource = "crude-oil", output = "crude-oil", fluid_output = true, icon = "pumpjack", label = "Oil field" },
  ["plastic-bar"] = {
    kind = "chemical", recipe = "plastic-bar", solid = "coal",
    refineries = 4, refinery_top = 2, plants = 2, plant_top = 6, more_refineries = 2, more_plants = 1,
    icon = "plastic-bar", label = "Plastic works",
  },
  ["sulfur"] = {
    kind = "chemical", recipe = "sulfur", water = true,
    refineries = 2, refinery_top = 4, plants = 1, plant_top = 14, more_refineries = 1, more_plants = 0,
    icon = "sulfur", label = "Sulfur works",
  },

  ["lab"] = {
    kind = "lab",
    machine = "lab",
    count = 14,
    platforms = {
      { item = "automation-science-pack" },
      { item = "logistic-science-pack" },
      { item = "chemical-science-pack" },
    },
    icon = "lab",
    label = "Research lab",
  },
}

-- Decide how an assembler site is laid out and how much it makes. This mirrors
-- layouts.process.
--
-- An ingredient arrives on one lane of a belt (a single platform) or on a whole belt (a
-- double platform, unloading both sides of the train). The first belt runs right beside
-- the machines and each takes from it with two fast inserters; if there is a second
-- belt, it lies beyond the first, and each machine has one fast inserter on the near
-- belt and one long-handed inserter on the far one. The product leaves through one fast
-- inserter per machine onto a belt that both columns of machines fill.
--
--   one ingredient:    a double platform, one belt.
--   two ingredients:   two single platforms sharing the lanes of one belt, or two double
--                      platforms with a belt each, whichever makes more.
--   three or four:     single platforms; the first two share the near belt.
local function plan_works(machine, recipe)
  local made = recipe.products[1].amount
  local speed = prototypes.entity[machine].get_crafting_speed() / recipe.energy
  local n = #recipe.ingredients

  -- What a platform can put on its lane each second. One that makes its ingredient on
  -- site is also limited by its two assemblers, each emptied by three fast inserters.
  local function lane(ingredient, double)
    local stage = MADE_ON_SITE[ingredient.name] and prototypes.recipe[ingredient.name]
    if not stage then
      return (double and 2 or 1) * LANE
    end
    local each = prototypes.entity[machine].get_crafting_speed() / stage.energy * stage.products[1].amount
    return math.min(LANE, STAGE_MACHINES * math.min(each, 3 * FAST_INSERTER))
  end

  local function evaluate(double, far_from)
    -- The product leaves on one belt, through the pick-up platform's six inserters.
    local supply = math.min(2 * LANE, PLATFORM_INSERTERS * FAST_INSERTER) / made
    local near, far = 0, 0
    for i, ingredient in ipairs(recipe.ingredients) do
      supply = math.min(supply, lane(ingredient, double) / ingredient.amount)
      if i >= far_from then
        far = far + ingredient.amount
      else
        near = near + ingredient.amount
      end
    end
    local per_machine = math.min(speed, FAST_INSERTER / made, (far > 0 and 1 or 2) * FAST_INSERTER / near)
    if far > 0 then
      per_machine = math.min(per_machine, LONG_INSERTER / far)
    end
    local limit = far > 0 and BLOCK_MACHINES_FAR or BLOCK_MACHINES
    local count = math.max(1, math.min(limit, math.ceil(supply / per_machine)))
    return { double = double, count = count, crafts = math.min(supply, count * per_machine) }
  end

  local plan
  if n == 1 then
    plan = evaluate(true, 2)
  elseif n == 2 then
    plan = evaluate(false, 3)
    local wide = evaluate(true, 2)
    if wide.crafts > plan.crafts * 1.05 then
      plan = wide
    end
  else
    plan = evaluate(false, 3)
  end
  plan.rate = plan.crafts * made * 60
  return plan
end

local resolved = {}

-- Returns the definition for a site type with platforms, output, label, machine count
-- and expected output per minute (`rate`, where it can be known) filled in.
-- `platforms` lists what arrives by train, west to east.
function catalog.get(id)
  local def = resolved[id]
  if def then
    return def
  end
  def = types[id] or error("unknown site type " .. tostring(id))
  def.id = id
  if def.kind == "chemical" then
    -- Output is set by how much petroleum gas the refineries make, up to what the
    -- chemical plants can use.
    local recipe = prototypes.recipe[def.recipe]
    local oil = prototypes.recipe["basic-oil-processing"]
    local gas_made = def.refineries * prototypes.entity["oil-refinery"].get_crafting_speed() / oil.energy * oil.products[1].amount
    local gas_used = 0
    for _, ingredient in ipairs(recipe.ingredients) do
      if ingredient.name == oil.products[1].name then
        gas_used = ingredient.amount
      end
    end
    local crafts = math.min(gas_made / gas_used, def.plants * prototypes.entity["chemical-plant"].get_crafting_speed() / recipe.energy)
    def.output = recipe.products[1].name
    def.has_output = true
    def.rate = crafts * recipe.products[1].amount * 60
    def.platforms = { { item = "crude-oil", fluid = true } }
    if def.solid then
      def.platforms[2] = { item = def.solid }
    end
  elseif def.recipe then
    local recipe = prototypes.recipe[def.recipe]
    def.output = recipe.products[1].name
    def.has_output = true
    def.label = def.label or (pretty(def.output) .. " works")

    if def.modules then
      -- Each module's two circuit assemblers run flat out, fed copper on a full belt.
      local cable = prototypes.recipe[def.cable]
      def.platforms = { { item = cable.ingredients[1].name, double = true }, { item = recipe.ingredients[1].name } }
      def.count = 5 * def.modules
      def.rate = 2 * def.modules * prototypes.entity[def.machine].get_crafting_speed() / recipe.energy * 60
    else
      if #recipe.ingredients > 4 then
        error(def.recipe .. " has more than four ingredients")
      end
      local plan = plan_works(def.machine, recipe)
      def.platforms = {}
      for _, ingredient in ipairs(recipe.ingredients) do
        if ingredient.type ~= "item" then
          error(def.recipe .. " needs a fluid, which sites cannot handle yet")
        end
        local platform = { item = ingredient.name, double = plan.double }
        if MADE_ON_SITE[ingredient.name] then
          platform.stage = ingredient.name
          platform.item = prototypes.recipe[ingredient.name].ingredients[1].name
        end
        def.platforms[#def.platforms + 1] = platform
      end
      def.count = plan.count
      def.rate = plan.rate
    end
  end
  resolved[id] = def
  return def
end

return catalog
