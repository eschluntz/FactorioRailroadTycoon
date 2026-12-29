-- Money: every delivery pays, and the pay buys railway equipment.
--
-- Whatever a train unloads at a site that takes it is paid for, at what the goods are
-- worth in raw materials: a dollar for a piece of ore or coal, five for a steel plate,
-- and so on up the chain. The balance is shared by the whole team and shown on a button
-- at the top of the screen. The button opens a shop that sells rails, trains, signals
-- and basics such as belts and inserters at a markup, delivered straight to the buyer's inventory wherever they
-- are standing.
--
-- Locomotives can also be fuelled from the balance. The shop has a menu for which fuel
-- to use; a locomotive whose own fuel slot is empty is then kept burning that fuel, and
-- what it burns is billed at the shop's price. A locomotive the player has put fuel in
-- burns that first and costs nothing.
--
-- The balance also pays for upgrading sites; see scripts/upgrade.lua.
--
-- Earnings and spending both appear in the production statistics, under the coin.
--
-- Nothing else about the game changes. Everything the shop sells can still be made the
-- normal way, and the shop only sells what the team has already learned to make.

local catalog = require("scripts.catalog")
local mod_gui = require("mod-gui")
local util = require("util")

local money = {}

-- What the raw materials are worth, in dollars. Everything else is worth what goes
-- into it, by its vanilla recipe.
local RAW = {
  ["iron-ore"] = 1,
  ["copper-ore"] = 1,
  ["coal"] = 1,
  ["stone"] = 1,
  ["wood"] = 1,
  ["water"] = 0,
  ["steam"] = 0,
  ["crude-oil"] = 0.05, -- a full tanker train is worth 5,000
  ["petroleum-gas"] = 0.12,
  ["light-oil"] = 0.12,
  ["heavy-oil"] = 0.12,
  ["solid-fuel"] = 2.4, -- 20 petroleum gas; it has three recipes and none is named after it
  ["uranium-ore"] = 1,
  ["uranium-238"] = 1,
  ["uranium-235"] = 1400, -- about one comes out of every 1,400 ore
}

-- The fuels a locomotive can be kept running on, cheapest first, and the recipes that
-- show the team has learned to make each. Coal needs no research.
local FUELS = { "coal", "solid-fuel", "rocket-fuel", "nuclear-fuel" }
local FUEL_RECIPES = {
  ["solid-fuel"] = { "solid-fuel-from-petroleum-gas", "solid-fuel-from-light-oil", "solid-fuel-from-heavy-oil" },
  ["rocket-fuel"] = { "rocket-fuel" },
  ["nuclear-fuel"] = { "nuclear-fuel" },
}
local IS_FUEL = {}
for _, name in ipairs(FUELS) do
  IS_FUEL[name] = true
end
-- A locomotive still burning something else is switched over once it has less than this
-- many joules of it left: under two seconds at full power.
local SWITCH_BELOW = 1000000

-- The shop charges this many times what an item is worth.
local MARKUP = 10
local SHOP = {
  { "railway", { "rail", "rail-signal", "rail-chain-signal", "train-stop", "locomotive", "cargo-wagon", "fluid-wagon" } },
  { "basics", {
    "transport-belt", "underground-belt", "splitter", "inserter", "long-handed-inserter", "fast-inserter",
    "small-electric-pole", "medium-electric-pole", "big-electric-pole", "pipe", "pipe-to-ground", "iron-chest",
    "repair-pack", "coal",
  } },
}
local ON_SALE = {}
for _, group in ipairs(SHOP) do
  for _, name in ipairs(group[2]) do
    ON_SALE[name] = true
  end
end
local LOTS = { 1, 10, 100 }

local BUTTON, SHOP_FRAME = "railway_tycoon_money", "railway_tycoon_shop"
local POLL = 60 -- ticks between looks at what the stopped trains have unloaded
local SITE_MARGIN = 10 -- a train this many tiles outside a site still counts as at it
local GREEN = { r = 0.5, g = 1, b = 0.5 }

local values = {}

