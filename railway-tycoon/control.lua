local money = require("scripts.money")
local rail_power = require("scripts.rail_power")
local start = require("scripts.start")
local upgrade = require("scripts.upgrade")
local world = require("scripts.world")

script.on_init(function()
  -- Only take over brand-new games. Added to an existing save, the mod stays dormant
  -- so it never builds sites on top of a world that was not made for it.
  local surface = game.surfaces["nauvis"]
  storage.active = game.tick == 0 and surface ~= nil
  if not storage.active then
    return
  end

  if settings.global["railway-tycoon-remove-enemies"].value then
    start.remove_enemies(surface)
  end
  start.configure_freeplay()
  start.research(game.forces.player)
  local home = world.init(surface)
  money.init()
  if home.kit then
    start.fill_kit(home.kit)
  end
end)

script.on_event(defines.events.on_player_created, function(event)
  if storage.active then
    local player = game.get_player(event.player_index)
    start.equip(player)
    money.add_button(player)
  end
end)

-- A game saved by an earlier version of the mod has its rails wired afresh and is
-- given a bank balance. Its sites stay as they were built; they can still be upgraded.
script.on_configuration_changed(function()
  if storage.active then
    rail_power.rewire_all()
    money.init()
    upgrade.migrate()
  end
end)

script.on_event({
  defines.events.on_built_entity,
  defines.events.on_robot_built_entity,
  defines.events.script_raised_built,
  defines.events.script_raised_revive,
  defines.events.on_entity_cloned,
}, rail_power.on_built)
script.on_event({
  defines.events.on_player_mined_entity,
  defines.events.on_robot_mined_entity,
  defines.events.on_entity_died,
  defines.events.script_raised_destroy,
}, rail_power.on_removed)

script.on_event(defines.events.on_chunk_generated, world.on_chunk_generated)
script.on_event(defines.events.on_chunk_charted, world.on_chunk_charted)
script.on_nth_tick(60, function(event)
  world.on_sweep_tick(event)
  money.on_poll(event)
end)

script.on_event(defines.events.on_train_changed_state, money.on_train_changed_state)
script.on_event(defines.events.on_gui_click, function(event)
  money.on_gui_click(event)
  upgrade.on_gui_click(event)
end)
script.on_event(defines.events.on_gui_opened, upgrade.on_gui_opened)
script.on_event(defines.events.on_gui_closed, function(event)
  money.on_gui_closed(event)
  upgrade.on_gui_closed(event)
end)
script.on_event(defines.events.on_gui_checked_state_changed, money.on_gui_checked_state_changed)

remote.add_interface("railway-tycoon", {
  -- Plain data about every site built so far. Used by the test mod.
  sites = world.sites,
  -- What each map cell was dealt and what became of it.
  cells = world.cells,
  -- { balance, earned, fuel, fuel_bill }: dollars, and the fuel chosen for the trains.
  money = money.report,
  value = money.value,
  price = money.price,
  -- Buy for a player as the shop does. Returns how many they got.
  buy = function(player_index, item, count)
    return (money.buy(game.get_player(player_index), item, count))
  end,
  -- Choose the fuel locomotives are kept running on, or false for none. Returns whether it was allowed.
  set_fuel = function(name)
    return money.set_fuel(game.forces.player, name)
  end,
  -- Look at the stopped trains, and fuel the locomotives, now rather than at the next whole second.
  poll = function()
    money.on_poll({ tick = game.tick })
  end,
  -- The name of the site that a train standing at this spot would be delivering to.
  site_near = function(position)
    return money.site_name(game.surfaces[storage.surface], position)
  end,
  open_shop = function(player_index)
    money.open_shop(game.get_player(player_index))
  end,
  -- What a site's next level would be: { level, price, machines, possible, added,
  -- in_the_way, area }, or nil if it has none.
  upgrade_report = function(site_id)
    return upgrade.report(storage.sites[site_id])
  end,
  -- Buy a site its next level from the balance, for a player if one is given. Returns
  -- { level, failed } with the number of parts that could not be built, or false.
  upgrade = function(site_id, player_index)
    local level, failed = upgrade.buy(storage.sites[site_id], player_index and game.get_player(player_index) or nil)
    return level and { level = level, failed = failed } or false
  end,
  -- Show a player the panel they would see on opening a train stop at this site.
  site_panel = function(player_index, site_id)
    upgrade.show(game.get_player(player_index), storage.sites[site_id])
  end,
})
