<p align="center"><img src="Media/logo.png" width="128" alt="EmberSoul emblem: an ember-orange and soul-purple flame"></p>

# EmberSoul Coffers

An all-in-one gold addon for **WoW: Forever** (client 1.60.1, Interface 16001). It puts the Auction House in one themed window, adds prices to item tooltips, helps you sell with simple rules, and shows what your professions can make at a profit.

**Status: in development.** This covers the first two parts of the addon: setup, the theme and window, settings, prices, full scans, tooltips and the whole Auction House, then professions and crafting (recipes across your characters, what to make, a craft queue with Craft next, our profession window and a shopping list). The gold ledger, the mailbox helper, insights and the appearance page come in later updates.

It runs on its own, and it can be restyled by a UI addon through its public theme API (see **For UI authors** below).

## Features

### Setup in three steps
- A Welcome window on first login: pick a colour scheme (EmberSoul, your class colour, or your own two colours) and watch the window recolour as you choose. Use it on all your characters or just this one.
- Choose who runs the Auction House window: EmberSoul Coffers, the game's own window, or Daylight UI's Auction House module if you use it. If Daylight UI's profession window is on, the same step asks who runs the profession window.
- Confirm your market (region and realm type), so prices from different markets never mix. Nothing is recorded until setup is done.

### One window
- A movable window with a left navigation, a status bar, your gold, and the current market. It remembers its position and last page, closes with Escape, and fades in and out (motion can be turned down or off).
- Open it with `/coffers`, the AddOns menu on the minimap, or a key binding.
- **Settings** has its own page in the window (the gear in the title bar, right-click on the AddOns-menu entry, or `/coffers settings`): who runs the Auction House and profession windows, reading unread professions when you open Crafting, tooltip lines, alerts, colour scheme, fonts, window scale, motion and corners (Sharp, Soft or Round). Changes apply as you make them. The game's Options > AddOns list keeps a short entry with an **Open settings** button.

### Prices
- Prices are captured from every search, browse and full scan, whichever window you use.
- **Usual price** is the middle of the daily lowest prices over the last 14 days. **~Sells per day** is an estimate, shown only when there is enough data.
- **Full scan** reads the whole Auction House in one go, spread over several frames so the game doesn't stall. The title bar shows how old your prices are and when the next full scan is allowed.
- All searches go through one paced queue, so the addon never floods the Auction House.

### Tooltips
- Item tooltips show the usual price, the lowest price now, ~sells per day, how many you own (bags, bank and your other characters on the same market) and how old the price is. Hold Shift for stack prices.
- With professions saved, reagents also show **Used in: N of your recipes**.
- Each line can be turned off in Settings. No lines are added in combat.

### Auction House: Browse and buy
- Search with filters: Deals only, Usable by me, category and level range. Pick a preset range or type your own (for example 23–31).
- Sort by any column, including **Lvl**, the level needed to use the item.
- Clearing the search, or the X in the detail pane, empties the pane.
- The detail pane shows a 14-day price chart, the usual price, the lowest price now, ~sells per day and how many you own.
- **Buy now** buys the cheapest listing, one listing per press. Commodities ask for a quote first, then a second press confirms.
- Anything priced above 120% of the usual price needs one more press, so you never overpay by accident.
- Place bids on listings that take them.

### Auction House: Sell with rules
- Ready-made rules (Quick sale, Copper under, Match the market, Patient seller, Clear out) or your own: undercut by a percentage or a fixed amount, a price floor, what to do below the floor, and what to do when nobody else is selling.
- Every rule is described in a plain sentence, with an example.
- A **default rule** covers every item without a rule of its own, and each item type (weapons, armor, trade goods and so on) can have its own rule. An item uses its own rule first, then its type's, then the default. Change them in Settings or from the Sell page.
- Pick an item to see the auction house right now: the cheapest listings, your own marked, and where your price would land.
- A warning when a vendor would pay more than you'd get after the cut; posting it then takes a second press. Rules can use the vendor price as their floor.
- Items in your bags are grouped by rule, each with a status: ready to post, holding, check price or needs a price.
- Live deposit and an estimated 5% Auction House cut before you post.
- **Post next** posts one item per press, from a button or a key binding.

### Auction House: My auctions
- Active, sold and expired auctions, with undercut detection and a chat alert. New auctions show up as soon as you post them.
- **Cancel next undercut** shows the cost first; a paid cancel needs a second press.
- **Repost next expired** puts expired items from your bags back up at your last price, one per press.

