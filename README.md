<p align="center"><img src="Media/logo.png" width="128" alt="EmberSoul emblem: an ember-orange and soul-purple flame"></p>

# EmberSoul Coffers

An all-in-one gold addon for **WoW: Forever** (client 1.60.1, Interface 16001). It puts the Auction House in one themed window, adds prices and advice to item tooltips, helps you sell with simple rules, shows what your professions can make at a profit, and keeps a ledger of every copper you earn and spend.

**Status: 0.3.0, an early release.** Every part of the first version is in: setup, the theme and window, settings, prices, full scans, tooltips and the whole Auction House; professions and crafting (recipes across your characters, what to make, a craft queue with Craft next, our profession window and a shopping list); and now the gold side (an Overview home page, the gold ledger, our own mailbox and Insights), a tooltip advisor, and an Appearance page with shareable looks.

It runs on its own, and it can be restyled by a UI addon through its public theme API (see **Theme API for UI addons** below).

## Features

### Setup in three steps
- A Welcome window on first login: pick a colour scheme (EmberSoul, your class colour, or your own two colours) and watch the window recolour as you choose. Use it on all your characters or just this one. Everything else about the look is on the Appearance page.
- Choose who runs the Auction House window: EmberSoul Coffers, the game's own window, or Daylight UI's Auction House module if you use it. If Daylight UI's profession window is on, the same step asks who runs the profession window.
- Confirm your market (region and realm type), so prices from different markets never mix. Nothing is recorded until setup is done.

### One window
- A movable window with a left navigation, a status bar, your gold, and the current market. It remembers its position and last page, closes with Escape, and fades in and out (motion can be turned down or off).
- Open it with `/coffers`, the AddOns menu on the minimap, or a key binding. It opens on the **Overview**.
- **Settings** has its own page in the window (the gear in the title bar, right-click on the AddOns-menu entry, or `/coffers settings`): who runs the Auction House and profession windows, reading unread professions when you open Crafting, selling rules, tooltip lines and the sell-or-vendor margin, who runs the mailbox, alerts. Changes apply as you make them. The game's Options > AddOns list keeps a short entry with an **Open settings** button.

### Overview
- The home page. Four tiles: gold on hand, today's net, the last 30 days' net, and the gold you have on the market (your active auctions at buyout).
- **Gold over time**, for 7, 14 or 30 days or all of it.
- **Best moves**: a profitable craft, a buy deal (an item listed at 70% of its usual price or less that sells at least once a day), auctions you've been undercut on, and gold waiting in your mail. Each opens the right page, or says "Nothing right now".
- **Where it came from** and **Spent on** bars. Click one to see those entries in the Ledger.
- The latest ledger entries. Show all your characters on this market together, or one at a time.

### Gold ledger
- Every change in your gold is booked to a source: AH sales, AH buys, AH deposits, AH cancel fees, AH refunds when you're outbid, vendor sales and buys, repairs, loot, quests, mail from players, other mail, trades, travel and training. Anything it can't explain is booked as Other.
- It works with whichever Auction House window you use: ours, the game's, or Daylight UI's.
- Gold that changed while the addon couldn't see it (for example mail sold while you were logged out) is booked as **Not seen**, so the ledger always adds up to the gold you really have.
- The **Ledger** page (Gold > Ledger, or `/coffers ledger`): Everything, Earned or Spent; one character or all; daily bars of gold in and out for 7, 14 or 30 days or all; totals per source (click one to show only those); and every entry with when, who, the source, the item and the amount. A row with an item opens it in Insights.
- A **Balanced** check per character compares the ledger with your real gold. **Copy as text** gives you the entries to paste elsewhere.
- Booking starts once setup is done. Daily totals are kept for good; the newest 1000 entries per character are kept in full.

