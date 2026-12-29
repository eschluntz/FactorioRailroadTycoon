-- Decides where sites go and builds them as the map generates.
--
-- The map is divided into square cells of 6x6 chunks. A cell is worked on as soon as the
-- game generates any chunk of it or of a neighbouring cell, which keeps the built-up
-- part of the map a whole cell ahead of anything the player can see. The cell and a
-- margin around it are generated, and then:
--   1. every natural ore patch in and around the cell gets a mine built on it, and every
--      oil field a set of pumpjacks;
--   2. the cell's factory, if it has one, is placed on open ground clear of ore and of
--      other sites.
-- Cells are numbered in a spiral out from the home cell and factory types are dealt to
-- them in that order, so which factory a cell holds depends only on the map seed and
-- never on the order the player explores in.

local catalog = require("scripts.catalog")
local layouts = require("scripts.layouts")
local rail_power = require("scripts.rail_power")

local world = {}

local CELL_CHUNKS = 6
local CELL = CELL_CHUNKS * 32 -- tiles
local CELL_SHIFT = 3 -- the home cell spans chunks -3..2, so the spawn point is at its centre
local SCAN = 2 -- chunks generated around a cell so the ore patches centred in it are whole
local MARGIN = 24 -- tiles kept clear between a factory and its cell's edge
local PREBUILT_RINGS = 2 -- cells around home that are built before the game starts
local SITE_GAP = 6 -- tiles kept clear between a factory and any other site
local MINE_GAP = 2 -- tiles kept clear between a mine and any other site
local ORE_GAP = 8 -- tiles kept clear between a factory and any ore
local ORE_GAP_SOUTH = 30 -- and more to its south, where a mine's platform would reach up
local PLACEMENT_TRIES = 80
local MIN_PATCH = 60 -- ore tiles; smaller patches are left alone
local BUCKET = 4 -- ore tiles are grouped into squares this size to find patches
local SWEEP_DELAY = 60 -- ticks between building a site and clearing its ground a second time
local NATURE = { "tree", "simple-entity", "cliff", "fish", "resource" }
local MINEABLE = { "iron-ore", "copper-ore", "coal", "stone" }
local OIL = { "crude-oil" }
local OIL_BUCKET = 16 -- oil spots are spread out, so they are grouped more coarsely than ore
local MIN_WELLS = 2

-- Site mix and spacing follow the proportions of the original Railroad Tycoon mod,
-- which was play-tested: per sixteen cells roughly five smelters, six factories and
-- labs and two power plants. Sites are a little further apart than its 150 tiles: one
-- per 192-tile cell, and never closer than 48 tiles to the factory next door. Mines are
-- extra, one per natural ore patch.
--
-- The eight cells around home always hold what is needed to get rails and red science going.
local STARTER = {
  "power-plant", "smelter", "smelter", "iron-gear-wheel",
  "automation-science-pack", "lab", "electronic-circuit", "transport-belt",
}
-- The next ring of sixteen completes the chain up to green science.
local SECOND = {
  "inserter", "logistic-science-pack", "power-plant", "smelter", "smelter", "smelter",
  "lab", "iron-gear-wheel", "electronic-circuit", "automation-science-pack", "power-plant",
  "none", "none", "none", "none", "none",
}
-- The third ring of twenty-four holds everything blue science needs besides the oil
-- itself, which is wherever the map put it.
local THIRD = {
  "plastic-bar", "sulfur", "advanced-circuit", "engine-unit", "chemical-science-pack", "lab",
  "power-plant", "power-plant", "smelter", "smelter", "smelter", "smelter",
  "iron-gear-wheel", "electronic-circuit", "automation-science-pack", "logistic-science-pack",
  "none", "none", "none", "none", "none", "none", "none", "none",
}
-- Beyond that, this deck is shuffled and dealt over and over.
local DECK = {
  "power-plant", "power-plant", "power-plant", "smelter", "smelter", "smelter", "smelter", "smelter", "smelter",
  "iron-gear-wheel", "electronic-circuit", "transport-belt", "inserter",
  "automation-science-pack", "logistic-science-pack", "lab", "lab",
  "plastic-bar", "sulfur", "advanced-circuit", "engine-unit", "chemical-science-pack",
  "none", "none",
}

