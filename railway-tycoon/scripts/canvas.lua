-- A canvas is a site drawn in local tile coordinates before it exists in the world.
-- Layout code puts entities on it; the canvas rejects overlaps and unwired machines
-- at layout time, then stamps the whole thing onto a surface at a world origin.

local rail_power = require("scripts.rail_power")

local Canvas = {}
Canvas.__index = Canvas

-- Footprint in tiles, as one number for a square or { width, height }.
-- Anything not listed is 1x1.
local SIZE = {
  ["straight-rail"] = 2,
  ["train-stop"] = 2,
  ["big-electric-pole"] = 2,
  ["substation"] = 2,
  ["accumulator"] = 2,
  ["solar-panel"] = 3,
  ["assembling-machine-2"] = 3,
  ["electric-furnace"] = 3,
  ["lab"] = 3,
  ["electric-mining-drill"] = 3,
  ["boiler"] = { 3, 2 },
  ["steam-engine"] = { 3, 5 },
  ["oil-refinery"] = 5,
  ["chemical-plant"] = 3,
  ["storage-tank"] = 3,
  ["pumpjack"] = 3,
  ["pump"] = { 2, 1 }, -- as drawn facing east or west; turning the canvas turns it
  ["radar"] = 3,
  ["assembling-machine-3"] = 3,
}

-- Belts, underground belts and splitters come in three speeds: 15, 30 and 45 items a
-- second. Layouts ask for them by tier.
Canvas.BELT = { "transport-belt", "fast-transport-belt", "express-transport-belt" }
Canvas.UNDERGROUND = { "underground-belt", "fast-underground-belt", "express-underground-belt" }
Canvas.SPLITTER = { "splitter", "fast-splitter", "express-splitter" }
local IS_SPLITTER = {}
for _, name in ipairs(Canvas.SPLITTER) do
  IS_SPLITTER[name] = true
end

-- Things an upgrade swaps for a faster kind where they stand, slowest first.
Canvas.LADDERS = {
  Canvas.BELT, Canvas.UNDERGROUND, Canvas.SPLITTER,
  { "fast-inserter", "bulk-inserter" },
  { "assembling-machine-2", "assembling-machine-3" },
}
Canvas.RUNG = {} -- name -> { ladder, position on it }
for _, ladder in ipairs(Canvas.LADDERS) do
  for rung, name in ipairs(ladder) do
    Canvas.RUNG[name] = { ladder = ladder, rung = rung }
  end
end

-- Supply radius and wire reach, measured from the pole's centre.
local POLE = {
  ["medium-electric-pole"] = { supply = 3.5, wire = 9 },
  ["big-electric-pole"] = { supply = 2, wire = 32 },
  ["substation"] = { supply = 9, wire = 18 },
}

-- Entities that do nothing unless they sit inside a pole's supply area.
local NEEDS_POLE = {
  ["assembling-machine-2"] = true,
  ["electric-furnace"] = true,
  ["lab"] = true,
  ["electric-mining-drill"] = true,
  ["fast-inserter"] = true,
  ["bulk-inserter"] = true,
  ["assembling-machine-3"] = true,
  ["long-handed-inserter"] = true,
  ["steam-engine"] = true,
  ["solar-panel"] = true,
  ["accumulator"] = true,
  ["oil-refinery"] = true,
  ["chemical-plant"] = true,
  ["pump"] = true,
  ["pumpjack"] = true,
  ["radar"] = true,
  ["small-lamp"] = true,
}

local DIR = {
  n = defines.direction.north,
  e = defines.direction.east,
  s = defines.direction.south,
  w = defines.direction.west,
}

function Canvas.new()
  return setmetatable({ ents = {}, ores = {}, ponds = {}, occ = {} }, Canvas)
end

local function key(x, y)
  return (x + 4096) * 8192 + y + 4096
end

function Canvas:free(x, y, w, h)
  for i = x, x + w - 1 do
    for j = y, y + h - 1 do
      if self.occ[key(i, j)] then
        return false
      end
    end
  end
  return true
end

