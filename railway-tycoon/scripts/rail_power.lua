-- Rails carry power.
--
-- An invisible electric pole is kept under every piece of rail, and this script wires
-- them together by hand:
--
--   * a rail's pole is wired to the pole of every rail it runs into, so the electric
--     network follows the track exactly: two sites share power when a train could drive
--     from one to the other, and taking up a rail cuts the line;
--   * a rail inside a site is wired to that site's own grid;
--   * a rail is wired to the nearest ordinary power pole standing within a few tiles of
--     it, so a pole put down beside a track draws from the track.
--
-- A site nobody has laid track to stays off the grid and draws nothing.
--
-- None of this is left to the game's automatic wiring. That gives each pole five wires
-- at most, and a station's poles use theirs up on each other, so a rail laid up to a
-- station could find nothing to attach to. The hidden pole has no wire reach at all, so
-- the game never wires it itself; wires made by script are not held to reach or count.

local rail_power = {}

rail_power.POLE = "railway-tycoon-rail-pole"

-- How near a track an ordinary power pole must stand to draw from it, centre to centre.
local TIE_REACH = 4

local RAIL_TYPES = {
  "straight-rail", "curved-rail-a", "curved-rail-b", "half-diagonal-rail",
  "legacy-straight-rail", "legacy-curved-rail", "rail-ramp",
  "elevated-straight-rail", "elevated-curved-rail-a", "elevated-curved-rail-b", "elevated-half-diagonal-rail",
}
local IS_RAIL = {}
for _, type in ipairs(RAIL_TYPES) do
  IS_RAIL[type] = true
end

local ENDS = { defines.rail_direction.front, defines.rail_direction.back }
local TURNS = {
  defines.rail_connection_direction.left,
  defines.rail_connection_direction.straight,
  defines.rail_connection_direction.right,
}

local function connector(pole)
  return pole.get_wire_connector(defines.wire_connector_id.pole_copper, true)
end

-- Wire two poles together, however far apart. Does nothing if they already are.
function rail_power.wire(a, b)
  if a ~= b then
    connector(a).connect_to(connector(b), false)
  end
end

local function pole_under(rail)
  return rail.surface.find_entity(rail_power.POLE, rail.position)
end

-- Rails that share a spot share a pole: two straight rails crossing at right angles.
local function rails_at(surface, position)
  return surface.find_entities_filtered({ type = RAIL_TYPES, position = position, radius = 0.1 })
end

local function wire_to_track(pole, rail, except)
  for _, rail_end in ipairs(ENDS) do
    for _, turn in ipairs(TURNS) do
      local next_rail = rail.get_connected_rail({ rail_direction = rail_end, rail_connection_direction = turn })
      if next_rail and next_rail ~= except then
        local other = pole_under(next_rail)
        if other then
          rail_power.wire(pole, other)
        end
      end
    end
  end
end

-- The grid pole of the site this spot lies in, if any.
local function site_grid(surface, position)
  for _, site in ipairs(storage.sites or {}) do
    local grid = site.grid
    if site.surface == surface.index and grid and grid.valid then
      for _, r in ipairs(site.rects or { site.area }) do
        if position.x >= r[1][1] and position.x <= r[2][1] and position.y >= r[1][2] and position.y <= r[2][2] then
          return grid
        end
      end
    end
  end
  return nil
end

-- The nearest pole within reach of a spot: a hidden rail pole, or an ordinary one.
local function nearest_pole(surface, position, force, hidden)
  local nearest, nearest_distance = nil, math.huge
  for _, pole in pairs(surface.find_entities_filtered({ type = "electric-pole", position = position, radius = TIE_REACH, force = force })) do
    if (pole.name == rail_power.POLE) == hidden then
      local dx, dy = pole.position.x - position.x, pole.position.y - position.y
      if dx * dx + dy * dy < nearest_distance then
        nearest, nearest_distance = pole, dx * dx + dy * dy
      end
    end
  end
  return nearest
end

-- Put a pole under a rail, unless a rail crossing it has already put one there, and
-- wire it up. `tie` = false leaves out the wire to the site or pole beside the track,
-- for a site that is still being built and will wire its own rails.
-- Returns the pole.
function rail_power.cover(rail, tie)
  local surface = rail.surface
  local pole = pole_under(rail)
  if not pole then
    pole = surface.create_entity({ name = rail_power.POLE, position = rail.position, force = rail.force, auto_connect = false })
    if not pole then
      return nil
    end
    pole.destructible = false
  end
  wire_to_track(pole, rail)
  if tie ~= false then
    local beside = site_grid(surface, rail.position) or nearest_pole(surface, rail.position, rail.force, false)
    if beside then
      rail_power.wire(pole, beside)
    end
  end
  return pole
end

-- An ordinary pole put down beside a track draws from it.
local function tie_pole(pole)
  local under_track = nearest_pole(pole.surface, pole.position, pole.force, true)
  if under_track then
    rail_power.wire(under_track, pole)
  end
end

function rail_power.on_built(event)
  local entity = event.entity or event.destination
  if not (storage.active and entity and entity.valid) then
    return
  end
  if IS_RAIL[entity.type] then
    rail_power.cover(entity)
  elseif entity.type == "electric-pole" and entity.name ~= rail_power.POLE then
    tie_pole(entity)
  end
end

function rail_power.on_removed(event)
  local entity = event.entity
  if not (storage.active and entity and entity.valid and IS_RAIL[entity.type]) then
    return
  end
  local pole = pole_under(entity)
  if not pole then
    return
  end
  -- Take the wires off first. A pole that is removed with its wires on has the game
  -- join its neighbours to each other, which would bridge the gap in the track.
  local beside = {}
  for _, wire in pairs(connector(pole).connections) do
    local owner = wire.target.owner
    if owner.valid and owner.type == "electric-pole" and owner.name ~= rail_power.POLE then
      beside[#beside + 1] = owner
    end
  end
  connector(pole).disconnect_all()

  local staying = {}
  for _, rail in pairs(rails_at(entity.surface, entity.position)) do
    if rail ~= entity then
      staying[#staying + 1] = rail
    end
  end
  if #staying == 0 then
    pole.destroy()
    -- A pole that drew from this rail may have another piece of track to draw from.
    for _, owner in ipairs(beside) do
      tie_pole(owner)
    end
  else
    -- A rail crossing this one keeps the pole, and only its own connections.
    for _, rail in ipairs(staying) do
      wire_to_track(pole, rail, entity)
    end
    for _, owner in ipairs(beside) do
      rail_power.wire(pole, owner)
    end
  end
end

-- Wire every rail on the map afresh. For a save made by an earlier version of the mod,
-- whose rails had no poles or had poles wired by the game.
function rail_power.rewire_all()
  for _, surface in pairs(game.surfaces) do
    for _, pole in pairs(surface.find_entities_filtered({ name = rail_power.POLE })) do
      connector(pole).disconnect_all()
      if #rails_at(surface, pole.position) == 0 then
        pole.destroy()
      end
    end
    for _, rail in pairs(surface.find_entities_filtered({ type = RAIL_TYPES })) do
      rail_power.cover(rail)
    end
  end
end

return rail_power