-- What one of an item, or one unit of a fluid, is worth.
function money.value(name)
  local value = RAW[name] or values[name]
  if value then
    return value
  end
  values[name] = 0 -- so that a recipe loop ends
  value = 1 -- for something with no recipe
  local recipe = prototypes.recipe[name]
  if recipe then
    local made = 1
    for _, product in pairs(recipe.products) do
      if product.name == name then
        made = (product.amount or (product.amount_min + product.amount_max) / 2) * (product.probability or 1)
      end
    end
    local cost = 0
    for _, ingredient in pairs(recipe.ingredients) do
      cost = cost + money.value(ingredient.name) * ingredient.amount
    end
    value = cost / made
  end
  values[name] = value
  return value
end

-- What the shop charges for one, rounded to two figures.
function money.price(name)
  local price = money.value(name) * MARKUP
  local digits = 10 ^ math.max(0, math.floor(math.log(price, 10)) - 1)
  return math.max(1, math.floor(price / digits + 0.5) * digits)
end

-- The shop sells what the team could make for itself: anything whose recipe is unlocked.
local function for_sale(force, name)
  local recipe = force.recipes[name]
  return ON_SALE[name] and prototypes.item[name] ~= nil and (recipe == nil or recipe.enabled)
end

local function dollars(amount)
  return "$" .. util.format_number(math.floor(amount))
end

money.dollars = dollars

function money.init()
  storage.money = storage.money or { balance = 0, earned = 0, trains = {}, shown = -1 }
  local book = storage.money
  if book.fuel == nil then
    book.fuel = "coal" -- false once the team turns automatic fuel off
  end
  book.fuel_bill = book.fuel_bill or 0
  for _, player in pairs(game.players) do
    money.add_button(player)
  end
end

-- Plain numbers for the remote interface.
function money.report()
  local book = storage.money
  return { balance = book.balance, earned = book.earned, fuel = book.fuel, fuel_bill = book.fuel_bill }
end

-- The name of the site a spot counts as belonging to, for the remote interface.
function money.site_name(surface, position)
  local site = money.site_at(surface, position)
  return site and site.name or nil
end

-- Delivering -----------------------------------------------------------------

local accepted = {}

-- The items and fluids a kind of site takes in at its platforms.
local function accepted_by(type)
  local set = accepted[type]
  if not set then
    set = {}
    for _, platform in ipairs(catalog.get(type).platforms or {}) do
      if platform.item then
        set[platform.item] = true
      end
      for _, item in ipairs(platform.accepts or {}) do
        set[item] = true
      end
    end
    accepted[type] = set
  end
  return set
end

-- The site a spot belongs to: the one it is inside, or failing that the nearest one
-- within SITE_MARGIN tiles, so that a station moved a little way out of a site still
-- counts as that site's.
local function site_at(surface, position)
  local nearest, nearest_distance = nil, SITE_MARGIN
  for _, site in ipairs(storage.sites or {}) do
    if site.surface == surface.index then
      for _, r in ipairs(site.rects or { site.area }) do
        local distance = math.max(r[1][1] - position.x, position.x - r[2][1], r[1][2] - position.y, position.y - r[2][2], 0)
        if distance == 0 then
          return site
        elseif distance <= nearest_distance then
          nearest, nearest_distance = site, distance
        end
      end
    end
  end
  return nearest
end

money.site_at = site_at

-- The site a train is standing at. Any carriage in or near a site counts, so a train
-- longer than the platform is still at the site.
local function site_of(train)
  local found
  for _, carriage in pairs(train.carriages) do
    found = found or site_at(carriage.surface, carriage.position)
  end
  return found
end

-- Money shows up under the coin in the production statistics, as rates over time:
-- what is earned as coins produced, and what is spent (on fuel, in the shop and on
-- upgrades) as coins consumed.
local function record(amount)
  game.forces.player.get_item_production_statistics(game.surfaces[storage.surface]).on_flow("coin", amount)
end

local function credit(amount, stock)
  local book = storage.money
  book.balance = book.balance + amount
  book.earned = book.earned + amount
  record(amount)
  for _, player in pairs(stock.force.connected_players) do
    if player.surface == stock.surface then
      player.create_local_flying_text({ text = "+" .. dollars(amount), position = stock.position, color = GREEN })
    end
  end
