-- Site layouts, drawn on a Canvas in local tile coordinates.
--
-- A site's station is a set of parallel north-south platforms, each with its own track
-- and its own stop for a train heading north. There is one drop-off platform per
-- ingredient and one pick-up platform for the product, so a train waiting at one never
-- blocks another. The machines stand in a compact block east of the platforms. The
-- player connects whichever ends of the tracks they like.
--
-- Rows relative to a stop whose top tile row is 0 (measured in game):
--   1  .. 6    locomotive
--   8  .. 13   first wagon, which a new platform serves
--   15 .. 20   second wagon, kept clear for a longer platform
--   7, 14, 21  gaps, used for power poles
--
-- Levels. A site is built at level 1 and can be upgraded to levels 2 and 3, each making
-- as much again as level 1 did. How a site grows depends on its kind: more blocks of
-- machines east of the first, a longer block, a mirror image sharing the belts between,
-- or faster assemblers; each layout below says which. Nothing at the station moves. To
-- carry the extra goods, the belts between the station and the machines become fast
-- belts and then express belts. The platforms get the second wagon's inserters and
-- chests at level 2 and bulk inserters at level 3. The second wagon's parts go in only at a
-- platform the player has not rebuilt.
--
-- A layout function draws the whole site as it stands at a given level. The upgrade
-- (scripts/upgrade.lua) builds whatever differs between one level's drawing and the
-- next. Everything drawn while `in_station` is set is marked as part of the station,
-- which an upgrade treats gently: see there.
--
-- No site makes its own electricity except the power plant. Every site has one big
-- electric pole, tagged "grid", for the player to run a power line to.

local Canvas = require("scripts.canvas")
local catalog = require("scripts.catalog")

local layouts = {}

layouts.MAX_LEVEL = 3
-- Bumped whenever a level 1 drawing changes. A site built from an older drawing cannot
-- be upgraded, because the next level's drawing would no longer fit onto it.
layouts.VERSION = 3

local TRACK_TOP, TRACK_BOTTOM = -2, 30
local WAGON_ROWS = { 8, 9, 10, 11, 12, 13 }
local SPARE_ROWS = { 15, 16, 17, 18, 19, 20 } -- where a second wagon stands
local BOTH_ROWS = { 8, 9, 10, 11, 12, 13, 15, 16, 17, 18, 19, 20 }
local PLATFORM_FIRST, PLATFORM_LAST = 8, 20 -- the rows a platform's belt runs along
local GAP_ROWS = { 7, 14, 21 }
local CHEST = "wooden-chest" -- small, so that a platform holds little more than a wagon load
local LAMP_GAP = 5 -- tiles between one lamp and the next

-- South of the wagons, belts travel east under the tracks on rows of their own, as
-- close under the platforms as they will go.
local PRODUCT_ROW = 23 -- the product, heading west to the pick-up platform
local BLOCK_BOTTOM = 22 -- last row of the machine block

-- The rows a station's input belts use, for a station whose drop-off platforms have
-- `feeds` belts between them. Up to two belts share the lanes of the "near" belt: they
-- turn east on the rows either side of its row and join it from south and north. A third
-- and fourth do the same onto the "far" belt, which is nearer the platforms. Returns
-- { near, far, feeds = { the row each belt turns east on, westernmost first }, bottom },
-- where bottom is the last row a track needs to reach.
local function belt_rows(feeds)
  local rows
  if feeds <= 2 then
    rows = { near = 25, feeds = { 26, 24 } }
  elseif feeds == 3 then
    rows = { near = 27, far = 25, feeds = { 28, 26, 24 } }
  else
    rows = { near = 28, far = 25, feeds = { 29, 27, 26, 24 } }
  end
  rows.bottom = 2 * math.floor(rows.feeds[1] / 2)
  return rows
end

-- Mines: where the drill field sits relative to the pick-up platform.
local FIELD_X, MAX_PAIRS = 11, 15
local BELT_ROW_BESIDE, BELT_ROW_BELOW = 4, 26 -- drill field beside the platform, or south of it
local LINE_PITCH = 8 -- rows from one line of drills to the next
local MIN_ORE_UNDER_DRILL = 8 -- of the 25 tiles a drill reaches
local MIN_DRILLS = 4

-- Ground that the radar and the lamps must leave free.
local function reserve(c, x1, y1, x2, y2)
  c.reserved = c.reserved or {}
  for x = x1, x2 do
    for y = y1, y2 do
      c.reserved[x * 65536 + y] = true
    end
  end
end