local function chunk_key(x, y)
  return (x + 32768) * 65536 + y + 32768
end

local function cell_of_chunk(x, y)
  return math.floor((x + CELL_SHIFT) / CELL_CHUNKS), math.floor((y + CELL_SHIFT) / CELL_CHUNKS)
end

local function cell_of_tile(x, y)
  return cell_of_chunk(math.floor(x / 32), math.floor(y / 32))
end

-- 0 for the home cell, then 1..8 clockwise around the first ring, 9..24 around the second, and so on.
local function spiral_index(cx, cy)
  local r = math.max(math.abs(cx), math.abs(cy))
  if r == 0 then
    return 0
  end
  local base, side = (2 * r - 1) ^ 2, 2 * r
  if cy == -r and cx > -r then
    return base + cx + r - 1
  elseif cx == r and cy > -r then
    return base + side + cy + r - 1
  elseif cy == r and cx < r then
    return base + 2 * side + r - cx - 1
  end
  return base + 3 * side + r - cy - 1
end

local function shuffled(list)
  local copy = {}
  for i, v in ipairs(list) do
    copy[i] = v
  end
  for i = #copy, 2, -1 do
    local j = storage.deal_rng(i)
    copy[i], copy[j] = copy[j], copy[i]
  end
  return copy
end