end

-- Note what a train is carrying, and pay for whatever has left it since the last look
-- if it is standing at a site that takes those goods.
--
-- Goods put back on a train while it stands at a site are remembered against that train
-- and site, and that many must come off again before anything more is paid. So moving a
-- stack out of a wagon and back in pays once, however often it is done.
local function settle(train)
  local book = storage.money
  local items = {}
  for _, stack in pairs(train.get_contents()) do
    items[stack.name] = (items[stack.name] or 0) + stack.count
  end
  local before = book.trains[train.id]
  local now = { items = items, fluids = train.get_fluid_contents(), back = before and before.back or nil }
  book.trains[train.id] = now
  local stock = train.front_stock
  if not stock or train.speed ~= 0 then
    return
  end
  -- Which site the train is standing at is looked up once per place it stops.
  local position = stock.position
  if before and before.x == position.x and before.y == position.y then
    now.site = before.site
  else
    local found = site_of(train)
    now.site = found and found.id or false
  end
  now.x, now.y = position.x, position.y
  local site = now.site and storage.sites[now.site]
  if not (before and site) then
    return
  end
  -- Only a train that was already here at the last look can have been loaded here.
  local was_here = before.site == now.site
  local returned = now.back and now.back[site.id]
  local pay = 0
  for _, kind in ipairs({ "items", "fluids" }) do
    for name in pairs(accepted_by(site.type)) do
      local gone = (before[kind][name] or 0) - (now[kind][name] or 0)
      if gone < 0 and was_here then
        if not returned then
          returned = {}
          now.back = now.back or {}
          now.back[site.id] = returned
        end
        returned[name] = (returned[name] or 0) - gone
      elseif gone > 0 then
        local owed = returned and returned[name] or 0
        if owed > 0 then
          returned[name] = owed > gone and owed - gone or nil
        end
        pay = pay + math.max(0, gone - owed) * money.value(name)
      end
    end
  end
  if pay > 0 then
    credit(pay, stock)
  end
end

-- Fuel -----------------------------------------------------------------------

local function fuel_unlocked(force, name)
  local recipes = FUEL_RECIPES[name]
  if not recipes then
    return true
  end
  for _, recipe_name in ipairs(recipes) do
    local recipe = force.recipes[recipe_name]
    if recipe and recipe.enabled then
      return true
    end
  end
  return false
end

-- Choose the fuel locomotives are kept running on, or false to fuel them all by hand.
-- Returns false if the team has not learned to make that fuel.
function money.set_fuel(force, name)
  if name and not (IS_FUEL[name] and prototypes.item[name] and fuel_unlocked(force, name)) then
    return false
  end
  storage.money.fuel = name or false
  money.refresh()
  return true
end

-- Whether a burner takes this kind of fuel.
local function burns(burner, item)
  for _, category in pairs(item.fuel_categories) do
    if burner.fuel_categories[category] then
      return true
    end
  end
  return false
end

-- Keep every locomotive with an empty fuel slot burning the chosen fuel, and bill for
-- the energy put in. The fuel goes straight into the burner as energy, never into the
-- fuel slot as items, so there is nothing for an inserter or a player to take out.
-- A locomotive with fuel in its slot is left alone: it burns its own and costs nothing.
local function fuel_trains()
  local book = storage.money
  local choice = book.fuel
  local item = choice and prototypes.item[choice]
  if not item or book.balance <= 0 then
    return
  end
  local full, price = item.fuel_value, money.price(choice)
  local bill = 0
  for _, train in pairs(game.train_manager.get_trains({})) do
    for _, movers in pairs(train.locomotives) do
      for _, locomotive in pairs(movers) do
        local burner = locomotive.burner
        if burner and burns(burner, item) and burner.inventory.is_empty() then
          local burning = burner.currently_burning
          local left = burning and burner.remaining_burning_fuel or 0
          local same = burning and burning.name.name == choice
          -- Something else is let burn down first, so none of it is wasted.
          if same or left < SWITCH_BELOW then
            local cost = (same and (full - left) or full) / full * price
            if cost > 0 and bill + cost <= book.balance then
              burner.currently_burning = choice
              burner.remaining_burning_fuel = full
              bill = bill + cost
            end
          end
        end
      end
    end
  end
  book.balance = book.balance - bill
  book.fuel_bill = book.fuel_bill + bill
  if bill > 0 then
    record(-bill)
  end