### Professions: Recipes
- When you click into Crafting and one of this character's professions is new or out of date, Coffers reads it out of sight for a moment, so the recipe pages fill without you opening the profession, and says so on the page and in chat. One profession per click: press **Read my professions** for the next one. Out of combat with no other window open (not while the Auction House is open, since opening a profession would close it). Turn it off in Settings.
- Every character's recipes and skill levels are saved, so you can browse an alt's recipes from any character (read-only). Log in to an alt once to save its recipes.
- A Recipes page with profession tabs and skill bars, categories, search, and Can make / Skill-ups / Profitable / Favourites filters. Difficulty colours match the game's, and cooldowns count down.
- The detail pane shows each reagent (what you have and need), the reagent cost, what it sells for after the Auction House cut, and the profit per craft.
- **Create**, **Create all** and **Add to queue** with a count. With the profession closed, **Open <profession>** opens it.
- Enchants: **Put it on** your equipped item or an item from your bags. The game's own replace-enchant question still appears.

### Professions: What to make
- A profit table for the chosen crafter and profession: cost, sells for, profit each, margin and ~sold a day, sorted by profit times sales.
- Reagents are priced at the cheapest of the auction house, a vendor (prices are remembered when you visit one), or crafting it yourself.
- Missing reagents are counted across your bags, banks and alts, with **Add to shopping list** and **Buy missing**.

### Professions: our profession window
- Opening a profession shows a compact EmberSoul window in place of the game's, with the same list, detail and the queue bar. **Full window** moves it into the main window.
- One button switches back to the game's own profession window; switch again in Settings. Daylight UI's profession window is respected if it is on.

### Craft queue and Craft next
- Queue recipes across professions and characters. **Craft next** crafts the next item for this character with one press or a bound key, opens the right profession first if needed, and takes items off the queue as they are made.
- It never crafts by itself: after a run ends, the next item waits for your next press.

### Shopping list
- Everything the queue still needs, plus items you add by hand, with what you have and what it costs.
- At the auctioneer, the Browse page shows the list: **Search them all** looks every item up, and **Buy next** buys one listing per press with the usual price checks.

### Selling what you craft
- The **Crafter's margin** sell rule is available: its floor is your crafting cost plus a percentage.
- Items you craft are added to your cost of goods at their reagent cost.

### Safe by design
- Every buy, bid, post, cancel and craft happens on your own button press or key press, one action per press. Crafting buttons wait until combat ends.
- The game's Auction House and profession windows keep working whatever happens. If the addon hits an error, it hands the game's windows back, turns itself off for the session and prints one line in chat.
- It never reads combat data to make decisions and never touches protected frames in combat.

## Installing

1. Download or clone this repo into the Forever client's `Interface\AddOns` folder. The folder must be named `EmberSoul_Coffers`, exactly like the `.toc` file, or the game won't load it.
2. Log in, or `/reload` if you're already in game. The Welcome window opens on first login.

`README.md`, `CurseForge.md` and `.gitattributes` aren't part of the addon. The game ignores them, and they're left out of the CurseForge download.

## Slash commands

`/coffers` (or `/cof`) on its own opens or closes the window.