local function type_at(index)
  local dealt = storage.dealt
  while #dealt < index do
    local deck = (#dealt == 0 and STARTER) or (#dealt == #STARTER and SECOND)
      or (#dealt == #STARTER + #SECOND and THIRD) or DECK
    for _, id in ipairs(shuffled(deck)) do
      dealt[#dealt + 1] = id
    end
  end
  return dealt[index]
end

local function get_cell(cx, cy)
  local key = cx .. "," .. cy
  local cell = storage.cells[key]
  if not cell then
    local index = spiral_index(cx, cy)
    cell = { cx = cx, cy = cy, type = index == 0 and "home" or type_at(index) }
    storage.cells[key] = cell
  end
  return cell
end

-- ---------------------------------------------------------------------------
-- Building

local function stop_name(site_name, verb, item, fluid)
  return site_name .. " | " .. verb .. (item and ((fluid and " [fluid=" or " [item=") .. item .. "]") or "")
end

-- What a site's map tag says: its name, and its level once it has been upgraded.
function world.tag_text(site)
  return site.level and (site.name .. " (level " .. site.level .. ")") or site.name
end

local function try_tag(site)
  local tag = game.forces.player.add_chart_tag(site.surface, {
    position = site.tag_position,
    text = world.tag_text(site),
    icon = { type = "item", name = site.icon },
  })
  return tag ~= nil
end

-- The rectangles a canvas would cover if stamped at `origin`: its own list if the
-- layout gave one, otherwise its bounding box.
local function rects_at(origin, canvas)
  local list = {}
  for _, r in ipairs(canvas.rects or { canvas:bbox() }) do
    list[#list + 1] = { { origin.x + r.x1, origin.y + r.y1 }, { origin.x + r.x2, origin.y + r.y2 } }
  end
  return list
end

local function rects_touch(rects, others, gap)
  for _, a in ipairs(others) do
    for _, r in ipairs(rects) do
      if r[1][1] - gap < a[2][1] and r[2][1] + gap > a[1][1]
        and r[1][2] - gap < a[2][2] and r[2][2] + gap > a[1][2] then
        return true
      end
    end
  end
  return false
end

-- Do any of `rects` come within `gap` tiles of a site already built, or of the ground
-- a factory is keeping to expand onto? Returns that site. `except` is a site to ignore.
local function near_a_site(rects, gap, except)
  for _, site in ipairs(storage.sites) do
    if site ~= except and (rects_touch(rects, site.rects, gap) or (site.reserve and rects_touch(rects, site.reserve, gap))) then
      return site
    end
  end
  return nil
end

local function area_at(origin, b)
  return { { origin.x + b.x1, origin.y + b.y1 }, { origin.x + b.x2, origin.y + b.y2 } }
end

-- `args` is only given for mines, whose canvas is drawn for one particular ore patch,
-- and `quarters` for factories, which are turned to face a random way. `reserve` is the
-- ground a factory will cover once fully upgraded, which other sites must keep off.
local function build_site(surface, id, origin, canvas, args, quarters, reserve)
  local def = catalog.get(id)
  local b = canvas:bbox()
  local force = game.forces.player
  local report = canvas:build(surface, force, origin.x, origin.y, def.resource)

  local number = (storage.counts[id] or 0) + 1
  storage.counts[id] = number
  local name = def.kind == "home" and def.label or (def.label .. " " .. number)

  local machines = 0
  for _, e in ipairs(canvas.ents) do
    machines = machines + (e.tag == "machine" and 1 or 0)
  end
  local site = {
    id = #storage.sites + 1,
    type = id,
    machines = machines,
    layout = layouts.VERSION,
    kind = def.kind,
    name = name,
    icon = def.icon,
    surface = surface.index,
    origin = { x = origin.x, y = origin.y },
    area = area_at(origin, b),
    rects = rects_at(origin, canvas),
    tag_position = { x = origin.x + (b.x1 + b.x2) / 2, y = origin.y + (b.y1 + b.y2) / 2 },
    args = args,
    quarters = quarters,
    reserve = reserve,
    -- What the follow-up sweep must leave alone: all ore at a mine, and at the home
    -- base the stone patch it brings with it.
    keep = (def.kind == "mine" or def.kind == "oil") or (def.kind == "home" and "stone") or nil,
    output = def.output,
    failed = report.failed,
    platforms = {},
  }
  for i, stop in ipairs(report.tagged.stop_in or {}) do
    local platform = canvas.platforms[i]
    stop.backer_name = stop_name(name, "drop off", platform.item, platform.fluid)
    site.platforms[i] = { item = platform.item, fluid = platform.fluid, sides = platform.sides, stop = stop }
  end
  local stop_out = report.tagged.stop_out and report.tagged.stop_out[1]
  if stop_out then
    stop_out.backer_name = stop_name(name, "pick up", def.output, def.fluid_output)
    site.stop_out = stop_out
  end
  site.grid = report.tagged.grid and report.tagged.grid[1]
  -- Rails carry power, so wire every platform track into the site: then laying track to
  -- any platform is enough to bring the site onto the grid.
  for _, rail_pole in ipairs(report.rail_poles) do
    if site.grid and rail_pole.valid then
      rail_power.wire(rail_pole, site.grid)
    end
  end
  site.depot = report.tagged.depot and report.tagged.depot[1]
  site.kit = report.tagged.kit and report.tagged.kit[1]

  storage.sites[site.id] = site
  storage.sweeps[#storage.sweeps + 1] = { site = site.id, tick = game.tick + SWEEP_DELAY }
  -- If the player's map already shows this ground, redraw it with the site on it.
  for x = math.floor(site.area[1][1] / 32), math.floor(site.area[2][1] / 32) do
    for y = math.floor(site.area[1][2] / 32), math.floor(site.area[2][2] / 32) do
      if force.is_chunk_charted(surface, { x, y }) then
        force.chart(surface, { { x * 32, y * 32 }, { x * 32 + 31, y * 32 + 31 } })
      end
    end
  end
  if not try_tag(site) then
    storage.untagged[site.id] = true
  end
  return site
end

-- ---------------------------------------------------------------------------
-- Ore patches

-- Find the ore patches around the cell that have not been dealt with yet. Ore tiles are
-- grouped into small squares and squares that touch are joined, which keeps a patch with
-- a few holes in it in one piece. Returns a list of { name, key, tiles = { { x, y }, ... } }.
--
-- Every patch that lies wholly inside the scanned area is returned, including ones
-- centred in a neighbouring cell: a cluster of patches that straddles a cell border has
-- to be planned as a whole, or the mines on one side box in the patches on the other.
-- A patch cut off by the edge of the scanned area is left to the cell it is centred in.
local function find_patches(surface, cell, names, bucket_size, min_tiles)
  local c0x, c0y = cell.cx * CELL_CHUNKS - CELL_SHIFT, cell.cy * CELL_CHUNKS - CELL_SHIFT
  local area = {
    { (c0x - SCAN) * 32, (c0y - SCAN) * 32 },
    { (c0x + CELL_CHUNKS + SCAN) * 32, (c0y + CELL_CHUNKS + SCAN) * 32 },
  }
  local buckets = {}
  for _, name in ipairs(names) do
    buckets[name] = {}
  end
  for _, ent in pairs(surface.find_entities_filtered({ area = area, type = "resource", name = names })) do
    local x, y = math.floor(ent.position.x), math.floor(ent.position.y)
    local bx, by = math.floor(x / bucket_size), math.floor(y / bucket_size)
    local of_name = buckets[ent.name]
    local bucket = of_name[chunk_key(bx, by)]
    if not bucket then
      bucket = { bx = bx, by = by, tiles = {} }
      of_name[chunk_key(bx, by)] = bucket
    end
    bucket.tiles[#bucket.tiles + 1] = { x, y }
  end

  local patches = {}
  for _, name in ipairs(names) do
    local of_name = buckets[name]
    for _, start in pairs(of_name) do
      if not start.joined then
        start.joined = true
        local tiles, sum_x, sum_y = {}, 0, 0
        local x_min, y_min, x_max, y_max = math.huge, math.huge, -math.huge, -math.huge
        local queue = { start }
        while #queue > 0 do
          local bucket = table.remove(queue)
          for _, t in ipairs(bucket.tiles) do
            tiles[#tiles + 1] = t
            sum_x, sum_y = sum_x + t[1], sum_y + t[2]
            x_min, y_min = math.min(x_min, t[1]), math.min(y_min, t[2])
            x_max, y_max = math.max(x_max, t[1]), math.max(y_max, t[2])
          end
          for dx = -1, 1 do
            for dy = -1, 1 do
              local next_bucket = of_name[chunk_key(bucket.bx + dx, bucket.by + dy)]
              if next_bucket and not next_bucket.joined then
                next_bucket.joined = true
                queue[#queue + 1] = next_bucket
              end
            end
          end
        end
        local cx, cy = cell_of_tile(sum_x / #tiles, sum_y / #tiles)
        local centred_here = cx == cell.cx and cy == cell.cy
        local whole = x_min >= area[1][1] + bucket_size and y_min >= area[1][2] + bucket_size
          and x_max < area[2][1] - bucket_size and y_max < area[2][2] - bucket_size
        local key = ("%s %d %d %d"):format(name, x_min, y_min, #tiles)
        if #tiles >= min_tiles and (whole or centred_here) and not storage.patches[key] then
          patches[#patches + 1] = { name = name, key = key, tiles = tiles }
        end
      end
    end
  end
  return patches
end

-- A mine has to go where its ore is, so the only freedom is which band of the patch
-- the belt follows, whether the drills go beside the platform or south of it, and which
-- side the platform is on. Returns the first combination that is clear of every site
-- already built and of the `planned` mines, as { plan, canvas, rects }; or nil and why.
local function fit_mine(patch, planned)
  local def = catalog.get(patch.name)
  local in_the_way = {}
  for _, plan in ipairs(patch.plans) do
    for _, flip in ipairs({ false, true }) do
      local args = { count = plan.args.count, beside = plan.args.beside, north = plan.args.north, south = plan.args.south, flip = flip }
      local canvas = layouts.mine(def, args)
      local rects = rects_at(plan.origin, canvas)
      local blocker = near_a_site(rects, MINE_GAP)
      local clash
      for _, other in ipairs(planned) do
        if rects_touch(rects, other.rects, MINE_GAP) then
          clash = other.patch.name .. " mine"
        end
      end
      if not blocker and not clash then
        return { patch = patch, origin = plan.origin, args = args, canvas = canvas, rects = rects }
      end
      in_the_way[blocker and blocker.name or clash] = true
    end
  end
  local names = {}
  for name in pairs(in_the_way) do
    names[#names + 1] = name
  end
  return nil, "blocked by " .. table.concat(names, ", ")
end

-- Fit a mine onto each of a cell's ore patches. Starting patches are often packed
-- together, and the first mine placed can box in the next. So nothing is built until
-- every patch has been tried, and if some did not fit they get first pick on another
-- round. The round that fits the most mines wins.
local function build_mines(surface, cell, patches)
  for _, patch in ipairs(patches) do
    patch.plans = layouts.plan_mine(patch.tiles)
  end
  local order, best, best_problems = patches, nil, nil
  for _ = 1, 4 do
    local planned, left_out, problems = {}, {}, {}
    for _, patch in ipairs(order) do
      local fit, problem = nil, "too small"
      if #patch.plans > 0 then
        fit, problem = fit_mine(patch, planned)
      end
      if fit then
        planned[#planned + 1] = fit
      else
        problems[patch] = problem
        if #patch.plans > 0 then
          left_out[#left_out + 1] = patch
        end
      end
    end
    if not best or #planned > #best then
      best, best_problems = planned, problems
    end
    if #left_out == 0 then
      break
    end
    local next_order, moved = {}, {}
    for _, patch in ipairs(left_out) do
      next_order[#next_order + 1] = patch
      moved[patch] = true
    end
    for _, patch in ipairs(order) do
      if not moved[patch] then
        next_order[#next_order + 1] = patch
      end
    end
    order = next_order
  end

  local built = {}
  for _, fit in ipairs(best) do
    built[fit.patch] = build_site(surface, fit.patch.name, fit.origin, fit.canvas, fit.args).name
  end
  cell.patches = {}
  for _, patch in ipairs(patches) do
    storage.patches[patch.key] = true
    cell.patches[#cell.patches + 1] = { name = patch.name, tiles = #patch.tiles, result = built[patch] or best_problems[patch] }
  end
end

-- An oil field gets pumpjacks on every spot and a tanker platform to its west. If the
-- pipes cannot be laid or another site is in the way, the field is left for the player.
local function build_oil_fields(surface, cell)
  local def = catalog.get("crude-oil")
  for _, field in ipairs(find_patches(surface, cell, OIL, OIL_BUCKET, MIN_WELLS)) do
    storage.patches[field.key] = true
    local plan = layouts.plan_oil(field.tiles)
    local canvas, problem = layouts.oil(def, plan.args)
    local result = "no room: " .. tostring(problem)
    if canvas then
      local blocker = near_a_site(rects_at(plan.origin, canvas), MINE_GAP)
      result = blocker and ("blocked by " .. blocker.name)
        or build_site(surface, "crude-oil", plan.origin, canvas, plan.args).name
    end
    cell.patches[#cell.patches + 1] = { name = "crude-oil", tiles = #field.tiles, result = result, wells = plan.args.wells }
  end
end

-- ---------------------------------------------------------------------------
-- Factories

-- `roomy` also keeps the ground south of the site clear of ore, where the platform of
-- a mine built later would reach up.
local function free_ground(surface, area, roomy)
  if near_a_site({ area }, SITE_GAP) then
    return false
  end
  local around = {
    { area[1][1] - ORE_GAP, area[1][2] - ORE_GAP },
    { area[2][1] + ORE_GAP, area[2][2] + (roomy and ORE_GAP_SOUTH or ORE_GAP) },
  }
  return surface.count_entities_filtered({ area = around, type = "resource" }) == 0
end

-- Turn the factory to face a random way, so that the map is not all north-south
-- stations, and try random spots inside the cell until one is clear, insisting on roomy
-- ground for the first half of the tries. Returns the site, or nil if the cell is too
-- full of ore or of mines.
local function place_factory(surface, cell, id)
  local rng = storage.place_rng
  rng.re_seed((storage.seed + cell.cx * 73856093 + cell.cy * 19349663) % 4294967296)
  local quarters = rng(0, 3)
  local entry = layouts.get(id, quarters)
  -- The site is placed as if it were already fully upgraded, so that there is room to
  -- expand; only its first level is built.
  local b = layouts.get(id, quarters, layouts.expands(entry.def.kind) and layouts.MAX_LEVEL or 1).bbox
  local slack_x = CELL - 2 * MARGIN - (b.x2 - b.x1)
  local slack_y = CELL - 2 * MARGIN - (b.y2 - b.y1)
  if slack_x < 0 or slack_y < 0 then
    error(id .. " site does not fit in a map cell")
  end
  local left = (cell.cx * CELL_CHUNKS - CELL_SHIFT) * 32 + MARGIN
  local top = (cell.cy * CELL_CHUNKS - CELL_SHIFT) * 32 + MARGIN
  for try = 1, PLACEMENT_TRIES do
    local x = left + (slack_x > 0 and rng(0, slack_x) or 0)
    local y = top + (slack_y > 0 and rng(0, slack_y) or 0)
    -- Rails sit on a 2-tile grid, so the origin must be even. Rounding down stays inside the margin.
    local origin = { x = 2 * math.floor((x - b.x1) / 2), y = 2 * math.floor((y - b.y1) / 2) }
    if free_ground(surface, area_at(origin, b), try <= PLACEMENT_TRIES / 2) then
      return build_site(surface, id, origin, entry.canvas, nil, quarters, { area_at(origin, b) })
    end
  end
end

-- The home base goes as close to the spawn point as open ground allows, and the spawn
-- point then moves to its doorstep.
local function place_home(surface)
  local entry = layouts.get("home")
  local b = entry.bbox
  local spawn = layouts.HOME_SPAWN
  local chosen
  for radius = 0, 48, 8 do
    for dx = -radius, radius, 8 do
      for dy = -radius, radius, 8 do
        if not chosen and math.max(math.abs(dx), math.abs(dy)) == radius then
          local origin = { x = 2 * math.floor((dx - spawn.x) / 2), y = 2 * math.floor((dy - spawn.y) / 2) }
          if free_ground(surface, area_at(origin, b), false) then
            chosen = origin
          end
        end
      end
    end
  end
  chosen = chosen or { x = 2 * math.floor(-spawn.x / 2), y = 2 * math.floor(-spawn.y / 2) }
  local site = build_site(surface, "home", chosen, entry.canvas)
  game.forces.player.set_spawn_position({ chosen.x + spawn.x + 0.5, chosen.y + spawn.y + 0.5 }, surface)
  storage.home = site.id
  return site
end

-- ---------------------------------------------------------------------------
-- Cells

local function block_range(cell)
  local c0x, c0y = cell.cx * CELL_CHUNKS - CELL_SHIFT, cell.cy * CELL_CHUNKS - CELL_SHIFT
  return c0x - SCAN, c0y - SCAN, c0x + CELL_CHUNKS - 1 + SCAN, c0y + CELL_CHUNKS - 1 + SCAN
end

local function process(surface, cell)
  cell.state = "done"
  -- Mines first: they have to go where the ore is, while factories can go anywhere.
  build_mines(surface, cell, find_patches(surface, cell, MINEABLE, BUCKET, MIN_PATCH))
  build_oil_fields(surface, cell)
  if cell.type == "home" then
    place_home(surface)
    return
  end
  -- A factory that found no room in its own cell is carried over to the next empty one,
  -- so the map never ends up missing a link of the supply chain.
  local id = cell.type
  if id == "none" and #storage.carried > 0 then
    id = table.remove(storage.carried, 1)
  end
  if id ~= "none" then
    cell.placed = place_factory(surface, cell, id) ~= nil
    if not cell.placed then
      storage.carried[#storage.carried + 1] = id
    end
  end
end

-- Work on a cell once every chunk of it and of its margin has generated.
--
-- A chunk counts as generated only after its on_chunk_generated event has been seen.
-- LuaSurface.is_chunk_generated can say yes before the chunk's trees and water exist
-- when chunks are being force-generated while others are still generating in the
-- background, and a site built then ends up with a forest growing through it.
local function advance(surface, cell)
  if cell.state ~= "waiting" then
    return
  end
  local x1, y1, x2, y2 = block_range(cell)
  for x = x1, x2 do
    for y = y1, y2 do
      if not storage.seen[chunk_key(x, y)] then
        return
      end
    end
  end
  process(surface, cell)
end

-- Start work on a cell: ask for every chunk it needs that does not exist yet.
-- Chunks asked for here are remembered, so that their arrival does not in turn start
-- work on the cells they belong to. Otherwise one explored chunk would set off a chain
-- of cells generating each other across the whole map.
local function trigger(surface, cell)
  if cell.state then
    return
  end
  cell.state = "waiting"
  local x1, y1, x2, y2 = block_range(cell)
  for x = x1, x2 do
    for y = y1, y2 do
      local key = chunk_key(x, y)
      if not storage.seen[key] and not storage.requested[key] then
        storage.requested[key] = true
        surface.request_to_generate_chunks({ x * 32 + 16, y * 32 + 16 }, 0)
      end
    end
  end
  advance(surface, cell)
end

function world.on_chunk_generated(event)
  if not storage.active or event.surface.index ~= storage.surface then
    return
  end
  local x, y = event.position.x, event.position.y
  local key = chunk_key(x, y)
  storage.seen[key] = true
  local asked_for = storage.requested[key]
  storage.requested[key] = nil

  local cx, cy = cell_of_chunk(x, y)
  if not asked_for then
    -- Start on this cell and on its neighbours, so that sites are finished long before
    -- the player gets close enough to watch them appear.
    for dx = -1, 1 do
      for dy = -1, 1 do
        trigger(event.surface, get_cell(cx + dx, cy + dy))
      end
    end
  end
  -- The chunk may complete this cell or, being in their margin, any of its neighbours.
  for dx = -1, 1 do
    for dy = -1, 1 do
      local cell = storage.cells[(cx + dx) .. "," .. (cy + dy)]
      if cell then
        advance(event.surface, cell)
      end
    end
  end
end

-- Map tags can only be placed on charted chunks, so sites built out of sight get theirs later.
function world.on_chunk_charted(event)
  if not storage.active or event.surface_index ~= storage.surface or not next(storage.untagged) then
    return
  end
  for id in pairs(storage.untagged) do
    local site = storage.sites[id]
    local p = site.tag_position
    if math.floor(p.x / 32) == event.position.x and math.floor(p.y / 32) == event.position.y then
      if try_tag(site) then
        storage.untagged[id] = nil
      end
    end
  end
end

-- A second pass over each new site a second after it is built, as a safety net for
-- anything the map generator added late.
function world.on_sweep_tick(event)
  if not storage.active or #storage.sweeps == 0 then
    return
  end
  local waiting = {}
  for _, sweep in ipairs(storage.sweeps) do
    if sweep.tick <= event.tick then
      local site = storage.sites[sweep.site]
      world.canvas_of(site):clear_ground(
        game.surfaces[site.surface], game.forces.player, site.origin.x, site.origin.y, NATURE, site.keep)
    else
      waiting[#waiting + 1] = sweep
    end
  end
  storage.sweeps = waiting
end

-- The drawing a site was built from, at `level` or else as it stands. A mine's is
-- redrawn from its args, which list every line of drills it has.
function world.canvas_of(site, level)
  if site.kind == "oil" then
    return layouts.oil(catalog.get(site.type), site.args)
  elseif site.kind == "mine" then
    return layouts.mine(catalog.get(site.type), site.args, level)
  end
  return layouts.get(site.type, site.quarters, level or site.level or 1).canvas
end

world.rects_at = rects_at
world.area_at = area_at
world.near_a_site = near_a_site
world.NATURE = NATURE

-- Called once for a new game. Builds the home base and returns its site record.
function world.init(surface)
  storage.surface = surface.index
  storage.seed = surface.map_gen_settings.seed
  storage.deal_rng = game.create_random_generator(storage.seed)
  storage.place_rng = game.create_random_generator(storage.seed)
  storage.dealt = {}
  storage.cells = {}
  storage.sites = {}
  storage.counts = {}
  storage.untagged = {}
  storage.sweeps = {}
  storage.seen = {}
  storage.requested = {}
  storage.carried = {}
  storage.patches = {}

  -- Chunks generated before this mod started listening are complete; nothing else is
  -- generating yet at the very start of a game.
  local existing = {}
  for chunk in surface.get_chunks() do
    if surface.is_chunk_generated(chunk) then
      storage.seen[chunk_key(chunk.x, chunk.y)] = true
      existing[#existing + 1] = { chunk.x, chunk.y }
    end
  end

  -- The home cell is built before anything else. Then the rings of cells around it are
  -- built too, all before the first tick, so the player starts in a finished world.
  local home = get_cell(0, 0)
  trigger(surface, home)
  surface.force_generate_chunk_requests()
  advance(surface, home)
  for cx = -PREBUILT_RINGS, PREBUILT_RINGS do
    for cy = -PREBUILT_RINGS, PREBUILT_RINGS do
      trigger(surface, get_cell(cx, cy))
    end
  end
  surface.force_generate_chunk_requests()
  for _, chunk in ipairs(existing) do
    trigger(surface, get_cell(cell_of_chunk(chunk[1], chunk[2])))
  end

  -- Reveal the prebuilt cells so the first sites are on the map.
  local low = (-CELL_SHIFT - PREBUILT_RINGS * CELL_CHUNKS) * 32
  local high = (-CELL_SHIFT + (PREBUILT_RINGS + 1) * CELL_CHUNKS) * 32
  game.forces.player.chart(surface, { { low, low }, { high, high } })
  return storage.sites[storage.home]
end

-- For the remote interface: what each cell was dealt and what became of it.
function world.cells()
  local list = {}
  for _, cell in pairs(storage.cells or {}) do
    list[#list + 1] = { cx = cell.cx, cy = cell.cy, type = cell.type, state = cell.state, placed = cell.placed, patches = cell.patches }
  end
  return list
end

-- For the remote interface: plain data about every site built so far.
function world.sites()
  local function position(entity)
    return entity and entity.valid and entity.position or nil
  end
  local list = {}
  for _, site in ipairs(storage.sites or {}) do
    local platforms = {}
    for i, platform in ipairs(site.platforms) do
      platforms[i] = { item = platform.item, fluid = platform.fluid, sides = platform.sides, stop = position(platform.stop) }
    end
    list[#list + 1] = {
      id = site.id,
      type = site.type,
      kind = site.kind,
      name = site.name,
      level = site.level or 1,
      origin = site.origin,
      area = site.area,
      rects = site.rects,
      reserve = site.reserve,
      output = site.output,
      machines = site.machines,
      rate = catalog.get(site.type).rate,
      fluid_output = catalog.get(site.type).fluid_output,
      failed = site.failed,
      tagged = not storage.untagged[site.id],
      platforms = platforms,
      stop_out = position(site.stop_out),
      grid = position(site.grid),
      depot = position(site.depot),
      kit = position(site.kit),
    }
  end
  return list
end

return world