end

-- A train arriving or leaving is looked at there and then, so that what it is paid for
-- is exactly what it unloaded between the two.
function money.on_train_changed_state(event)
  if storage.active and storage.money and event.train.valid then
    settle(event.train)
  end
end

function money.on_poll(event)
  local book = storage.active and storage.money
  if not book then
    return
  end
  for _, train in pairs(game.train_manager.get_trains({ is_moving = false })) do
    settle(train)
  end
  fuel_trains()
  -- Forget trains that no longer exist, now and then.
  if event.tick % (60 * POLL) == 0 then
    for id in pairs(book.trains) do
      if not game.train_manager.get_train_by_id(id) then
        book.trains[id] = nil
      end
    end
  end
  if math.floor(book.balance) ~= book.shown then
    money.refresh()
  end
end

-- Buying ---------------------------------------------------------------------

-- Buy `count` of an item for a player. Returns how many they got, and if that is none,
-- a localised reason.
function money.buy(player, name, count)
  local book = storage.money
  if not for_sale(player.force, name) then
    return 0, { "railway-tycoon.shop-not-for-sale" }
  end
  local price = money.price(name)
  if book.balance < price * count then
    return 0, { "railway-tycoon.shop-cannot-afford", dollars(price * count) }
  end
  local got = player.insert({ name = name, count = count })
  if got == 0 then
    return 0, { "railway-tycoon.shop-no-room" }
  end
  book.balance = book.balance - price * got
  record(-price * got)
  money.refresh()
  return got
end

-- Pay for something other than shop goods. Returns false if the balance does not cover it.
function money.spend(amount)
  local book = storage.money
  if book.balance < amount then
    return false
  end
  book.balance = book.balance - amount
  record(-amount)
  money.refresh()
  return true
end

-- The screen --------------------------------------------------------------------

function money.add_button(player)
  local flow = mod_gui.get_button_flow(player)
  if not flow[BUTTON] then
    flow.add({
      type = "button",
      name = BUTTON,
      style = mod_gui.button_style,
      caption = dollars(storage.money and storage.money.balance or 0),
      tooltip = { "railway-tycoon.money-tooltip" },
    })
  end
end

-- Show the current balance to everyone.
function money.refresh()
  local book = storage.money
  book.shown = math.floor(book.balance)
  for _, player in pairs(game.players) do
    local button = mod_gui.get_button_flow(player)[BUTTON]
    if button then
      button.caption = dollars(book.balance)
    end
    local frame = player.gui.screen[SHOP_FRAME]
    if frame then
      frame["balance"].caption = { "railway-tycoon.shop-balance", dollars(book.balance) }
      for _, option in pairs(frame["fuel"]["options"].children) do
        option.state = option.tags.railway_tycoon_fuel == (book.fuel or "off")
      end
      frame["fuel"]["bill"].caption = { "railway-tycoon.shop-fuel-bill", dollars(book.fuel_bill) }
    end
  end
end

function money.close_shop(player)
  local frame = player.gui.screen[SHOP_FRAME]
  if frame then
    frame.destroy()
  end
end