-- Put an entity with its top-left tile at (x, y).
-- opts: dir ("n"/"e"/"s"/"w"), recipe, filter (an item name, or a list of up to five),
--       ug ("input"/"output"), items (stacks to insert once built), tag.
function Canvas:put(name, x, y, opts)
  local size = SIZE[name] or 1
  local w = type(size) == "table" and size[1] or size
  local h = type(size) == "table" and size[2] or size
  if IS_SPLITTER[name] then
    -- A splitter lies across the way it faces.
    local upright = opts.dir == "n" or opts.dir == "s"
    w, h = upright and 2 or 1, upright and 1 or 2
  end
  local e = { name = name, x = x, y = y, w = w, h = h, station = self.in_station or nil }
  for k, v in pairs(opts or {}) do
    e[k] = v
  end
  for i = x, x + w - 1 do
    for j = y, y + h - 1 do
      local other = self.occ[key(i, j)]
      if other then
        error(("layout overlap at %d,%d: %s on top of %s"):format(i, j, name, other.name))
      end
      self.occ[key(i, j)] = e
    end
  end
  self.ents[#self.ents + 1] = e
  return e
end

-- Take entities off the canvas again: everything put after the first `count`, or with
-- `only` given, just that one. For layouts that have to try something and back out.
function Canvas:rollback(count, only)
  for i = #self.ents, (only and 1 or count + 1), -1 do
    local e = self.ents[i]
    if not only or e == only then
      for x = e.x, e.x + e.w - 1 do
        for y = e.y, e.y + e.h - 1 do
          self.occ[key(x, y)] = nil
        end
      end
      table.remove(self.ents, i)
    end
  end
end

function Canvas:belt(x, y, dir, tier)
  return self:put(Canvas.BELT[tier or 1], x, y, { dir = dir })
end

-- A splitter with its top-left tile at (x, y): two tiles down if it faces east or west,
-- two across if it faces north or south.
function Canvas:splitter(x, y, dir, tier)
  return self:put(Canvas.SPLITTER[tier or 1], x, y, { dir = dir })
end

-- An underground belt running from (x, y1) to (x, y2).
function Canvas:shaft(x, y1, y2, tier)
  local dir = y2 > y1 and "s" or "n"
  self:put(Canvas.UNDERGROUND[tier or 1], x, y1, { dir = dir, ug = "input" })
  self:put(Canvas.UNDERGROUND[tier or 1], x, y2, { dir = dir, ug = "output" })
end

-- An underground belt running from (x1, y) to (x2, y).
function Canvas:tunnel(x1, x2, y, tier)
  local dir = x2 > x1 and "e" or "w"
  self:put(Canvas.UNDERGROUND[tier or 1], x1, y, { dir = dir, ug = "input" })
  self:put(Canvas.UNDERGROUND[tier or 1], x2, y, { dir = dir, ug = "output" })
end

-- Fill the inclusive tile rectangle with a resource. Resources do not block entities.
function Canvas:ore(name, x1, y1, x2, y2, amount)
  self.ores[#self.ores + 1] = { name = name, x1 = x1, y1 = y1, x2 = x2, y2 = y2, amount = amount }
end

-- Turn the inclusive tile rectangle into water.
function Canvas:pond(x1, y1, x2, y2)
  self.ponds[#self.ponds + 1] = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

-- Bounding box in local tiles; x2 and y2 are exclusive.
function Canvas:bbox()
  local b = { x1 = math.huge, y1 = math.huge, x2 = -math.huge, y2 = -math.huge }
  for _, e in ipairs(self.ents) do
    b.x1, b.y1 = math.min(b.x1, e.x), math.min(b.y1, e.y)
    b.x2, b.y2 = math.max(b.x2, e.x + e.w), math.max(b.y2, e.y + e.h)
  end
  for _, list in ipairs({ self.ores, self.ponds }) do
    for _, r in ipairs(list) do
      b.x1, b.y1 = math.min(b.x1, r.x1), math.min(b.y1, r.y1)
      b.x2, b.y2 = math.max(b.x2, r.x2 + 1), math.max(b.y2, r.y2 + 1)
    end
  end
  return b
end

local CLOCKWISE = { n = "e", e = "s", s = "w", w = "n" }

-- A copy of the canvas turned clockwise by `quarters` quarter turns about its origin.
-- Rails keep to their 2-tile grid because the origin is on it. A site drawn for trains
-- heading north serves trains heading east after one turn, south after two, and so on.
function Canvas:rotated(quarters)
  local source = self
  for _ = 1, quarters % 4 do
    local turned = Canvas.new()
    for _, e in ipairs(source.ents) do
      local copy = {}
      for k, v in pairs(e) do
        copy[k] = v
      end
      copy.x, copy.y, copy.w, copy.h = -(e.y + e.h), e.x, e.h, e.w
      copy.dir = e.dir and CLOCKWISE[e.dir]
      turned.ents[#turned.ents + 1] = copy
      for i = copy.x, copy.x + copy.w - 1 do
        for j = copy.y, copy.y + copy.h - 1 do
          turned.occ[key(i, j)] = copy
        end
      end
    end
    for _, name in ipairs({ "ores", "ponds" }) do
      for _, r in ipairs(source[name]) do
        -- These rectangles count both their corner tiles, and a tile at row y turns to
        -- column -(y + 1), as the entities above do.
        turned[name][#turned[name] + 1] = { name = r.name, amount = r.amount, x1 = -r.y2 - 1, y1 = r.x1, x2 = -r.y1 - 1, y2 = r.x2 }
      end
    end
    for _, name in ipairs({ "rects", "pads" }) do
      if source[name] then
        turned[name] = {}
        for i, r in ipairs(source[name]) do
          turned[name][i] = { x1 = -r.y2, y1 = r.x1, x2 = -r.y1, y2 = r.x2 }
          if r.intact then
            turned[name][i].intact = { x1 = -r.intact.y2, y1 = r.intact.x1, x2 = -r.intact.y1, y2 = r.intact.x2 }
          end
        end
      end
    end
    turned.platforms = source.platforms
    source = turned
  end
  return source
end

-- The poles on the canvas, as { cx, cy, supply, wire } with the centre in local tiles.
function Canvas:poles()
  local poles = {}
  for _, e in ipairs(self.ents) do
    local p = POLE[e.name]
    if p then
      poles[#poles + 1] = { cx = e.x + e.w / 2, cy = e.y + e.h / 2, supply = p.supply, wire = p.wire }
    end
  end
  return poles
end

-- Whether a w by h footprint at (x, y) would be inside the supply area of one of `poles`.
function Canvas.powered(poles, x, y, w, h)
  for _, p in ipairs(poles) do
    if x < p.cx + p.supply and x + w > p.cx - p.supply and y < p.cy + p.supply and y + h > p.cy - p.supply then
      return true
    end
  end
  return false
end

-- Returns a list of problems: machines outside every supply area, and poles that
-- would not end up in one network. An empty list means the site is fully wired.
function Canvas:check_power()
  local problems = {}
  local poles = self:poles()
  for _, e in ipairs(self.ents) do
    if NEEDS_POLE[e.name] and not Canvas.powered(poles, e.x, e.y, e.w, e.h) then
      problems[#problems + 1] = ("%s at %d,%d has no pole in range"):format(e.name, e.x, e.y)
    end
  end
  if #poles > 0 then
    local seen, queue = { [1] = true }, { 1 }
    while #queue > 0 do
      local a = poles[table.remove(queue)]
      for i, b in ipairs(poles) do
        if not seen[i] then
          local reach = math.min(a.wire, b.wire)
          local dx, dy = a.cx - b.cx, a.cy - b.cy
          if dx * dx + dy * dy <= reach * reach then
            seen[i] = true
            queue[#queue + 1] = i
          end
        end
      end
    end
    for i, p in ipairs(poles) do
      if not seen[i] then
        problems[#problems + 1] = ("pole at %.1f,%.1f is not wired to the rest"):format(p.cx, p.cy)
      end
    end
  end
  return problems
end

-- The tiles that must be clear of nature: every entity's footprint plus a border, and
-- every spawned resource patch and pond. The border is two tiles to the sides, one
-- above and three below, because trees are drawn tall and one just south of a machine
-- would hide it. Everything outside the zone is left as the map generator made it, so
-- trees and lakes stay in the open parts of a site.
function Canvas:clear_zone()
  if not self.zone then
    local zone, pond = {}, {}
    for _, e in ipairs(self.ents) do
      for x = e.x - 2, e.x + e.w + 1 do
        for y = e.y - 1, e.y + e.h + 2 do
          zone[key(x, y)] = true
        end
      end
    end
    for _, r in ipairs(self.ores) do
      for x = r.x1, r.x2 do
        for y = r.y1, r.y2 do
          zone[key(x, y)] = true
        end
      end
    end
    for _, r in ipairs(self.ponds) do
      for x = r.x1, r.x2 do
        for y = r.y1, r.y2 do
          zone[key(x, y)] = true
          pond[key(x, y)] = true
        end
      end
    end
    self.zone, self.pond_tiles = zone, pond
  end
  return self.zone
end

-- Remove what nature put in the clear zone and fill its water, for a canvas stamped at
-- (ox, oy). Anything `force` owns is left alone, as are resources named `keep_resource`
-- (or every resource, if it is true). With `types`, only entities of those types are
-- removed. Returns the characters found standing in the zone so the caller can move them.
function Canvas:clear_ground(surface, force, ox, oy, types, keep_resource)
  local zone = self:clear_zone()
  local b = self:bbox()
  local area = { { ox + b.x1 - 3, oy + b.y1 - 3 }, { ox + b.x2 + 3, oy + b.y2 + 3 } }
  local function in_zone(box)
    for x = math.floor(box.left_top.x) - ox, math.ceil(box.right_bottom.x) - 1 - ox do
      for y = math.floor(box.left_top.y) - oy, math.ceil(box.right_bottom.y) - 1 - oy do
        if zone[key(x, y)] then
          return true
        end
      end
    end
    return false
  end

  local characters = {}
  for _, ent in pairs(surface.find_entities_filtered({ area = area, type = types })) do
    if ent.valid and ent.force ~= force and in_zone(ent.bounding_box) then
      if ent.type == "character" then
        characters[#characters + 1] = ent
      elseif not (ent.type == "resource" and (keep_resource == true or ent.name == keep_resource)) then
        if ent.type == "cliff" then
          ent.destroy({ do_cliff_correction = true })
        else
          ent.destroy()
        end
      end
    end
  end
  local fill = {}
  for _, tile in pairs(surface.find_tiles_filtered({ area = area, collision_mask = "water_tile" })) do
    local k = key(tile.position.x - ox, tile.position.y - oy)
    if zone[k] and not self.pond_tiles[k] then
      fill[#fill + 1] = { name = "landfill", position = tile.position }
    end
  end
  if #fill > 0 then
    surface.set_tiles(fill)
  end
  return characters
end

-- Where a canvas entity's centre is in the world, and which way it faces there.
function Canvas.world_position(ox, oy, e)
  return { ox + e.x + e.w / 2, oy + e.y + e.h / 2 }
end

function Canvas.world_direction(e)
  local dir = e.dir
  if e.name == "straight-rail" then
    -- A straight rail has two orthogonal orientations, not four.
    dir = (dir == "n" or dir == "s") and "n" or "e"
  end
  return dir and DIR[dir] or nil
end

-- Build one canvas entity in the world and set it up. Returns it, or nil if it would
-- not go there. A character standing in the way is moved aside.
function Canvas.place(surface, force, ox, oy, e)
  local ent = surface.create_entity({
    name = e.name,
    position = Canvas.world_position(ox, oy, e),
    direction = Canvas.world_direction(e),
    force = force,
    recipe = e.recipe,
    type = e.ug,
    create_build_effect_smoke = false,
    move_stuck_players = true,
  })
  if not ent then
    return nil
  end
  if e.filter then
    ent.use_filters = true
    for slot, item in ipairs(type(e.filter) == "table" and e.filter or { e.filter }) do
      ent.set_filter(slot, item)
    end
  end
  if e.name == "accumulator" then
    -- A new game starts at noon, too late to charge for the first night.
    ent.energy = ent.electric_buffer_size
  end
  for _, stack in ipairs(e.items or {}) do
    ent.insert(stack)
  end
  return ent
end

-- What turns canvas `from` into this one: the entities to add and the ones to take
-- away. One that is the same thing in the same place facing the same way in both is in
-- neither list. Both canvases must be drawn about the same origin.
function Canvas:changes_from(from)
  local function id(e)
    return table.concat({ e.name, e.x, e.y, e.dir or "", e.ug or "", e.recipe or "" }, "|")
  end
  local before, after = {}, {}
  for _, e in ipairs(from.ents) do
    before[id(e)] = true
  end
  local added, removed = {}, {}
  for _, e in ipairs(self.ents) do
    after[id(e)] = true
    if not before[id(e)] then
      added[#added + 1] = e
    end
  end
  for _, e in ipairs(from.ents) do
    if not after[id(e)] then
      removed[#removed + 1] = e
    end
  end
  return added, removed
end

-- Turn the canvas's ponds into water, from the `first`-th one on.
function Canvas:flood(surface, ox, oy, first)
  local water = {}
  for i = first or 1, #self.ponds do
    local r = self.ponds[i]
    for x = r.x1, r.x2 do
      for y = r.y1, r.y2 do
        water[#water + 1] = { name = "water", position = { ox + x, oy + y } }
      end
    end
  end
  if #water > 0 then
    surface.set_tiles(water)
  end
end

-- Stamp the canvas onto the surface with local (0, 0) at world (ox, oy).
-- ox and oy must be even so rails land on the rail grid.
-- Returns { tagged = { tag = { entities } }, failed = { descriptions }, rail_poles = { ... } },
-- the last being the hidden poles put under the site's rails (see rail_power).
--
-- `mined` is the resource a mine is being built on. A mine leaves all ore where it is,
-- because the patch next door may be about to get a mine of its own, and only removes
-- other kinds of ore from under its own drills so that they dig up one thing.
function Canvas:build(surface, force, ox, oy, mined)
  local characters = self:clear_ground(surface, force, ox, oy, nil, mined and true or nil)
  if mined then
    for _, e in ipairs(self.ents) do
      if e.name == "electric-mining-drill" then
        local reach = { { ox + e.x - 1, oy + e.y - 1 }, { ox + e.x + e.w + 1, oy + e.y + e.h + 1 } }
        for _, ore in pairs(surface.find_entities_filtered({ area = reach, type = "resource" })) do
          if ore.name ~= mined then
            ore.destroy()
          end
        end
      end
    end
  end

  self:flood(surface, ox, oy)
  for _, r in ipairs(self.ores) do
    for x = r.x1, r.x2 do
      for y = r.y1, r.y2 do
        surface.create_entity({ name = r.name, position = { ox + x + 0.5, oy + y + 0.5 }, amount = r.amount })
      end
    end
  end

  local report = { tagged = {}, failed = {}, rail_poles = {} }
  for _, e in ipairs(self.ents) do
    local ent = Canvas.place(surface, force, ox, oy, e)
    if ent then
      if e.name == "straight-rail" then
        -- The site wires these to its own grid once it knows where that is.
        report.rail_poles[#report.rail_poles + 1] = rail_power.cover(ent, false)
      end
      if e.tag then
        local list = report.tagged[e.tag] or {}
        report.tagged[e.tag] = list
        list[#list + 1] = ent
      end
    else
      report.failed[#report.failed + 1] = ("%s at %d,%d"):format(e.name, e.x, e.y)
    end
  end

  for _, character in ipairs(characters) do
    if character.valid then
      local pos = surface.find_non_colliding_position(character.name, character.position, 64, 1)
      if pos then
        character.teleport(pos)
      end
    end
  end
  return report
end

return Canvas