| Command | What it does |
|---|---|
| `/coffers help` | Lists the commands |
| `/coffers ah` | Opens the Auction House pages |
| `/coffers craft` | Opens the crafting pages (What to make and Recipes) |
| `/coffers settings` | Opens the settings |
| `/coffers look` | Opens the Welcome window again to change your colour scheme, AH window (and profession window, if Daylight UI's is on) and market |
| `/coffers reset` | Puts the window back in the middle of the screen |
| `/coffers probe [section]` | Prints test information to paste into a bug report. Sections: core, data, theme, inventory, prices, scan, window, tooltip, ah, browse, shopping, rules, sell, auctions, recipes, prof, craft, craftui, compact, welcome, options |
| `/coffers probe fail` | Forces a test error, to check the addon turns itself off cleanly |

Key bindings (Game Menu > Options > Keybindings > EmberSoul Coffers): Open or close the window, Post next, Cancel next undercut, Repost next expired, Craft next.

## For UI authors: the theme API

EmberSoul Coffers draws everything from one table of theme tokens. Another addon can read those tokens and override them through the global `EmberSoulCoffersAPI`, without patching our files. The API is general: any UI addon can use it.

| Call | What it does |
|---|---|
| `EmberSoulCoffersAPI.version` | `1` |
| `EmberSoulCoffersAPI.Theme.Get()` | A copy of the current tokens, or `nil` if the addon is off |
| `EmberSoulCoffersAPI.Theme.SetOverride(source, tokens)` | Sets your overrides. Returns `ok, ignoredKeys`. A later call from the same `source` replaces your earlier table |
| `EmberSoulCoffersAPI.Theme.ClearOverride(source)` | Removes your overrides |
| `EmberSoulCoffersAPI.Prices.GetUsual(itemID)` | The usual price in copper, or `nil` (read-only) |
| `EmberSoulCoffersAPI.RegisterCallback(signal, fn)` | `fn(signal, ...)` for `"ThemeChanged"`, `"PricesUpdated"` (marketKey) and `"Disabled"` (reason) |
| `EmberSoulCoffersAPI.UnregisterCallback(signal, fn)` | Stops a callback |

Overrides apply after the player's own look, in the order sources first called. Unknown keys, or values of the wrong type, are ignored and returned in `ignoredKeys`. A callback that errors is removed and never turns EmberSoul Coffers off.

**Colour tokens** accept `"#RRGGBB"`, `{ r, g, b [, a] }` or `{ r = , g = , b = [, a = ] }` (0 to 1). The main ones:

| Token | Used for |
|---|---|
| `bg`, `panel`, `raised`, `row`, `rowHover`, `border` | Surfaces and edges |
| `text`, `textDim` | Text |
| `highlight`, `highlight2` | Selection and the navigation marker |
| `accentA`, `accentB` | The two stops of the window's top edge |
| `action`, `actionHi` | Primary buttons |
| `good`, `warn`, `bad` | Status colours |
| `gold`, `silver`, `copper` | Money |

`highlightHi`, `onHighlight` and `onAction` (text on coloured buttons) are worked out from the others unless you set them.

**Font tokens:**

| Token | Default |
|---|---|
| `fontHead` | `Interface\AddOns\EmberSoul_Coffers\Media\Fonts\Cinzel.ttf` (headings and the window title) |
| `fontBody` | `Interface\AddOns\EmberSoul_Coffers\Media\Fonts\Inter.ttf` (everything else) |
| `fontHeadFlags`, `fontBodyFlags` | `""` (for example `"OUTLINE"`) |
| `fontSize` | `13` (the body size; other text scales from it) |
| `fontShadow` | `true` |

If a font file fails to load, that text falls back to the game's font. Players can also pick the game's font for headings or text in Settings; that choice is saved with their look, and an override from your addon still wins over it.

**Corner tokens** (numbers, in UI units). Players pick Sharp, Soft or Round corners; the defaults below are for Soft (Round: 14, 12, 8, 6; Sharp: all 0). A radius never gets bigger than half the frame's height or width (a frame rounded on one side only, such as the status bar, may use its whole height), and the largest drawn is 16.

| Token | Default | Used for |
|---|---|---|
| `radiusWindow` | `10` | The main window |
| `radiusCard` | `8` | Cards and panels |
| `radiusControl` | `6` | Buttons, inputs, dropdowns, menus |
| `radiusSmall` | `4` | Tags and row highlights |
| `radiusPill` | `99` | Chips, tab switches and status pills: fully round (half their height). Set `0` for square ones |

Example: restyle EmberSoul Coffers from your UI addon.

```lua
local function StyleCoffers()
    local api = EmberSoulCoffersAPI
    if not api or api.version ~= 1 then return end
    api.Theme.SetOverride("MyUI", {
        highlight = "#3FA7D6",
        accentA = "#3FA7D6",
        accentB = { 0.2, 0.2, 0.3 },
        fontHead = "Interface\\AddOns\\MyUI\\Fonts\\MyHeading.ttf",
        fontBody = STANDARD_TEXT_FONT,
        fontBodyFlags = "OUTLINE",
        fontSize = 12,
    })
end

-- EmberSoul Coffers loads first if you list it in your .toc's ## OptionalDeps.
StyleCoffers()
```

Example: follow theme changes and turn your skin off when EmberSoul Coffers does.

```lua
EmberSoulCoffersAPI.RegisterCallback("ThemeChanged", function()
    local tokens = EmberSoulCoffersAPI.Theme.Get()
    if tokens then
        -- tokens.highlight.r, tokens.fontBody, tokens.fontSize, ...
    end
end)

EmberSoulCoffersAPI.RegisterCallback("Disabled", function(_, reason)
    -- EmberSoul Coffers turned itself off for this session.
end)
```

### Hosting our settings in your UI

The settings live on a Settings page in the EmberSoul Coffers window. A UI addon with its own options window can show the same settings panel there instead.

| Call | What it does |
|---|---|
| `EmberSoulCoffersAPI.Settings.BuildInto(parent)` | Builds the settings panel into `parent` (a plain frame of yours, not a protected one) and returns it, or `nil` if the addon is off. The panel fills the parent, uses two columns when there is room and one when there isn't, scrolls when it doesn't fit, and stays in step with the saved settings. Calling it again with the same parent returns the same panel |
| `EmberSoulCoffersAPI.Settings.SetOpener(fn)` | While set, our Settings button, right-clicking our AddOns-menu entry and `/coffers settings` call `fn()` instead of opening our window. Pass `nil` to give them back |
| `EmberSoulCoffersAPI.Settings.HideBlizzardEntry(true)` | Leaves our entry out of the game's Options > AddOns list. Call it before `PLAYER_LOGIN` (at your file load or `ADDON_LOADED`): once the entry is added it stays until `/reload`. Nothing is saved, so call it every session. Returns `true` if it applies this session |

If your opener fails, EmberSoul Coffers prints one line and opens its own window instead. Changes made in a hosted panel save at once, exactly as in our window.

```lua
-- In your options window's code. List EmberSoul_Coffers in ## OptionalDeps.
local api = EmberSoulCoffersAPI
if api and api.Settings then
    api.Settings.HideBlizzardEntry(true)
    local page = CreateFrame("Frame", nil, MyOptionsWindow)
    page:SetAllPoints(MyOptionsWindow.Content)
    api.Settings.BuildInto(page)
    api.Settings.SetOpener(function()
        MyOptionsWindow:Show()
        MyOptionsWindow:SelectPage(page)
    end)
end
```

## Files

| File | What it does |
|---|---|
| `EmberSoul_Coffers.toc` | Addon metadata and load order |
| `Bindings.xml` | The key bindings |
| `Core.lua` | Chat output, events and signals, the safety switch, slash commands, the probe and the public API |
| `Data.lua` | Saved settings, defaults, migrations, market and character keys, pruning |
| `Theme.lua` | The EmberSoul colours, the three colour schemes, font and motion tokens, theme overrides |
| `Inventory.lua` | Bag and bank counts for every character |
| `Prices.lua` | Price capture, usual price, ~sells per day, price history, cost of what you bought or crafted |
| `Scan.lua` | Full scan and the paced search queue |
| `Tooltip.lua` | Price lines and the "Used in" line on item tooltips |
| `UI/Widgets.lua` | Buttons, inputs, lists and other building blocks |
| `UI/Charts.lua` | Line and bar charts |
| `UI/Window.lua` | The main window: title bar, navigation, pages and status bar |
| `AH/Takeover.lua` | Who runs the Auction House window, and the scan bar beside the game's window |
| `AH/Browse.lua` | Browse and buy, and the shopping list panel |
| `AH/Shopping.lua` | The shopping list: what the queue needs plus what you added, its popover, sidebar card, Search them all and Buy next |
| `AH/Rules.lua` | Sell rules: the price engine and the plain-words text, including Crafter's margin |
| `AH/Sell.lua` | The Sell page and Post next |
| `AH/MyAuctions.lua` | My auctions: undercuts, cancel and repost |
| `Craft/Recipes.lua` | Recipe cache (skill bars and recipes per character), vendor prices, crafting cost and profit, crafted output to cost of goods, the "Used in" tooltip line |
| `Craft/Takeover.lua` | Who runs the profession window, parking the game's window, the "Open <profession>" buttons and reading your professions when you click into Crafting |
| `Craft/Queue.lua` | The craft queue, Create / Create all, Craft next (button and key), enchant targets and run tracking |
| `Craft/WhatToMake.lua` | The What to make page and the Crafter card |
| `Craft/RecipesPage.lua` | The Recipes page, the Crafting nav group and the Recipes of card |
| `Craft/ProfessionWindow.lua` | The compact profession window |
| `Setup/Welcome.lua` | The Welcome window (including the profession window question when Daylight UI's is on) |
| `Setup/Settings.lua` | The settings panel (the window's Settings page, or another UI's frame) and the entry in the game's Options window |
| `Media/` | The emblem and logo, and the Cinzel and Inter fonts with their licences |
| `LICENSE` | GPL-3.0 |

## Reporting bugs

Open an issue here, or leave a comment on the CurseForge page. Please include any error text from BugSack and the output of `/coffers probe`.

## Licence

GPL-3.0. See [LICENSE](LICENSE). Copyright ExGadris.

### Font credits

- **Cinzel**, Copyright 2020 The Cinzel Project Authors (https://github.com/NDISCOVER/Cinzel). Licensed under the SIL Open Font License, Version 1.1: see `Media/Fonts/Cinzel-OFL.txt`.
- **Inter**, Copyright 2020 The Inter Project Authors (https://github.com/rsms/inter). Licensed under the SIL Open Font License, Version 1.1: see `Media/Fonts/Inter-OFL.txt`.

The fonts are included unchanged as `Media/Fonts/Cinzel.ttf` and `Media/Fonts/Inter.ttf`.