-- The ground a platform's second wagon is served from, as a "pad": a rectangle that
-- an upgrade builds on only if the player has left every tile of it empty, and has
-- also left the first wagon's six chests, in column `chests`, where they were. A
-- platform the player has rebuilt is theirs to extend. Returns the pad's number, for
-- the entities drawn on it to carry.
local function add_pad(c, x1, x2, chests)
  c.pads = c.pads or {}
  c.pads[#c.pads + 1] = {
    x1 = math.min(x1, x2), y1 = SPARE_ROWS[1], x2 = math.max(x1, x2) + 1, y2 = SPARE_ROWS[#SPARE_ROWS] + 1,
    intact = { x1 = chests, y1 = WAGON_ROWS[1], x2 = chests + 1, y2 = WAGON_ROWS[#WAGON_ROWS] + 1 },
  }
  return #c.pads
end

local function add_track(c, x, bottom)
  for y = TRACK_TOP, bottom or TRACK_BOTTOM, 2 do
    c:put("straight-rail", x, y, { dir = "n" })
  end
end

-- Drop-off platform starting at column x. A wagon is unloaded into chests and the
-- chests onto a belt running south. A single platform unloads on the east side of the
-- train only: track, inserter, chest, inserter, belt, and two spare columns for the
-- next track's underground belts. A double platform unloads on both sides onto two
-- belts, which the caller joins into one full belt, for an ingredient that one lane
-- cannot carry enough of.
--
-- opts.level:  1 serves one wagon with fast inserters onto an ordinary belt; 2 serves
--              two wagons onto a fast belt; 3 does so with bulk inserters onto an
--              express belt.
-- opts.double: unload on both sides.
-- opts.item:   only this item is unloaded.
-- opts.accepts: a list of items to unload instead, for a platform that takes several.
-- opts.burner: use burner inserters, for a platform that must work without power.
-- opts.stock:  stacks every chest starts with.
-- opts.stage:  a recipe. The platform then has assemblers between its chests and its
--              belt, two for each wagon, turning what the train brings into that
--              recipe's product, for an ingredient not worth hauling (copper cable,
--              pipes). Single platforms only.
-- opts.snug:   leave out the spare columns, when nothing has to cross to the east.
-- opts.track_bottom: the row of the track's last rail, if it can be shorter than usual.
-- Appends the platform's belt columns to `feeds` and its track column to `tracks`,
-- and returns the first column east of the platform.
local function add_input_platform(c, x, opts, feeds, tracks)
  local level = opts.level or 1
  local inserter = opts.burner and "burner-inserter" or (level >= 3 and "bulk-inserter" or "fast-inserter")
  local rows = level >= 2 and BOTH_ROWS or WAGON_ROWS
  local track = opts.double and x + 4 or x
  local outer = c.in_station
  c.in_station = true
  local function side(sign)
    local function col(offset)
      return sign == 1 and track + offset or track + 1 - offset
    end
    local from_track = sign == 1 and "w" or "e"
    local belt = opts.stage and col(9) or col(5)
    local inner = opts.stage and col(8) or col(4)
    local pad = level >= 2 and add_pad(c, col(2), inner, col(3)) or nil
    for _, r in ipairs(rows) do
      local on_pad = r >= SPARE_ROWS[1] and pad or nil
      c:put(inserter, col(2), r, { dir = from_track, filter = opts.accepts or opts.item, pad = on_pad })
      c:put(CHEST, col(3), r, { tag = "in_chest", items = opts.stock, pad = on_pad })
      c:put(inserter, col(4), r, { dir = from_track, pad = on_pad })
      if opts.stage then
        c:put(inserter, col(8), r, { dir = from_track, pad = on_pad })
      end
    end
    if opts.stage then
      for _, r in ipairs(level >= 2 and { 8, 11, 15, 18 } or { 8, 11 }) do
        c:put(level >= 3 and "assembling-machine-3" or "assembling-machine-2", col(5), r,
          { recipe = opts.stage, tag = "machine", pad = r >= SPARE_ROWS[1] and pad or nil })
      end
    end
    for r = PLATFORM_FIRST, PLATFORM_LAST do
      c:belt(belt, r, "s", level)
    end
    reserve(c, math.min(col(2), inner), SPARE_ROWS[1], math.max(col(2), inner), SPARE_ROWS[#SPARE_ROWS])
    if not opts.burner then
      for _, r in ipairs(GAP_ROWS) do
        c:put("medium-electric-pole", col(3), r)
        if opts.stage then
          c:put("medium-electric-pole", col(8), r)
        end
      end
    end
    feeds[#feeds + 1] = belt
  end

  add_track(c, track, opts.track_bottom)
  c:put("train-stop", track + 2, 0, { dir = "n", tag = "stop_in" })
  if opts.double then
    side(-1)
  end
  side(1)
  c.in_station = outer
  tracks[#tracks + 1] = track
  c.platforms[#c.platforms + 1] = { item = opts.item, sides = opts.double and 2 or 1 }
  return track + (opts.snug and 6 or 8) + (opts.stage and 4 or 0)
end

-- Pick-up platform with its track on columns x and x+1. A belt running north feeds
-- chests, which load the train: one wagon at level 1, two at level 2, and two with bulk
-- inserters at level 3. With side = 1 the belt is east of the track on column x+5, with
-- side = -1 west of it on column x-4; the stop is always on the east. The caller brings
-- the product belt to row 21 of that column, heading north.
-- track_bottom shortens the track for sites with nothing further south to pass, and
-- belt_dir = "s" is for a product belt that arrives at row 7 heading south instead.
local function add_output_platform(c, x, side, track_bottom, belt_dir, level)
  level = level or 1
  local inserter = level >= 3 and "bulk-inserter" or "fast-inserter"
  local function col(offset)
    return side == 1 and x + offset or x + 1 - offset
  end
  local from_belt = side == 1 and "e" or "w"
  local outer = c.in_station
  c.in_station = true
  add_track(c, x, track_bottom)
  c:put("train-stop", x + 2, 0, { dir = "n", tag = "stop_out" })
  local pad = level >= 2 and add_pad(c, col(2), col(4), col(3)) or nil
  for _, r in ipairs(level >= 2 and BOTH_ROWS or WAGON_ROWS) do
    local on_pad = r >= SPARE_ROWS[1] and pad or nil
    c:put(inserter, col(2), r, { dir = from_belt, pad = on_pad })
    c:put(CHEST, col(3), r, { tag = "out_chest", pad = on_pad })
    c:put(inserter, col(4), r, { dir = from_belt, pad = on_pad })
  end
  for r = PLATFORM_FIRST, PLATFORM_LAST do
    c:belt(col(5), r, belt_dir or "n", level)
  end
  reserve(c, math.min(col(2), col(4)), SPARE_ROWS[1], math.max(col(2), col(4)), SPARE_ROWS[#SPARE_ROWS])
  for _, r in ipairs(GAP_ROWS) do
    c:put("medium-electric-pole", col(3), r)
  end
  c.in_station = outer
end

-- Continue a platform's belt south from the wagons down column `col`, turn east at
-- `row` and run to column `x_end`, ducking under every track east of it.
local function route(c, col, row, x_end, tracks, tier)
  for r = PLATFORM_LAST + 1, row - 1 do
    c:belt(col, r, "s", tier)
  end
  c:belt(col, row, "e", tier)
  local x = col + 1
  while x <= x_end do
    local track
    for _, t in ipairs(tracks) do
      if x == t - 1 then
        track = t
      end
    end
    if track then
      c:tunnel(x, track + 2, row, tier)
      x = track + 3
    else
      c:belt(x, row, "e", tier)
      x = x + 1
    end
  end
end

-- Bring every platform belt east to column tx and put them together there, on the
-- rows that belt_rows gives. The belts are taken westernmost first: the first two
-- side-load onto opposite lanes of the near belt, which leaves (tx, rows.near) heading
-- east, and the third and fourth onto the far belt, which leaves (tx, rows.far). Belts
-- from further west turn east further south, so none ever has to cross another, only
-- the tracks.
local function join_feeds(c, feeds, tracks, tx, tier, rows)
  local outer = c.in_station
  c.in_station = true
  for k, col in ipairs(feeds) do
    local row = rows.feeds[k]
    route(c, col, row, tx - 1, tracks, tier)
    c:belt(tx, row, row > (k <= 2 and rows.near or rows.far) and "n" or "s", tier)
  end
  c:belt(tx, rows.near, "e", tier)
  if rows.far then
    c:belt(tx, rows.far, "e", tier)
  end
  c.in_station = outer
end

-- Take the product belt from (x, PRODUCT_ROW) west into the pick-up platform at xo.
local function deliver(c, x, xo, tier)
  local outer = c.in_station
  c.in_station = true
  for i = x, xo + 6, -1 do
    c:belt(i, PRODUCT_ROW, "w", tier)
  end
  for y = PRODUCT_ROW, PLATFORM_LAST + 1, -1 do
    c:belt(xo + 5, y, "n", tier)
  end
  c.in_station = outer
end

-- Belts that reach several blocks of machines ---------------------------------------
--
-- Each block has an input belt that starts at column `col`, row `row`, heading north.
-- The first block's is reached along `row` from the west. When there are more blocks, a
-- splitter just west of the column sends half up it and the rest east along the row
-- below, to the next block. A block's own belt only takes what an ordinary belt can
-- carry, so each block ends up with its share however the splitters divide things.
--
-- k is the block's number from 0 and n the number of blocks; `from` is the first column
-- of this block's stretch of the trunk. `tunnel_to`, if given, is a column that the
-- trunk must go under on its way east, straight after the splitter.
local function tap(c, row, col, from, k, n, tier, tunnel_to)
  local last = k == n - 1
  local trunk = k == 0 and row or row + 1
  for i = from, col - 2 do
    c:belt(i, trunk, "e", tier)
  end
  if last then
    c:belt(col - 1, trunk, "e", tier)
    if k > 0 then
      c:belt(col, trunk, "n", tier)
    end
  else
    c:splitter(col - 1, row, "e", tier)
    if tunnel_to then
      c:tunnel(col, tunnel_to, row + 1, tier)
    else
      c:belt(col, row + 1, "e", tier)
    end
  end
end

-- The other way round, for products. Each block's product belt turns west at column
-- `col` on PRODUCT_ROW. The belt from the blocks further east arrives on the row below
-- and a splitter just west of the turn puts the two together, lane for lane.
-- `own` is the tier of belt one block's product needs. Returns the tier of belt this
-- block's product, with whatever joined it, should travel west on.
local function merge(c, col, k, n, tier, own)
  if k == n - 1 then
    c:belt(col - 1, PRODUCT_ROW, "w", own)
    return own or 1
  end
  c:splitter(col - 1, PRODUCT_ROW, "w", tier)
  return tier
end

-- After a block's product has gone under its own input belts and come up at column
-- `x`, drop it a row and take it west to column `to`, where the block before merges it.
local function hand_back(c, x, to, tier)
  c:belt(x, PRODUCT_ROW, "s", tier)
  for i = x, to, -1 do
    c:belt(i, PRODUCT_ROW + 1, "w", tier)
  end
end

-- Tanker platform with its track on columns x and x+1, serving one fluid wagon. A pump
-- can reach a stopped fluid wagon from a few particular rows (measured in game): row 11
-- for the first wagon and row 18 for a second. One pump is plenty at 1200 units a
-- second. It has a storage tank behind it, and a pipe runs on south from the tank.
-- `loading` fills trains from the tank; otherwise trains are emptied into it.
-- Returns the first column east of the platform. The caller pipes the tank to the
-- rest of the site: a pipe at (x+6, 21) or at (x+7, 13) .. (x+7, 20) joins it.
local PUMP_ROW = 11

local function add_fluid_platform(c, x, loading, item, tracks, track_bottom)
  add_track(c, x, track_bottom)
  c:put("train-stop", x + 2, 0, { dir = "n", tag = loading and "stop_out" or "stop_in" })
  c:put("pump", x + 2, PUMP_ROW, { dir = loading and "w" or "e" })
  c:put("storage-tank", x + 4, PUMP_ROW, { dir = "n", tag = "tank" })
  for y = PUMP_ROW + 3, PLATFORM_LAST do
    c:put("pipe", x + 6, y)
  end
  reserve(c, x + 2, SPARE_ROWS[1], x + 5, SPARE_ROWS[#SPARE_ROWS])
  c:put("medium-electric-pole", x + 2, 14)
  c:put("medium-electric-pole", x + 2, 21)
  tracks[#tracks + 1] = x
  if not loading then
    c.platforms[#c.platforms + 1] = { item = item, fluid = true, sides = 1 }
  end
  return x + 8
end

-- Lay pipe along `row` from column x1 to column x2 (in either direction), going
-- underground past anything already in the way. Stops early, joined up, if it meets
-- pipe that is already there. Returns false if something is in the way that it cannot
-- get past.
local function pipe_run(c, x1, x2, row)
  local step = x2 >= x1 and 1 or -1
  local open, away = step == 1 and "w" or "e", step == 1 and "e" or "w"
  local function free(x)
    return c:free(x, row, 1, 1)
  end
  local function is_pipe(x)
    local e = c.occ[(x + 4096) * 8192 + row + 4096]
    return e and e.name == "pipe"
  end
  local x = x1
  while (x2 - x) * step >= 0 do
    if is_pipe(x) then
      return true
    elseif not free(x) then
      return false
    end
    local last = x == x2
    if not last and is_pipe(x + step) then
      c:put("pipe", x, row)
      return true
    elseif not last and not free(x + step) then
      -- Surface again at the first free tile that has room to carry on from.
      local exit = x + 2 * step
      while not (free(exit) and (exit == x2 or free(exit + step) or is_pipe(exit + step))) do
        exit = exit + step
        if math.abs(exit - x) > 10 or (x2 - exit) * step < 0 then
          return false
        end
      end
      c:put("pipe-to-ground", x, row, { dir = open })
      c:put("pipe-to-ground", exit, row, { dir = away })
      x = exit + step
    else
      c:put("pipe", x, row)
      x = x + step
    end
  end
  return true
end

-- Every site has a radar, so that once the site has power the player can watch it on
-- the map from anywhere. It goes in the free spot nearest the site's big pole that an
-- existing pole already supplies, or failing that anywhere a pole of its own can be
-- wired in. It stays inside the site's footprint, and clear of the tracks and of the
-- two columns either side of them, where the player may want a stop or a signal.
-- Returns false if the site has no room for one.
-- The columns of every track and the two either side of it.
local function track_columns(c)
  local columns = {}
  for _, e in ipairs(c.ents) do
    if e.name == "straight-rail" then
      for x = e.x - 2, e.x + 3 do
        columns[x] = true
      end
    end
  end
  return columns
end

-- Whether a w by h footprint at (x, y) has nothing on it, is not ground kept for the
-- player, and is not in one of the site's ponds.
local function open_ground(c, x, y, w, h)
  if not c:free(x, y, w, h) then
    return false
  end
  for i = x, x + w - 1 do
    for j = y, y + h - 1 do
      if c.reserved and c.reserved[i * 65536 + j] then
        return false
      end
      for _, pond in ipairs(c.ponds) do
        if i >= pond.x1 and i <= pond.x2 and j >= pond.y1 and j <= pond.y2 then
          return false
        end
      end
    end
  end
  return true
end

local function add_radar(c)
  local grid
  local reserved = track_columns(c)
  for _, e in ipairs(c.ents) do
    if e.tag == "grid" then
      grid = e
    end
  end
  local poles = c:poles()
  local gx, gy = grid.x + 1, grid.y + 1
  local best, best_distance, spare, spare_distance = nil, math.huge, nil, math.huge
  for _, r in ipairs(c.rects or { c:bbox() }) do
    for x = r.x1, r.x2 - 3 do
      if not (reserved[x] or reserved[x + 1] or reserved[x + 2]) then
        for y = r.y1, r.y2 - 3 do
          if open_ground(c, x, y, 3, 3) then
            local distance = (x + 1.5 - gx) ^ 2 + (y + 1.5 - gy) ^ 2
            if Canvas.powered(poles, x, y, 3, 3) then
              if distance < best_distance then
                best, best_distance = { x, y }, distance
              end
            elseif distance < spare_distance and best == nil then
              -- Needs a pole of its own: on the tile west or east of its middle row.
              for _, px in ipairs({ x - 1, x + 3 }) do
                if px >= r.x1 and px < r.x2 and not reserved[px] and open_ground(c, px, y + 1, 1, 1) then
                  for _, p in ipairs(poles) do
                    if (px + 0.5 - p.cx) ^ 2 + (y + 1.5 - p.cy) ^ 2 <= math.min(p.wire, 9) ^ 2 then
                      spare, spare_distance = { x, y, px }, distance
                      break
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
  if best then
    c:put("radar", best[1], best[2], { tag = "radar" })
  elseif spare then
    c:put("radar", spare[1], spare[2], { tag = "radar" })
    c:put("medium-electric-pole", spare[3], spare[2] + 1, { tag = "radar-pole" })
  end
  return (best or spare) ~= nil
end

-- Lamps, so that a site is bright at night: one on every free spot that a pole already
-- supplies and that is LAMP_GAP tiles from the last. Like the radar they keep off the
-- tracks, the columns beside them and the ground kept for a longer platform.
local function add_lamps(c)
  local reserved = track_columns(c)
  local poles = c:poles()
  local lamps = {}
  for _, e in ipairs(c.ents) do
    if e.name == "small-lamp" then
      lamps[#lamps + 1] = e
    end
  end
  for _, r in ipairs(c.rects or { c:bbox() }) do
    for y = r.y1, r.y2 - 1 do
      for x = r.x1, r.x2 - 1 do
        if not reserved[x] and open_ground(c, x, y, 1, 1) and Canvas.powered(poles, x, y, 1, 1) then
          local apart = true
          for _, lamp in ipairs(lamps) do
            if (lamp.x - x) ^ 2 + (lamp.y - y) ^ 2 < LAMP_GAP ^ 2 then
              apart = false
              break
            end
          end
          if apart then
            lamps[#lamps + 1] = c:put("small-lamp", x, y)
          end
        end
      end
    end
  end
end

-- Give a drawn site its radar and lamps and check that everything is wired. `previous`
-- is the same site drawn one level lower: its radar and lamps stay where they are, as
-- far as the new level leaves room, and only new ground gets new lamps.
local function finish(c, previous)
  local has_radar = false
  local poles = c:poles()
  for _, e in ipairs(previous and previous.ents or {}) do
    -- A pole that powered one of them may have moved, in which case it goes.
    local kept = (e.tag == "radar" or e.name == "small-lamp") and Canvas.powered(poles, e.x, e.y, e.w, e.h)
    if (kept or e.tag == "radar-pole") and open_ground(c, e.x, e.y, e.w, e.h) then
      c:put(e.name, e.x, e.y, { tag = e.tag })
      has_radar = has_radar or e.tag == "radar"
    end
  end
  if not has_radar and not add_radar(c) then
    error("no room for a radar")
  end
  add_lamps(c)
  local problems = c:check_power()
  if #problems > 0 then
    error("power layout: " .. table.concat(problems, "; "))
  end
  return c
end

-- Platforms on the west, and east of them the machines, in blocks.
--
-- In a block, the near input belt comes up the west side, crosses over the top and runs
-- down the east side, so both columns of machines can reach it; the far belt, when
-- there is one, does the same just outside it and is reached by long-handed inserters.
-- The product belt runs down the middle between the columns. The left column drops
-- onto one of its lanes and the right column onto the other, so it leaves full.
--
--   far near  in  machine  out  product  out  machine  in  near far
--   bx  q0   q0+1 q0+2..4  q0+5  q0+6   q0+7  q0+8..10 q0+11 q0+12 q0+13
--
-- South of the blocks run the trunks that join them to the station: the product on
-- rows 23 and 24, the far belt on 26 and 27, the near belt on 29 and 30.
--
-- How a site grows with its level is set by def.grow:
--   "blocks" (the default): another block of machines east of the last, each level.
--   "length": the one block gets longer, with as many machines again each level and
--             faster belts inside it. For sites whose block is short to begin with.
--   "tier":   a second block at level 2, and at level 3 assembling machine 3s in
--             place of every assembler rather than a third block.
function layouts.process(def, level)
  level = level or 1
  local blocks, count, machine, inner = level, def.count, def.machine, 1
  if def.grow == "length" then
    blocks, count, inner = 1, def.count * level, level
  elseif def.grow == "tier" then
    blocks = math.min(level, 2)
    if level == 3 then
      machine, inner = "assembling-machine-3", 2
    end
  end
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  local belts = 0
  for _, platform in ipairs(def.platforms) do
    belts = belts + (platform.double and 2 or 1)
  end
  local rows = belt_rows(belts)
  local x = 0
  for i, platform in ipairs(def.platforms) do
    x = add_input_platform(c, x, {
      level = level,
      track_bottom = rows.bottom,
      double = platform.double,
      item = platform.item,
      accepts = platform.accepts,
      stage = platform.stage,
      snug = i == #def.platforms and not def.has_output,
    }, feeds, tracks)
  end
  local xo = x
  add_output_platform(c, xo, 1, rows.bottom, nil, level)
  tracks[#tracks + 1] = xo
  local tx = xo + 6
  local far = #feeds >= 3
  join_feeds(c, feeds, tracks, tx, level, rows)

  local pitch = far and 17 or 15
  local left = math.ceil(count / 2)
  local top = BLOCK_BOTTOM + 1 - 3 * left -- first row of a block
  local second = far and "long-handed-inserter" or "fast-inserter"
  for k = 0, blocks - 1 do
    local q0 = tx + (far and 3 or 2) + k * pitch
    local bx = far and q0 - 1 or q0

    -- Near belt: up the west side, over the top, down the east side.
    tap(c, rows.near, q0, k == 0 and tx + 1 or q0 - pitch + 1, k, blocks, level)
    for y = rows.near, top, -1 do
      c:belt(q0, y, "n", inner)
    end
    for i = q0, q0 + 11 do
      c:belt(i, top - 1, "e", inner)
    end
    for y = top - 1, BLOCK_BOTTOM do
      c:belt(q0 + 12, y, "s", inner)
    end
    if far then
      -- The far trunk has to duck under the near belt on its way to the next block.
      tap(c, rows.far, bx, k == 0 and tx + 1 or q0 - pitch + 2, k, blocks, level, q0 + 1)
      for y = rows.far, top - 1, -1 do
        c:belt(bx, y, "n", inner)
      end
      for i = bx, bx + 13 do
        c:belt(i, top - 2, "e", inner)
      end
      for y = top - 2, BLOCK_BOTTOM do
        c:belt(bx + 14, y, "s", inner)
      end
    end

    for i = 0, count - 1 do
      local row = BLOCK_BOTTOM - 2 - 3 * math.floor(i / 2)
      if i % 2 == 0 then
        c:put(machine, q0 + 2, row, { recipe = def.recipe, tag = "machine" })
        c:put("fast-inserter", q0 + 1, row, { dir = "w" })
        c:put(second, q0 + 1, row + 1, { dir = "w" })
        c:put("fast-inserter", q0 + 5, row + 1, { dir = "w" })
        c:put("medium-electric-pole", q0 + 1, row + 2)
        c:put("medium-electric-pole", q0 + 5, row + 2)
      else
        c:put(machine, q0 + 8, row, { recipe = def.recipe, tag = "machine" })
        c:put("fast-inserter", q0 + 11, row, { dir = "e" })
        c:put(second, q0 + 11, row + 1, { dir = "e" })
        c:put("fast-inserter", q0 + 7, row + 1, { dir = "e" })
        c:put("medium-electric-pole", q0 + 11, row + 2)
      end
    end

    -- Product belt: down the middle, then west under the input belts.
    for y = top, BLOCK_BOTTOM do
      c:belt(q0 + 6, y, "s", inner)
    end
    c:belt(q0 + 6, PRODUCT_ROW, "w", inner)
    local tier = merge(c, q0 + 6, k, blocks, level, inner)
    for i = q0 + 4, q0 + 2, -1 do
      c:belt(i, PRODUCT_ROW, "w", tier)
    end
    c:tunnel(q0 + 1, bx - 1, PRODUCT_ROW, tier)
    if k == 0 then
      deliver(c, tx, xo, level)
    else
      hand_back(c, bx - 2, q0 - pitch + 6, tier)
    end
    -- The trunks' ground, under the block, is not for lamps.
    reserve(c, tx + 1, PRODUCT_ROW + 1, q0 + 13, rows.near + 1)
  end
  c:put("big-electric-pole", tx, 2, { tag = "grid" })
  return finish(c, level > 1 and layouts.get(def.id, 0, level - 1).canvas or nil)
end

-- A research lab: three drop-off platforms and no pick-up. Labs use science slowly, so
-- one belt of each kind is enough for any number of them, and the layout is a snake.
-- Labs stand in pairs of columns, back to back, with a pair of belts (near and far)
-- either side of each pair of columns. The belts go up past the first pair, over the
-- top, down between the first and second pairs, along the bottom and up again, and so
-- on. Each level adds a pair of columns and the next stretch of belt.
--
--   far near in lab lab in near far in lab lab in far near in lab lab in near far
--
-- A lab takes from the belt beside its inserters with a fast inserter and from the one
-- beyond it with a long-handed one, whichever of the two each happens to be.
function layouts.labs(def, level)
  level = level or 1
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  local rows = belt_rows(#def.platforms)
  local x = 0
  for i, platform in ipairs(def.platforms) do
    x = add_input_platform(c, x, {
      level = level, item = platform.item, snug = i == #def.platforms, track_bottom = rows.bottom,
    }, feeds, tracks)
  end
  local tx = x
  join_feeds(c, feeds, tracks, tx, level, rows)
  local q0 = tx + 3
  local tall = def.count / 2
  local top = BLOCK_BOTTOM + 1 - 3 * tall

  -- First pair of belts, up the west side, and over the top.
  c:belt(tx + 1, rows.near, "e", level)
  c:belt(tx + 2, rows.near, "e", level)
  c:belt(tx + 1, rows.far, "e", level)
  for y = rows.near, top, -1 do
    c:belt(q0, y, "n")
  end
  for y = rows.far, top - 1, -1 do
    c:belt(q0 - 1, y, "n")
  end
  for i = q0, q0 + 8 do
    c:belt(i, top - 1, "e")
  end
  for i = q0 - 1, q0 + 9 do
    c:belt(i, top - 2, "e")
  end
  -- Second pair, down between the first and second pairs of columns.
  for y = top - 1, BLOCK_BOTTOM do
    c:belt(q0 + 9, y, "s")
  end
  for y = top - 2, BLOCK_BOTTOM do
    c:belt(q0 + 10, y, "s")
  end
  if level >= 2 then
    -- Along the bottom, the far belt inside the near one, and up the third pair.
    c:belt(q0 + 9, PRODUCT_ROW, "s")
    for i = q0 + 9, q0 + 19 do
      c:belt(i, PRODUCT_ROW + 1, "e")
    end
    for i = q0 + 10, q0 + 18 do
      c:belt(i, PRODUCT_ROW, "e")
    end
    for y = PRODUCT_ROW + 1, top, -1 do
      c:belt(q0 + 20, y, "n")
    end
    for y = PRODUCT_ROW, top, -1 do
      c:belt(q0 + 19, y, "n")
    end
  end
  if level >= 3 then
    -- Over the top again and down the fourth pair.
    for i = q0 + 20, q0 + 28 do
      c:belt(i, top - 1, "e")
    end
    c:belt(q0 + 19, top - 1, "n")
    for i = q0 + 19, q0 + 29 do
      c:belt(i, top - 2, "e")
    end
    for y = top - 1, BLOCK_BOTTOM do
      c:belt(q0 + 29, y, "s")
    end
    for y = top - 2, BLOCK_BOTTOM do
      c:belt(q0 + 30, y, "s")
    end
  end

  for pair = 0, level - 1 do
    local west = q0 + 2 + 10 * pair -- first column of labs in this pair
    for i = 0, tall - 1 do
      local row = BLOCK_BOTTOM - 2 - 3 * i
      for _, side in ipairs({ { west, west - 1, "w" }, { west + 3, west + 6, "e" } }) do
        c:put(def.machine, side[1], row, { tag = "machine" })
        c:put("fast-inserter", side[2], row, { dir = side[3] })
        c:put("long-handed-inserter", side[2], row + 1, { dir = side[3] })
        c:put("medium-electric-pole", side[2], row + 2)
      end
    end
  end
  c:put("big-electric-pole", tx, 2, { tag = "grid" })
  return finish(c, level > 1 and layouts.get(def.id, 0, level - 1).canvas or nil)
end

-- The circuit works makes its own copper cable. It is built from the classic module of
-- three cable assemblers feeding two circuit assemblers directly, inserter to inserter,
-- with no cable ever touching a belt. Modules are stacked in a strip:
--
--   copper  in  cable   to   circuit  in/out  iron   circuits
--   x0     x0+1 x0+2..4 x0+5 x0+6..8   x0+9   x0+10   x0+11
--
-- Copper plates come up the west side on a full belt. Iron plates come up beside the
-- circuit assemblers, which take them with a fast inserter and put their circuits
-- across the iron belt onto the circuit belt with two long-handed ones.
--
-- Level 2 adds the mirror image of the strip east of the two inner belts, sharing them:
-- its circuit assemblers put circuits on the belt beside them, on the other lane, and
-- reach across it for iron. Its copper comes up the far east side. Level 3 adds a
-- module to the north end of both strips.
function layouts.circuits(def, level)
  level = level or 1
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  -- Iron comes east on the row nearest the platforms, with the copper belts below it.
  local iron_row = 25
  local rows = { near = 27, feeds = { 28, 26 }, bottom = 28 }
  local x = add_input_platform(c, 0, {
    level = level, double = true, item = def.platforms[1].item, track_bottom = rows.bottom,
  }, feeds, tracks)
  local iron = {}
  local xo = add_input_platform(c, x, { level = level, item = def.platforms[2].item, track_bottom = rows.bottom }, iron, tracks)
  add_output_platform(c, xo, 1, rows.bottom, nil, level)
  tracks[#tracks + 1] = xo
  local tx = xo + 6
  local x0 = tx + 2
  local strips = level >= 2 and 2 or 1
  local modules = def.modules + (level == 3 and 1 or 0)
  local top = BLOCK_BOTTOM + 1 - 9 * modules

  -- Copper: both of its platform's belts join into one, which goes up the west side
  -- and, when there is a second strip, on along the bottom and up the east side.
  join_feeds(c, feeds, tracks, tx, level, rows)
  tap(c, rows.near, x0, tx + 1, 0, strips, level)
  for y = rows.near, top, -1 do
    c:belt(x0, y, "n")
  end
  if strips == 2 then
    for i = x0 + 1, x0 + 20 do
      c:belt(i, rows.near + 1, "e", level)
    end
    for y = rows.near + 1, top, -1 do
      c:belt(x0 + 21, y, "n", y == rows.near + 1 and level or 1)
    end
  end
  -- Iron: east under the copper belt, then north, under the circuits on their way out.
  c.in_station = true
  route(c, iron[1], iron_row, tx, tracks, level)
  c.in_station = false
  c:tunnel(tx + 1, x0 + 1, iron_row, level)
  for i = x0 + 2, x0 + 9 do
    c:belt(i, iron_row, "e", level)
  end
  c:belt(x0 + 10, iron_row, "n", level)
  c:shaft(x0 + 10, PRODUCT_ROW + 1, PRODUCT_ROW - 1, level)
  for y = BLOCK_BOTTOM - 1, top, -1 do
    c:belt(x0 + 10, y, "n", level)
  end
  -- Circuits: down beside the iron, then west over it and under the copper belt.
  for y = top, BLOCK_BOTTOM do
    c:belt(x0 + 11, y, "s", level)
  end
  for i = x0 + 11, x0 + 2, -1 do
    c:belt(i, PRODUCT_ROW, "w", level)
  end
  c:tunnel(x0 + 1, x0 - 1, PRODUCT_ROW, level)
  deliver(c, tx, xo, level)

  for m = 0, modules - 1 do
    local r = top + 9 * m
    -- West strip.
    for j = 0, 2 do
      c:put(def.machine, x0 + 2, r + 3 * j, { recipe = def.cable, tag = "machine" })
      c:put("fast-inserter", x0 + 1, r + 3 * j + 1, { dir = "w" })
    end
    for _, e in ipairs({ r + 1, r + 5 }) do
      c:put(def.machine, x0 + 6, e, { recipe = def.recipe, tag = "machine" })
      for row = e, e + 2 do
        -- Three inserters from the cable assemblers: 4.5 cables a second, as needed.
        c:put("fast-inserter", x0 + 5, row, { dir = "w" })
      end
      c:put("long-handed-inserter", x0 + 9, e, { dir = "w" })
      c:put("fast-inserter", x0 + 9, e + 1, { dir = "e" })
      c:put("long-handed-inserter", x0 + 9, e + 2, { dir = "w" })
    end
    c:put("medium-electric-pole", x0 + 1, r + 2)
    c:put("medium-electric-pole", x0 + 1, r + 6)
    c:put("medium-electric-pole", x0 + 5, r + 4)
    c:put("medium-electric-pole", x0 + 9, r + 4)
    if strips == 2 then
      -- East strip, the mirror image.
      for j = 0, 2 do
        c:put(def.machine, x0 + 17, r + 3 * j, { recipe = def.cable, tag = "machine" })
        c:put("fast-inserter", x0 + 20, r + 3 * j + 1, { dir = "e" })
      end
      for _, e in ipairs({ r + 1, r + 5 }) do
        c:put(def.machine, x0 + 13, e, { recipe = def.recipe, tag = "machine" })
        for row = e, e + 2 do
          c:put("fast-inserter", x0 + 16, row, { dir = "e" })
        end
        c:put("long-handed-inserter", x0 + 12, e, { dir = "w" })
        c:put("fast-inserter", x0 + 12, e + 1, { dir = "e" })
        c:put("long-handed-inserter", x0 + 12, e + 2, { dir = "w" })
      end
      c:put("medium-electric-pole", x0 + 20, r + 2)
      c:put("medium-electric-pole", x0 + 20, r + 6)
      c:put("medium-electric-pole", x0 + 16, r + 4)
      c:put("medium-electric-pole", x0 + 12, r + 4)
    end
  end
  reserve(c, tx + 1, PRODUCT_ROW + 1, x0 + 22, rows.near + 1)
  c:put("big-electric-pole", tx, 2, { tag = "grid" })
  return finish(c, level > 1 and layouts.get(def.id, 0, level - 1).canvas or nil)
end

-- Boilers and steam engines burning coal that arrives by train. The platform uses
-- burner inserters, so the plant can always restart itself after running dry. It starts
-- with very little coal: enough to light whatever the player first connects to it, and
-- to make a coal train the first thing worth setting up. Water comes from a pond the
-- site brings with it.
--
-- The fuel belt runs east between two rows of boilers, one facing north and one south,
-- each with two rows of steam engines beyond it.
function layouts.power(def)
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  local rows = belt_rows(2)
  local tx = add_input_platform(c, 0, {
    track_bottom = rows.bottom,
    double = true,
    item = def.platforms[1].item,
    burner = true,
    stock = { { name = "coal", count = 20 } },
  }, feeds, tracks)
  local X0 = tx + 2
  local per_row = def.count / 2
  local last = X0 + 3 * per_row - 1
  local belt = 16 -- row of the fuel belt

  join_feeds(c, feeds, tracks, tx, 1, rows)
  for y = rows.near, belt + 1, -1 do
    c:belt(tx + 1, y, "n")
  end
  for i = tx + 1, last do
    c:belt(i, belt, "e")
  end

  for i = 0, per_row - 1 do
    local x = X0 + 3 * i
    local fuel = { { name = "coal", count = 5 } }
    c:put("boiler", x, belt - 3, { dir = "n", items = fuel, tag = "machine" })
    c:put("burner-inserter", x + 1, belt - 1, { dir = "s" })
    c:put("steam-engine", x, belt - 8, { dir = "n", tag = "machine" })
    c:put("steam-engine", x, belt - 13, { dir = "n", tag = "machine" })
    c:put("boiler", x, belt + 2, { dir = "s", items = fuel, tag = "machine" })
    c:put("burner-inserter", x + 1, belt + 1, { dir = "n" })
    c:put("steam-engine", x, belt + 4, { dir = "n", tag = "machine" })
    c:put("steam-engine", x, belt + 9, { dir = "n", tag = "machine" })
    -- The engines stand shoulder to shoulder, so poles go at their far ends: beyond the
    -- outer rows, and in the fuel inserter rows where they just reach the inner ones.
    if i % 2 == 0 then
      c:put("medium-electric-pole", x + 2, belt - 14)
      c:put("medium-electric-pole", x + 2, belt - 1)
      c:put("medium-electric-pole", x + 2, belt + 1)
      c:put("medium-electric-pole", x + 2, belt + 14)
    end
  end
  for y = belt - 14, belt + 10, 6 do
    -- One of these rows is the coal belt's; that pole goes just below it.
    c:put("medium-electric-pole", tx - 2, c:free(tx - 2, y, 1, 1) and y or y + 1)
  end
  -- Water enters the east end of both boiler rows and passes from boiler to boiler.
  for y = belt - 2, belt + 2 do
    c:put("pipe", last + 1, y)
  end
  c:put("offshore-pump", last + 2, belt, { dir = "e" })
  c:pond(last + 3, belt - 3, last + 8, belt + 3)

  c:put("big-electric-pole", tx - 1, 4, { tag = "grid" })
  return finish(c)
end


-- A plastic or sulfur works. Crude oil arrives by tanker and is the only fluid that
-- ever travels by train; everything else happens on site:
--
--   crude trunk | refineries (basic oil processing) | gas trunk | chemical plants | belts
--
-- The refineries stand in a column facing east, taking crude from the pipe on their
-- west and giving petroleum gas to the pipe on their east. The chemical plants face
-- west onto that gas pipe. Coal for plastic comes in on a belt up the far east side and
-- is reached with long-handed inserters; the product leaves on the belt between.
-- Sulfur needs water instead, from a pump on a pond the site brings with it.
--
-- Level 2 adds the same again east of the belts, turned to face the other way, so that
-- both sides share the product belt and the coal belt. Level 3 lengthens both sides
-- with def.more_refineries refineries and def.more_plants plants.
function layouts.chemical(def, level)
  level = level or 1
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  -- Crude crosses under the tracks on row 24 and reaches the east side along row 25;
  -- coal, if any, comes in below them.
  local rows = { near = 26, feeds = { 27 }, bottom = def.solid and 26 or 24 }
  local x = add_fluid_platform(c, 0, false, "crude-oil", tracks, rows.bottom)
  if def.solid then
    x = add_input_platform(c, x, { level = level, item = def.solid, track_bottom = rows.bottom }, feeds, tracks)
  end
  local xo = x
  add_output_platform(c, xo, 1, rows.bottom, nil, level)
  tracks[#tracks + 1] = xo
  local tx = xo + 6
  if def.solid then
    join_feeds(c, feeds, tracks, tx, level, rows)
  end
  -- Crude: from the platform's tank, east under the other platforms.
  c.in_station = true
  for y = 21, 23 do
    c:put("pipe", 6, y)
  end
  if not pipe_run(c, 6, tx, 24) then
    error("crude pipe is blocked")
  end
  c.in_station = false
  -- West of the crude trunk, which at level 3 comes up past here.
  c:put("big-electric-pole", tx - 1, -2, { tag = "grid" })

  local both = level >= 2
  local more_refineries = level == 3 and def.more_refineries or 0
  local more_plants = level == 3 and def.more_plants or 0
  local crude, rx = tx + 1, tx + 2 -- crude trunk column, refineries' west column
  local gas, px = rx + 5, rx + 6 -- gas trunk column, plants' west column
  local ins, out_belt = px + 3, px + 4
  local in_belt = def.solid and px + 5 or nil
  -- A pole at (col, row), or on the next free tile of the column if that one is taken.
  local function pole(col, row)
    for _, y in ipairs({ row, row + 1, row - 1 }) do
      if c:free(col, y, 1, 1) then
        c:put("medium-electric-pole", col, y)
        return
      end
    end
  end

  -- West side. The refineries and plants a later level adds go north of the first ones.
  local refinery_top = def.refinery_top - 5 * more_refineries
  local plant_top = def.plant_top - 3 * more_plants
  for ry = refinery_top, def.refinery_top + 5 * (def.refineries - 1), 5 do
    c:put("oil-refinery", rx, ry, { dir = "e", recipe = "basic-oil-processing", tag = "machine" })
    pole(crude - 1, ry + 2)
  end
  local plants_bottom = def.plant_top + 3 * def.plants - 1
  for py = plant_top, plants_bottom, 3 do
    c:put("chemical-plant", px, py, { dir = "w", recipe = def.recipe, tag = "machine" })
    c:put("fast-inserter", ins, py + 1, { dir = "w" })
    if def.solid then
      c:put("long-handed-inserter", ins, py, { dir = "e" })
    end
    c:put("medium-electric-pole", ins, py + 2)
  end
  for y = refinery_top + 3, both and 25 or 24 do
    c:put("pipe", crude, y)
  end
  -- Gas: one trunk past every refinery outlet and every plant inlet. A sulfur plant
  -- takes gas at its upper inlet only; its lower one is for water.
  local gas_top = math.min(refinery_top + 4, plant_top)
  local gas_bottom = math.max(def.refinery_top + 5 * (def.refineries - 1) + 4, def.water and def.plant_top or plants_bottom)
  for y = gas_top, gas_bottom do
    c:put("pipe", gas, y)
  end
  if def.water then
    c:put("pipe", gas, plants_bottom)
    c:put("pipe", gas, plants_bottom + 1)
    c:put("offshore-pump", gas, plants_bottom + 2, { dir = "s" })
    c:pond(gas - 2, plants_bottom + 3, gas + 2, BLOCK_BOTTOM)
  end
  for y = gas_top - 2, plants_bottom, 6 do
    pole(ins, y)
  end
  pole(gas, gas_top - 2)
  local belts_top = plant_top
  local east_crude

  if both then
    -- East side, turned half way round: plants beside the belts, then gas, refineries
    -- and crude. A refinery facing west takes crude on its east at its second row and
    -- gives gas on its west at its first.
    local east = (in_belt or out_belt) + 1 -- the east plants' inserters
    local px2, gas2, rx2, crude2 = east + 1, east + 4, east + 5, east + 10
    local rows, gas2_top, gas2_bottom = {}, nil, nil
    if def.water then
      -- A plant facing east has its water inlet above its gas inlet, so this side is
      -- upside down too: pond at the top, then pump, plant and refineries, and the
      -- refinery that level 3 adds goes at the bottom.
      local slots = def.refineries + def.more_refineries
      for k = def.more_refineries - more_refineries, slots - 1 do
        rows[#rows + 1] = BLOCK_BOTTOM + 1 - 5 * (k + 1)
      end
      local first = BLOCK_BOTTOM + 1 - 5 * slots
      local py = first - 3
      c:put("chemical-plant", px2, py, { dir = "e", recipe = def.recipe, tag = "machine" })
      c:put("fast-inserter", east, py + 1, { dir = "e" })
      c:put("medium-electric-pole", east, py + 2)
      c:put("pipe", gas2, py)
      c:put("pipe", gas2, py - 1)
      c:put("offshore-pump", gas2, py - 2, { dir = "n" })
      c:pond(gas2 - 2, py - 6, gas2 + 2, py - 3)
      pole(gas2, py + 1) -- between the two inlets, to wire the refineries to the plant
      gas2_top, gas2_bottom = py + 2, rows[1]
      belts_top = math.min(belts_top, py)
    else
      for ry = refinery_top, def.refinery_top + 5 * (def.refineries - 1), 5 do
        rows[#rows + 1] = ry
      end
      -- These plants need all three of their inserter tiles: one fast inserter for the
      -- coal beside them and two long-handed ones to reach the product belt. So they
      -- stand a row apart, with their poles in the gaps.
      local first = def.plant_top - 4 * more_plants
      local last = def.plant_top + 4 * (def.plants - 1)
      for py = first, last, 4 do
        c:put("chemical-plant", px2, py, { dir = "e", recipe = def.recipe, tag = "machine" })
        c:put("fast-inserter", east, py, { dir = "w" })
        c:put("long-handed-inserter", east, py + 1, { dir = "e" })
        c:put("long-handed-inserter", east, py + 2, { dir = "e" })
        c:put("medium-electric-pole", east, py + 3)
      end
      gas2_top, gas2_bottom = math.min(refinery_top, first), math.max(rows[#rows] + 4, last + 2)
      belts_top = math.min(belts_top, first)
      pole(gas2, gas2_top - 1) -- wires the refineries to the rest
    end
    local crude2_top = math.huge
    for _, ry in ipairs(rows) do
      c:put("oil-refinery", rx2, ry, { dir = "w", recipe = "basic-oil-processing", tag = "machine" })
      pole(crude2 + 1, ry + 2)
      crude2_top = math.min(crude2_top, ry + 1)
    end
    for y = gas2_top, gas2_bottom do
      c:put("pipe", gas2, y)
    end
    for y = crude2_top, 25 do
      c:put("pipe", crude2, y)
    end
    east_crude = crude2
  end

  -- Product: south down its belt, west under the crude trunk, into the pick-up platform.
  for y = belts_top, BLOCK_BOTTOM do
    c:belt(out_belt, y, "s")
  end
  for i = out_belt, crude + 2, -1 do
    c:belt(i, PRODUCT_ROW, "w")
  end
  c:tunnel(crude + 1, crude - 1, PRODUCT_ROW)
  c.in_station = true
  for y = PRODUCT_ROW, PLATFORM_LAST + 1, -1 do
    c:belt(xo + 5, y, "n", level)
  end
  c.in_station = false
  if def.solid then
    for i = tx + 1, in_belt - 1 do
      c:belt(i, rows.near, "e", level)
    end
    for y = rows.near, belts_top, -1 do
      c:belt(in_belt, y, "n")
    end
  end
  -- Crude for the east side: along row 25 from the west trunk, under the belts.
  if east_crude and not pipe_run(c, crude + 1, east_crude - 1, 25) then
    error("crude pipe to the east side is blocked")
  end
  reserve(c, tx + 1, PRODUCT_ROW + 1, out_belt + 14, rows.near + 1)
  return finish(c, level > 1 and layouts.get(def.id, 0, level - 1).canvas or nil)
end

-- Pumpjacks on a natural crude oil field, piped to a tanker pick-up platform west of
-- it. args.wells lists the top-left tile of each pumpjack, in local coordinates, as
-- worked out by plan_oil. Each pumpjack faces west and its pipe runs west to a trunk
-- beside the platform's tanks. A well whose pipe cannot get through is left out.
-- Returns nil if the field cannot be wired up.
function layouts.oil(def, args)
  local c = Canvas.new()
  c.platforms = {}
  local tracks = {}
  add_fluid_platform(c, 0, true, nil, tracks)
  local trunk = 7

  local jacks = {}
  for i, well in ipairs(args.wells) do
    jacks[i] = c:put("pumpjack", well[1], well[2], { dir = "w", tag = "machine" })
  end
  -- A pumpjack's outlet is at a different corner for each way it faces. Try west first,
  -- then south and north, which put the pipe on a different row when a neighbouring
  -- well is in the way. A well that cannot be reached at all is left out.
  local wells = {}
  local top, bottom = 13, 20
  for i, well in ipairs(args.wells) do
    local lx, ly = well[1], well[2]
    local piped
    for _, option in ipairs({ { "w", lx - 1, ly }, { "s", lx, ly + 3 }, { "n", lx + 2, ly - 1 } }) do
      local mark = #c.ents
      if not piped and pipe_run(c, option[2], trunk + 1, option[3]) then
        jacks[i].dir = option[1]
        piped = option[3]
      elseif not piped then
        c:rollback(mark)
      end
    end
    if piped then
      wells[#wells + 1] = well
      top, bottom = math.min(top, piped), math.max(bottom, piped)
    else
      c:rollback(nil, jacks[i])
    end
  end
  if #wells < 2 then
    return nil, "fewer than two wells could be piped"
  end
  for y = top, bottom do
    c:put("pipe", trunk, y)
  end

  -- Poles: one beside each pumpjack, a line of them back along its pipe, and a line
  -- down the trunk to the platform.
  local function pole_near(x, y)
    for _, d in ipairs({ { 0, 0 }, { 0, 1 }, { 0, -1 }, { 1, 0 }, { -1, 0 }, { 1, 1 }, { -1, -1 }, { 0, 2 }, { 0, -2 } }) do
      if c:free(x + d[1], y + d[2], 1, 1) then
        c:put("medium-electric-pole", x + d[1], y + d[2])
        return
      end
    end
  end
  for _, well in ipairs(wells) do
    pole_near(well[1] + 3, well[2] + 1)
    for x = well[1] - 3, trunk + 2, -6 do
      pole_near(x, well[2] + 1)
    end
  end
  for y = top, bottom + 5, 5 do
    pole_near(trunk + 1, y + 1)
  end
  pole_near(trunk + 1, 14)
  c:put("big-electric-pole", 4, 8, { tag = "grid" })

  local east = trunk + 1
  for _, well in ipairs(wells) do
    east = math.max(east, well[1] + 4)
  end
  c.rects = {
    { x1 = 0, y1 = TRACK_TOP, x2 = trunk + 2, y2 = TRACK_BOTTOM + 2 },
    { x1 = trunk, y1 = top - 2, x2 = east, y2 = bottom + 5 },
  }
  add_radar(c) -- a field with no room for one does without
  add_lamps(c)
  local problems = c:check_power()
  if #problems > 0 then
    return nil, problems[1]
  end
  return c
end

-- Decide where an oil field's platform goes. `wells` is a list of { x, y } world tiles
-- at the centre of each crude oil spot. The platform stands west of the westernmost
-- well, level with the middle of the field. Returns { origin, args } for layouts.oil.
function layouts.plan_oil(wells)
  local west, sum_y = math.huge, 0
  for _, w in ipairs(wells) do
    west, sum_y = math.min(west, w[1]), sum_y + w[2]
  end
  -- Rails sit on a 2-tile grid, so the origin must be even.
  local ox = 2 * math.floor((west - 1 - 11) / 2)
  local oy = 2 * math.floor((sum_y / #wells - 14) / 2)
  local args = { wells = {} }
  for _, w in ipairs(wells) do
    args.wells[#args.wells + 1] = { w[1] - 1 - ox, w[2] - 1 - oy }
  end
  table.sort(args.wells, function(a, b)
    return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
  end)
  return { origin = { x = ox, y = oy }, args = args }
end


-- Drills on a natural ore patch. args.count is the number of drill columns, and
-- args.north[i] / args.south[i] say whether column i has a drill above / below the belt;
-- drills are left out where there is too little ore under them. See plan_mine.
--
-- The drill field is at the same local columns in every variant. args.beside puts it
-- level with the platform rather than south of it, which makes a compact mine; args.flip
-- puts the platform east of the field instead of west. Between them a mine has four
-- ways to fit around whatever else is nearby.
--
-- Levels. Each upgrade adds another line of drills, LINE_PITCH rows north or south of
-- the ones there are, on whatever ore is left: args.lines lists them in the order they
-- were added, as { row, north, south } with `row` the row of the line's belt. `level`
-- says how many lines to draw, counting the first; by default all of them. A new line's
-- belt runs to the platform end of the field and turns towards the first line, and a
-- splitter puts it onto the first line's belt before that reaches the platform:
--
--   column 10 / 9   carry the first / second line south of the first one north
--   column 9 / 8    carry the first / second line north of it south
--
-- (mirrored when the platform is on the east).
function layouts.mine(def, args, level)
  local lines = args.lines or {}
  level = level or 1 + #lines
  local c = Canvas.new()
  local last = FIELD_X + 3 * args.count - 1
  local belt_row = args.beside and BELT_ROW_BESIDE or BELT_ROW_BELOW
  local track, belt_col, link_col, grid_col
  if args.flip then
    track = last + 10 + (last % 2) -- tracks need an even column
    belt_col, link_col, grid_col = track - 4, last + 3, track - 7
  else
    track, belt_col, link_col, grid_col = 0, 5, FIELD_X - 3, 6
  end
  -- Columns between the field and the platform are counted from the field: 10 is the
  -- one beside the drills. X turns such a column, and W the way a belt heads towards
  -- the platform, into what they are on this side of the field.
  local function X(col)
    return args.flip and FIELD_X + last - col or col
  end
  local W = args.flip and "e" or "w"

  -- A short track keeps the mine compact, so that mines on neighbouring patches fit.
  add_output_platform(c, track, args.flip and -1 or 1, PLATFORM_LAST + 2, args.beside and "s" or "n", level)
  c.platforms = {}

  local function drills(row, north, south)
    for i = 0, args.count - 1 do
      local x = FIELD_X + 3 * i
      if north[i + 1] then
        c:put("electric-mining-drill", x, row - 3, { dir = "s", tag = "machine" })
      end
      if south[i + 1] then
        c:put("electric-mining-drill", x, row + 1, { dir = "n", tag = "machine" })
      end
      if i % 2 == 0 then
        for _, y in ipairs({ row - 4, row + 4 }) do
          if c:free(x + 1, y, 1, 1) then
            c:put("medium-electric-pole", x + 1, y)
          end
        end
      end
    end
  end

  -- The other lines first, so that the first line's belt knows where its splitters go.
  local splitters = {}
  local south, north = {}, {}
  for i = 1, level - 1 do
    local line = lines[i]
    local side = line.row > belt_row and south or north
    side[#side + 1] = line
  end
  for _, side in ipairs({ south, north }) do
    table.sort(side, function(a, b)
      return math.abs(a.row - belt_row) < math.abs(b.row - belt_row)
    end)
    local away = side == south and 1 or -1 -- rows grow away from the first line
    local toward = side == south and "n" or "s"
    -- Where a second line on this side joins the first one's belt, two rows short of
    -- that line's own row.
    local join = side[2] and side[1].row - 2 * away
    for nth, line in ipairs(side) do
      drills(line.row, line.north, line.south)
      -- The column this line's belt turns towards the first line on.
      local riser = (side == south and 10 or 9) - (nth - 1)
      for col = riser + 1, last do
        c:belt(X(col), line.row, W)
      end
      c:belt(X(riser), line.row, toward, level)
      if nth == 1 then
        for y = line.row - away, belt_row + 2 * away, -away do
          if y ~= join then
            c:belt(X(riser), y, toward, level)
          end
        end
        if side == south then
          c:belt(X(10), belt_row + 1, W, level)
          c:splitter(X(9), belt_row, W, level)
          splitters[9] = true
        else
          c:belt(X(9), belt_row - 1, W, level)
          c:belt(X(8), belt_row - 1, W, level)
          c:splitter(X(7), belt_row - 1, W, level)
          splitters[7] = true
        end
      else
        for y = line.row - away, join + away, -away do
          c:belt(X(riser), y, toward, level)
        end
        c:splitter(math.min(X(riser), X(riser + 1)), join, toward, level)
      end
    end
  end

  drills(belt_row, args.north, args.south)
  -- The first line's belt: ordinary under the drills, and as fast as the level needs
  -- from there to the platform.
  for col = last, FIELD_X, -1 do
    c:belt(X(col), belt_row, W)
  end
  local x = X(10)
  while x ~= belt_col do
    local col = args.flip and FIELD_X + last - x or x
    if not splitters[col] then
      c:belt(x, belt_row, W, level)
    end
    x = x + (args.flip and 1 or -1)
  end
  if args.beside then
    for y = belt_row, PLATFORM_FIRST - 1 do
      c:belt(belt_col, y, "s", level)
    end
    c:put("medium-electric-pole", link_col, belt_row + 4)
  else
    for y = belt_row, PLATFORM_LAST + 1, -1 do
      c:belt(belt_col, y, "n", level)
    end
    c:put("medium-electric-pole", link_col, belt_row - 4)
  end
  c:put("big-electric-pole", grid_col, args.beside and 10 or 2, { tag = "grid" })
  -- Where later lines' belts would come in is not for the radar or lamps.
  for _, strip in ipairs({
    { 7, -1, 0 }, { 8, -1, -1 }, { 8, -2 * LINE_PITCH + 1, -LINE_PITCH + 1 }, { 9, -LINE_PITCH + 1, 1 },
    { 9, LINE_PITCH - 1, 2 * LINE_PITCH - 1 }, { 10, 1, LINE_PITCH - 1 },
  }) do
    reserve(c, X(strip[1]), belt_row + strip[2], X(strip[1]), belt_row + strip[3])
  end

  -- A mine is L-shaped, and patches often lie side by side. Describing its footprint
  -- as a few rectangles rather than one bounding box lets neighbouring mines interlock.
  local west, east = math.min(track, grid_col), math.max(track + 4, belt_col + 1, grid_col + 2)
  local field_west, field_east = math.min(FIELD_X - 1, belt_col, link_col), math.max(last + 2, belt_col + 1)
  c.rects = {
    { x1 = west, y1 = TRACK_TOP, x2 = east, y2 = math.max(PLATFORM_LAST + 4, belt_row + 1) },
    { x1 = field_west, y1 = belt_row - 4, x2 = field_east, y2 = belt_row + 5 },
  }
  for i = 1, level - 1 do
    c.rects[#c.rects + 1] = { x1 = field_west, y1 = lines[i].row - 4, x2 = field_east, y2 = lines[i].row + 5 }
  end
  return finish(c, level > 1 and layouts.mine(def, args, level - 1) or nil)
end

-- Where a mine could put its next line of drills. `has_ore(x, y)` says whether a local
-- tile holds the mine's ore. Returns the candidates, most drills first, as lines for
-- args.lines with the number of drills added as `drills`. There are at most two lines
-- on each side of the first, and a line needs MIN_DRILLS drills to be worth having.
function layouts.next_mine_lines(args, has_ore)
  local belt_row = args.beside and BELT_ROW_BESIDE or BELT_ROW_BELOW
  local low, high = belt_row, belt_row
  for _, line in ipairs(args.lines or {}) do
    low, high = math.min(low, line.row), math.max(high, line.row)
  end
  local function enough_ore(left, top)
    local found = 0
    for x = left - 1, left + 3 do
      for y = top - 1, top + 3 do
        if has_ore(x, y) then
          found = found + 1
        end
      end
    end
    return found >= MIN_ORE_UNDER_DRILL
  end
  local candidates = {}
  for _, row in ipairs({ low - LINE_PITCH, high + LINE_PITCH }) do
    if math.abs(row - belt_row) <= 2 * LINE_PITCH then
      local line = { row = row, north = {}, south = {}, drills = 0 }
      for i = 0, args.count - 1 do
        line.north[i + 1] = enough_ore(FIELD_X + 3 * i, row - 3)
        line.south[i + 1] = enough_ore(FIELD_X + 3 * i, row + 1)
        line.drills = line.drills + (line.north[i + 1] and 1 or 0) + (line.south[i + 1] and 1 or 0)
      end
      if line.drills >= MIN_DRILLS then
        candidates[#candidates + 1] = line
      end
    end
  end
  table.sort(candidates, function(a, b)
    return a.drills > b.drills
  end)
  return candidates
end

-- Decide where a mine could go on an ore patch. `tiles` is a list of { x, y } world
-- tiles holding the patch's ore. The belt goes along a nine-row band of the patch, the
-- drill columns over the richest stretch of that band, and a drill is only placed where
-- enough ore lies under it. Returns plans, { origin = { x, y }, args = ... } for
-- layouts.mine, best first: for the band with the most ore and up to two more bands
-- that do not overlap it, each with the field beside the platform and south of it, in
-- case the best spot is taken. The list is empty if the patch is too small to be worth
-- a mine.
function layouts.plan_mine(tiles)
  local rows, ore = {}, {}
  local y_min, y_max = math.huge, -math.huge
  for _, t in ipairs(tiles) do
    rows[t[2]] = (rows[t[2]] or 0) + 1
    ore[t[1] * 65536 + t[2]] = true
    y_min, y_max = math.min(y_min, t[2]), math.max(y_max, t[2])
  end
  local bands = {}
  for y = y_min, y_max do
    local sum = 0
    for d = -4, 4 do
      sum = sum + (rows[y + d] or 0)
    end
    bands[#bands + 1] = { y = y, ore = sum }
  end
  table.sort(bands, function(a, b)
    return a.ore > b.ore or (a.ore == b.ore and a.y < b.y)
  end)

  local function plan_band(belt_y, beside)
    local belt_row = beside and BELT_ROW_BESIDE or BELT_ROW_BELOW
    local columns = {}
    local x_min, x_max = math.huge, -math.huge
    for _, t in ipairs(tiles) do
      if math.abs(t[2] - belt_y) <= 4 then
        columns[t[1]] = (columns[t[1]] or 0) + 1
      end
    end
    for x, count in pairs(columns) do
      if count >= 3 then
        x_min, x_max = math.min(x_min, x), math.max(x_max, x)
      end
    end
    local count = math.min(MAX_PAIRS, math.floor((x_max - x_min + 1) / 3))
    if count < MIN_DRILLS / 2 then
      return nil
    end
    local field_x, best = nil, -1
    for x = x_min, x_max - 3 * count + 1 do
      local sum = 0
      for i = x, x + 3 * count - 1 do
        sum = sum + (columns[i] or 0)
      end
      if sum > best then
        field_x, best = x, sum
      end
    end

    -- Rails sit on a 2-tile grid, so the origin must be even.
    local ox = 2 * math.floor((field_x - FIELD_X) / 2)
    local oy = 2 * math.floor((belt_y - belt_row) / 2)
    local function enough_ore(left, top)
      local found = 0
      for x = ox + left - 1, ox + left + 3 do
        for y = oy + top - 1, oy + top + 3 do
          if ore[x * 65536 + y] then
            found = found + 1
          end
        end
      end
      return found >= MIN_ORE_UNDER_DRILL
    end
    local args = { count = count, beside = beside, north = {}, south = {} }
    local drills = 0
    for i = 0, count - 1 do
      args.north[i + 1] = enough_ore(FIELD_X + 3 * i, belt_row - 3)
      args.south[i + 1] = enough_ore(FIELD_X + 3 * i, belt_row + 1)
      drills = drills + (args.north[i + 1] and 1 or 0) + (args.south[i + 1] and 1 or 0)
    end
    if drills < MIN_DRILLS then
      return nil
    end
    return { origin = { x = ox, y = oy }, args = args }
  end

  local plans, used = {}, {}
  for _, band in ipairs(bands) do
    local apart = true
    for _, y in ipairs(used) do
      if math.abs(band.y - y) < 9 then
        apart = false
      end
    end
    if apart and #used < 3 then
      used[#used + 1] = band.y
      plans[#plans + 1] = plan_band(band.y, true)
      plans[#plans + 1] = plan_band(band.y, false)
    end
  end
  return plans
end


-- The starting base. Iron plates come in by train; four furnaces make steel, one
-- assembler makes iron sticks, a drill on a small stone patch supplies stone, and one
-- assembler turns the three into rails that collect in a chest.
--
-- It is the one site with power of its own: a small solar field north of the machines,
-- enough to make the first rails by daylight before any power line exists.
function layouts.home(def)
  local c = Canvas.new()
  c.platforms = {}
  local feeds, tracks = {}, {}
  local tx = add_input_platform(c, 0, { item = def.platforms[1].item, snug = true }, feeds, tracks)
  -- The machines stand south of the platform, along the belt, so the belt runs low.
  local rows = { near = 29, feeds = { 30 } }
  local yq = rows.near
  local X0 = tx + 2

  join_feeds(c, feeds, tracks, tx, 1, rows)
  for x = tx + 1, X0 + 14 do
    c:belt(x, yq, "e")
  end

  for i = 0, 3 do
    local x = X0 + 3 * i
    c:put("electric-furnace", x, yq - 4, { tag = "machine" })
    c:put("fast-inserter", x + 1, yq - 1, { dir = "s" })
    c:put("fast-inserter", x + 1, yq - 5, { dir = "s" })
  end
  for x = X0, X0 + 17 do
    c:belt(x, yq - 6, "e")
  end

  c:put("assembling-machine-2", X0 + 12, yq - 4, { recipe = "iron-stick", tag = "machine" })
  c:put("fast-inserter", X0 + 13, yq - 1, { dir = "s" })
  c:put("assembling-machine-2", X0 + 16, yq - 4, { recipe = "rail", tag = "machine" })
  c:put("fast-inserter", X0 + 15, yq - 3, { dir = "w" })
  c:put("fast-inserter", X0 + 17, yq - 5, { dir = "n" })

  c:put("electric-mining-drill", X0 + 21, yq - 4, { dir = "w", tag = "machine" })
  c:put(CHEST, X0 + 20, yq - 3)
  c:put("fast-inserter", X0 + 19, yq - 3, { dir = "e" })
  c:ore("stone", X0 + 20, yq - 5, X0 + 24, yq - 1, 1000000)

  c:put("fast-inserter", X0 + 17, yq - 1, { dir = "n" })
  c:put(CHEST, X0 + 17, yq, { tag = "depot" })
  c:put("steel-chest", X0 + 20, yq + 2, { tag = "kit" })

  for _, pole in ipairs({ { -1, -5 }, { 2, -1 }, { 8, -1 }, { 15, -1 }, { 2, -5 }, { 8, -5 }, { 18, -5 } }) do
    c:put("medium-electric-pole", X0 + pole[1], yq + pole[2])
  end
  c:put("big-electric-pole", tx, 2, { tag = "grid" })

  -- A small solar field: 16 panels, a substation and four accumulators. At noon it runs
  -- the radar and makes about half of what the rail factory can draw, so the base limps
  -- along by day and stops at night until the player brings it real power.
  local sx, bottom = X0 + 4, yq - 8 -- the field's last row
  for row = 0, 3 do
    for _, x in ipairs({ 0, 3, 8, 11 }) do
      c:put("solar-panel", sx + x, bottom - 2 - 3 * row)
    end
  end
  c:put("substation", sx + 6, bottom - 1)
  for _, y in ipairs({ 3, 5, 7, 9 }) do
    c:put("accumulator", sx + 6, bottom - y)
  end
  return finish(c)
end

-- Where a new player should appear, relative to the home base's origin: open ground
-- just south of the rail depot and the starter chest.
layouts.HOME_SPAWN = { x = 24, y = 34 }

local cache = {}


-- Returns { canvas, bbox, def } for a site type whose layout is always the same, at
-- `level` (1 by default) and turned clockwise by `quarters` quarter turns (none by
-- default). These depend only on prototypes, so they are built once per game session and
-- never stored in the save. Mines are different every time; use layouts.mine for those.
function layouts.get(id, quarters, level)
  quarters = quarters or 0
  level = level or 1
  local key = id .. "/" .. quarters .. "/" .. level
  local entry = cache[key]
  if not entry then
    local def = catalog.get(id)
    local canvas
    if quarters > 0 then
      canvas = layouts.get(id, 0, level).canvas:rotated(quarters)
    elseif def.kind == "home" then
      canvas = layouts.home(def)
    elseif def.kind == "power" then
      canvas = layouts.power(def)
    elseif def.kind == "chemical" then
      canvas = layouts.chemical(def, level)
    elseif def.kind == "lab" then
      canvas = layouts.labs(def, level)
    elseif def.modules then
      canvas = layouts.circuits(def, level)
    else
      canvas = layouts.process(def, level)
    end
    entry = { canvas = canvas, bbox = canvas:bbox(), def = def }
    cache[key] = entry
  end
  return entry
end

-- Whether a kind of site has levels above the first.
function layouts.expands(kind)
  return kind == "process" or kind == "lab" or kind == "chemical" or kind == "mine"
end

return layouts