### Mailbox
- Open a mailbox and the window opens on its **Mailbox** pages instead of the game's mail window (Settings, or the swap icon on the Inbox page, gives it back to the game's window). In combat the game's window opens that time. With DaylightUI's Mailbox window on, or Postal, Postalmax or TradeSkillMaster loaded, the addon leaves the mailbox to them and says so once.
- **Inbox**: the gold waiting, your letters and items, and how far you've got this visit; chips for each kind of letter (auction sales, bought, expired, from players, other, COD and GM). The letter list shows the sender, kind, gold or COD, attachments and how long is left.
- Click a letter to read it: its text or the auction invoice (sale price, deposit, the Auction House cut, what you receive), its attachments with item tooltips (click one to take it), **Take gold**, **Take all**, **Reply**, and **Return** or **Delete**, which ask first. COD letters ask before they pay.
- **Collect next** takes the next letter's gold, or else its next item. **Gold next** takes gold only. One take per press, from the buttons or their key bindings. COD and GM letters are skipped by them, and so is anything that failed this visit. When your bags are full, items wait and gold is still taken. If the game asks you to confirm taking gold, confirm it in the game's dialog.
- **Send**: To (your characters first, then the game's name suggestions), subject, message, gold or cash on delivery, and up to 12 attachments (click a bag item in the list, drop one on a slot or the message, or right-click one in your bags). Postage shows before you send. After a letter goes out the form clears and keeps the name.
- Closing the window closes the mailbox. When the game's mail window runs a visit, a small Coffers button on its title bar switches back.
- Gold waiting in the mail is remembered for each character and shown on the Overview and, away from a mailbox, on the Inbox page. My auctions' Sold tab gets a **Collect from mailbox** button.
- Auction sale letters tell the addon the real Auction House cut, so sell rules and profits use it. Settings shows whether the cut is measured or estimated.

### Insights
- Pick an item from a search, your recent items, everything your characters own, or your shopping list.
- **Price history** of the lowest and usual price over 14, 30 or 90 days, with how many were listed under it. Hover to read a day.
- **At a glance**: the usual price, how it moved this week, the 30-day range and how much it swings, in plain words.
- **You**: how many you own, how many you sold in the last 30 days, and what you paid on average.
- **Day of the week**: which days it tends to be cheaper or dearer, once there are enough prices.
- **Best earners**: your best-selling items over 30 days. And an estimate of how much data the addon keeps.

### Prices
- Prices are captured from every search, browse and full scan, whichever window you use.
- **Usual price** is the middle of the daily lowest prices over the last 14 days. **~Sells per day** is an estimate, shown only when there is enough data.
- **Full scan** reads the whole Auction House in one go, spread over several frames so the game doesn't stall. The title bar shows how old your prices are and when the next full scan is allowed.
- All searches go through one paced queue, so the addon never floods the Auction House.

### Tooltips
- Item tooltips show the usual price, the lowest price now, ~sells per day, how many you own (bags, bank and your other characters on the same market) and how old the price is. Hold Shift for stack prices.
- With professions saved, reagents also show **Used in: N of your recipes**.
- **Suggestion**: Vendor this, Sell on the AH, Disenchant, Keep for crafting or Hold, with a short reason. Sell on the AH is only suggested for items that aren't bound and actually sell, and only when, after the Auction House cut and the deposit, it beats the vendor by your margin (20% more by default, or a fixed amount). Disenchant is only suggested when one of your characters has the Enchanting skill for it. Keep for crafting means your recipes use it; Hold means the AH price is well below usual right now.
- **Vendor price** for one and for a full stack, and what a vendor sells it for once you've seen one that does.
- **Disenchant value**: what it disenchants into at usual AH prices and the Enchanting skill needed, with one line per material (chance and average count). It is an estimate, shown with "~".
- **Times seen** on the usual price line, so you can tell how much data the price is based on.
- **Deposit and stack**: the 24-hour deposit for one and for a full stack, and the stack size. Exact at the Auction House, an estimate ("~") elsewhere.
- Each line can be turned off in Settings > Tooltip lines, where you also set the sell-or-vendor margin. No lines are added in combat.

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
- Live deposit and the Auction House cut (5% until your mail measures the real one) before you post.
- **Post next** posts one item per press, from a button or a key binding.

### Auction House: My auctions
- Active, sold and expired auctions, with undercut detection and a chat alert. New auctions show up as soon as you post them.
- **Cancel next undercut** shows the cost first; a paid cancel needs a second press.
- **Repost next expired** puts expired items from your bags back up at your last price, one per press.
- **Collect from mailbox** on the Sold tab opens the Inbox page.

### Professions: Recipes
- When you click into Crafting and one of this character's professions is new or out of date, Coffers reads it out of sight for a moment, so the recipe pages fill without you opening the profession, and says so on the page and in chat. One profession per click: press **Read my professions** for the next one. Out of combat with no other window open (beside the Auction House only when the screen has room for both). Turn it off in Settings.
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
- Opening a profession, or pressing the game's Professions button, shows a compact EmberSoul window in place of the game's, with the same list, detail and the queue bar. **Full window** moves it into the main window.
- One button switches back to the game's own profession window, and the game's window gets a button to switch again. Daylight UI's profession window is respected if it is on.

### Craft queue and Craft next
- Queue recipes across professions and characters. **Craft next** crafts the next item for this character with one press or a bound key, opens the right profession first if needed, and takes items off the queue as they are made.
- It never crafts by itself: after a run ends, the next item waits for your next press.

### Shopping list
- Everything the queue still needs, plus items you add by hand, with what you have and what it costs. Remove a row, or clear the whole list.
- At the auctioneer, the Browse page shows the list: **Search them all** looks every item up, and **Buy next** buys one listing per press with the usual price checks.

### Selling what you craft
- The **Crafter's margin** sell rule is available: its floor is your crafting cost plus a percentage.
- Items you craft are added to your cost of goods at their reagent cost.

### Appearance
- One page for the whole look, beside a live preview: colour scheme and button colour, your two custom colours, gradient direction (right, left, down or up) and strength, background opacity, corners (Sharp, Soft or Round), window scale, motion (Off, Subtle or Full) with **Replay** to see it, heading and text fonts (Cinzel and Inter, or the game's font) and font size.
- Use a look on all your characters or just this one, copy another character's look, or reset to the EmberSoul look (press twice).
- **Share my look** gives you one line of text to paste to a friend. **Import a look** previews a pasted line on screen; **Apply** keeps it and **Cancel** puts yours back. Pasted text is only ever read as settings, checked and kept within range.
- Open it from the navigation, Settings > Appearance, or `/coffers look`.

### Safe by design
- Every buy, bid, post, cancel, craft and mail take happens on your own button press or key press, one action per press. Crafting buttons wait until combat ends.
- The game's Auction House, profession and mail windows keep working whatever happens. If the addon hits an error, it hands the game's windows back, turns itself off for the session and prints one line in chat.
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
| `/coffers ledger` | Opens the gold ledger |
| `/coffers mail` | Opens the Mailbox pages |
| `/coffers look` | Opens the Appearance page |
| `/coffers setup` | Opens the Welcome window again: colour scheme, who runs each window, and your market |
| `/coffers settings` | Opens the settings |
| `/coffers reset` | Puts the window back in the middle of the screen |
| `/coffers probe [section]` | Prints test information to paste into a bug report. Sections: core, data, theme, inventory, prices, scan, window, tooltip, advisor, disenchant, ah, browse, shopping, rules, sell, auctions, ledger, mail, mailtake, inbox, mailsend, overview, insights, recipes, prof, craft, craftui, compact, look, welcome, options |
| `/coffers probe fail` | Forces a test error, to check the addon turns itself off cleanly |

Key bindings (Game Menu > Options > Keybindings > EmberSoul Coffers): Open or close the window, Post next, Cancel next undercut, Repost next expired, Craft next, Collect next letter, Collect next gold.

## Theme API for UI addons

EmberSoul Coffers draws everything from one table of theme tokens. Another addon can read those tokens and override them through the global `EmberSoulCoffersAPI`, without patching our files. The API is general: any UI addon can use it. The table is read-only: assigning to it raises an error. Every call is safe at any time after our files load and does nothing once EmberSoul Coffers has turned itself off.

| Call | What it does |
|---|---|
| `EmberSoulCoffersAPI.version` | `1` |
| `EmberSoulCoffersAPI.Theme.Get()` | A copy of the current tokens, or `nil` if the addon is off |
| `EmberSoulCoffersAPI.Theme.SetOverride(source, tokens)` | Sets your overrides. `source` is your addon's name (a non-empty string). Returns `ok, ignoredKeys`. A later call from the same `source` replaces your earlier table |
| `EmberSoulCoffersAPI.Theme.ClearOverride(source)` | Removes your overrides. Returns `true`, or `false` if you had none |
| `EmberSoulCoffersAPI.Prices.GetUsual(item)` | The usual price in copper, or `nil` (read-only). `item` is an item ID or a table with an `itemID` field |
| `EmberSoulCoffersAPI.RegisterCallback(signal, fn)` | `fn(signal, ...)` for `"ThemeChanged"`, `"PricesUpdated"` (marketKey) and `"Disabled"` (reason). Returns `true`, or `false` for an unknown signal |
| `EmberSoulCoffersAPI.UnregisterCallback(signal, fn)` | Stops a callback |

Overrides apply after the player's own look (set on the Appearance page), in the order sources first called. Unknown keys, or values of the wrong type, are ignored and returned in `ignoredKeys`. A callback that errors is removed and never turns EmberSoul Coffers off.

**Colour tokens** accept `"#RRGGBB"`, `{ r, g, b [, a] }` or `{ r = , g = , b = [, a = ] }` (0 to 1). The main ones:

| Token | Used for |
|---|---|
| `bg`, `panel`, `raised`, `row`, `rowHover`, `border` | Surfaces and edges |
| `text`, `textDim` | Text |
| `highlight`, `highlight2` | Selection and the navigation marker |
| `accentA`, `accentB` | The two stops of the window's top edge and the content wash |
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

If a font file fails to load, that text falls back to the game's font. Players can also pick the game's font for headings or text on the Appearance page; that choice is saved with their look, and an override from your addon still wins over it.

**Corner tokens** (numbers, in UI units). Players pick Sharp, Soft or Round corners; the defaults below are for Soft (Round: 14, 12, 8, 6; Sharp: all 0). A radius never gets bigger than half the frame's height or width (a frame rounded on one side only, such as the status bar, may use its whole height), and the largest drawn is 16.

| Token | Default | Used for |
|---|---|---|
| `radiusWindow` | `10` | The main window |
| `radiusCard` | `8` | Cards and panels |
| `radiusControl` | `6` | Buttons, inputs, dropdowns, menus |
| `radiusSmall` | `4` | Tags and row highlights |
| `radiusPill` | `99` | Chips, tab switches and status pills: fully round (half their height). Set `0` for square ones |

**Window tokens.** Defaults are for the EmberSoul look; players change them on the Appearance page.

| Token | Default | Used for |
|---|---|---|
| `bgAlpha` | `0.95` | Opacity of the window background (0 to 1) |
| `gradDir` | `"RIGHT"` | Direction of the `accentA` to `accentB` gradient: `"RIGHT"`, `"LEFT"`, `"DOWN"` or `"UP"` (anything else reads as `"RIGHT"`). The thin top edge only runs left or right: `"LEFT"` runs right to left, the others left to right |
| `washAlpha` | `0.108` | Strength of the faint gradient wash behind the pages, at its `accentA` end (it fades towards `accentB`). `0` turns the wash off. Players set it with gradient strength (0 to 100 gives 0 to 0.18) |
| `scale` | `1` | Window scale (used between 0.5 and 2). An override replaces the player's own choice |

`Theme.Get()` also returns `gradStrength` (0 to 1) for reading. Setting it does not change the wash: set `washAlpha` instead.

Example: restyle EmberSoul Coffers from your UI addon.

```lua
local function StyleCoffers()
    local api = EmberSoulCoffersAPI
    if not api or api.version ~= 1 then return end
    api.Theme.SetOverride("MyUI", {
        highlight = "#3FA7D6",
        accentA = "#3FA7D6",
        accentB = { 0.2, 0.2, 0.3 },
        gradDir = "DOWN",
        washAlpha = 0,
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
        -- tokens.highlight.r, tokens.fontBody, tokens.fontSize, tokens.gradDir, ...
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
| `EmberSoulCoffersAPI.Settings.BuildInto(parent)` | Builds the settings panel into `parent` (a plain frame of yours, not a protected one) and returns it, or `nil` if the addon is off or `parent` isn't a frame. The panel fills the parent, uses two columns when there is room and one when there isn't, scrolls when it doesn't fit, and stays in step with the saved settings. Calling it again with the same parent returns the same panel |
| `EmberSoulCoffersAPI.Settings.SetOpener(fn)` | While set, our Settings button, right-clicking our AddOns-menu entry and `/coffers settings` call `fn()` instead of opening our window. Pass `nil` to give them back. Returns `true`, or `false` if `fn` isn't a function or `nil` |
| `EmberSoulCoffersAPI.Settings.HideBlizzardEntry(true)` | Leaves our entry out of the game's Options > AddOns list. Call it before `PLAYER_LOGIN` (at your file load or `ADDON_LOADED`): once the entry is added it stays until `/reload`. Nothing is saved, so call it every session. Returns `true` if it applies this session |

If your opener fails, EmberSoul Coffers prints one line and opens its own window instead. Changes made in a hosted panel save at once, exactly as in our window. The look settings are not in this panel: its Appearance card has an **Open Appearance** button that opens the Appearance page in our window.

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
| `Data.lua` | Saved settings, defaults, migrations, market and character keys, look profiles, pruning |
| `Theme.lua` | The EmberSoul colours, the three colour schemes, font, corner and motion tokens, the gradient edge and wash, theme overrides |
| `Inventory.lua` | Bag and bank counts for every character |
| `Prices.lua` | Price capture, usual price, ~sells per day, price history, cost of what you bought or crafted |
| `Disenchant.lua` | What an item disenchants into, its estimated value and which of your characters can disenchant it |
| `Scan.lua` | Full scan and the paced search queue |
| `UI/Widgets.lua` | Buttons, inputs, lists and other building blocks |
| `UI/Charts.lua` | Line, bar and horizontal bar charts |
| `UI/Window.lua` | The main window: title bar, navigation, pages, status bar and the replay of its opening motion |
| `Tooltip.lua` | Price lines, the "Used in" line and the tooltip advisor (suggestion, vendor, disenchant, times seen, deposit), and the Tooltip lines settings card |
| `AH/Takeover.lua` | Who runs the Auction House window, and the scan bar beside the game's window |
| `AH/Browse.lua` | Browse and buy, and the shopping list panel |
| `AH/Shopping.lua` | The shopping list: what the queue needs plus what you added, its popover, sidebar card, Search them all and Buy next |
| `AH/Rules.lua` | Sell rules: the price engine and the plain-words text, including Crafter's margin |
| `AH/Sell.lua` | The Sell page and Post next |
| `AH/MyAuctions.lua` | My auctions: undercuts, cancel, repost and the Collect from mailbox button |
| `Craft/Recipes.lua` | Recipe cache (skill bars and recipes per character), vendor prices, crafting cost and profit, crafted output to cost of goods, the "Used in" tooltip line |
| `Craft/Takeover.lua` | Who runs the profession window, parking the game's window, the "Open <profession>" buttons and reading your professions when you click into Crafting |
| `Craft/Queue.lua` | The craft queue, Create / Create all, Craft next (button and key), enchant targets and run tracking |
| `Craft/WhatToMake.lua` | The What to make page and the Crafter card |
| `Craft/RecipesPage.lua` | The Recipes page, the Crafting nav group and the Recipes of card |
| `Craft/ProfessionWindow.lua` | The compact profession window |
| `Gold/Ledger.lua` | The gold ledger: books every change in your gold to a source, and the totals, daily figures and entries the pages show |
| `Gold/Mail.lua` | The mailbox data: reading the inbox, letter kinds, every take, return and delete (one per press), Collect next and Gold next (buttons and keys), mail waiting per character and the measured Auction House cut |
| `Mail/Takeover.lua` | Who runs the mailbox, parking the game's mail window, the Mailbox nav group, the swap menu and the Coffers button on the game's window |
| `Mail/Inbox.lua` | The Inbox page: the letter list, the letter view and gold waiting per character away from a mailbox |
| `Mail/Send.lua` | The Send page: name suggestions, gold or COD, attachments and postage |
| `Gold/LedgerPage.lua` | The Ledger page and the Gold nav group |
| `Gold/Insights.lua` | The Insights page |
| `Overview.lua` | The Overview home page |
| `Look/Share.lua` | Turns a look into one line of text and back, checking every value |
| `Look/Appearance.lua` | The Appearance page, its live preview and the Appearance settings card |
| `Setup/Welcome.lua` | The Welcome window (including the profession window question when Daylight UI's is on) |
| `Setup/Settings.lua` | The settings panel (the window's Settings page, or another UI's frame) and the entry in the game's Options window |
| `Media/` | The emblem and logo, the rounded-corner shapes, and the Cinzel and Inter fonts with their licences |
| `LICENSE` | GPL-3.0 |

## Reporting bugs

Open an issue here, or leave a comment on the CurseForge page. Please include any error text from BugSack and the output of `/coffers probe`.

## Licence

GPL-3.0. See [LICENSE](LICENSE). Copyright ExGadris.

### Font credits

- **Cinzel**, Copyright 2020 The Cinzel Project Authors (https://github.com/NDISCOVER/Cinzel). Licensed under the SIL Open Font License, Version 1.1: see `Media/Fonts/Cinzel-OFL.txt`.
- **Inter**, Copyright 2020 The Inter Project Authors (https://github.com/rsms/inter). Licensed under the SIL Open Font License, Version 1.1: see `Media/Fonts/Inter-OFL.txt`.

The fonts are included unchanged as `Media/Fonts/Cinzel.ttf` and `Media/Fonts/Inter.ttf`.