function money.open_shop(player)
  money.close_shop(player)
  local frame = player.gui.screen.add({ type = "frame", name = SHOP_FRAME, direction = "vertical", caption = { "railway-tycoon.shop-title" } })
  frame.auto_center = true
  frame.add({ type = "label", name = "balance", caption = { "railway-tycoon.shop-balance", dollars(storage.money.balance) }, style = "caption_label" })
  local about = frame.add({ type = "label", caption = { "railway-tycoon.shop-about" } })
  about.style.single_line = false
  about.style.maximal_width = 420

  -- Train fuel: one choice for the whole team. Fuels not yet researched are greyed out.
  local book = storage.money
  local fuel = frame.add({ type = "flow", name = "fuel", direction = "vertical" })
  fuel.add({ type = "label", caption = { "railway-tycoon.shop-fuel" }, style = "caption_label" })
  local fuel_about = fuel.add({ type = "label", caption = { "railway-tycoon.shop-fuel-about" } })
  fuel_about.style.single_line = false
  fuel_about.style.maximal_width = 420
  local options = fuel.add({ type = "flow", name = "options", direction = "vertical" })
  options.add({
    type = "radiobutton",
    caption = { "railway-tycoon.shop-fuel-off" },
    state = not book.fuel,
    tags = { railway_tycoon_fuel = "off" },
  })
  for _, name in ipairs(FUELS) do
    local item = prototypes.item[name]
    if item then
      local unlocked = fuel_unlocked(player.force, name)
      local caption = { "railway-tycoon.shop-fuel-option", item.localised_name, dollars(money.price(name)) }
      if item.fuel_acceleration_multiplier > 1 then
        caption = { "railway-tycoon.shop-fuel-option-fast", item.localised_name, dollars(money.price(name)),
          ("%.1f"):format(item.fuel_acceleration_multiplier) }
      end
      options.add({
        type = "radiobutton",
        caption = caption,
        state = book.fuel == name,
        enabled = unlocked,
        tooltip = not unlocked and { "railway-tycoon.shop-fuel-locked" } or nil,
        tags = { railway_tycoon_fuel = name },
      })
    end
  end
  fuel.add({ type = "label", name = "bill", caption = { "railway-tycoon.shop-fuel-bill", dollars(book.fuel_bill) } })
  fuel.style.bottom_margin = 8

  local pane = frame.add({ type = "scroll-pane", horizontal_scroll_policy = "never" })
  pane.style.maximal_height = 400
  for _, group in ipairs(SHOP) do
    pane.add({ type = "label", caption = { "railway-tycoon.shop-group-" .. group[1] }, style = "caption_label" })
    local list = pane.add({ type = "table", column_count = 3 + #LOTS })
    list.style.horizontal_spacing = 8
    list.style.bottom_margin = 8
    for _, name in ipairs(group[2]) do
      if for_sale(player.force, name) then
        list.add({ type = "sprite", sprite = "item/" .. name })
        list.add({ type = "label", caption = prototypes.item[name].localised_name }).style.minimal_width = 150
        list.add({ type = "label", caption = dollars(money.price(name)) }).style.minimal_width = 52
        for _, lot in ipairs(LOTS) do
          list.add({
            type = "button",
            caption = { "railway-tycoon.shop-buy", lot },
            tooltip = dollars(money.price(name) * lot),
            tags = { railway_tycoon_buy = name, count = lot },
          }).style.minimal_width = 56
        end
      end
    end
  end
  frame.add({ type = "button", name = "railway_tycoon_close", caption = { "gui.close" } })
  player.opened = frame
end

function money.on_gui_click(event)
  local element = event.element
  if not (storage.active and storage.money and element and element.valid) then
    return
  end
  local player = game.get_player(event.player_index)
  if element.name == BUTTON then
    if player.gui.screen[SHOP_FRAME] then
      money.close_shop(player)
    else
      money.open_shop(player)
    end
  elseif element.name == "railway_tycoon_close" then
    money.close_shop(player)
  elseif element.tags and element.tags.railway_tycoon_buy then
    local got, problem = money.buy(player, element.tags.railway_tycoon_buy, element.tags.count)
    if got == 0 then
      player.create_local_flying_text({ text = problem, create_at_cursor = true })
    end
  end
end

function money.on_gui_checked_state_changed(event)
  local element = event.element
  if storage.active and storage.money and element and element.valid and element.tags and element.tags.railway_tycoon_fuel then
    local choice = element.tags.railway_tycoon_fuel
    money.set_fuel(game.get_player(event.player_index).force, choice ~= "off" and choice or false)
    money.refresh() -- puts the buttons right whether or not the choice was allowed
  end
end

function money.on_gui_closed(event)
  if event.element and event.element.valid and event.element.name == SHOP_FRAME then
    event.element.destroy()
  end
end

return money
