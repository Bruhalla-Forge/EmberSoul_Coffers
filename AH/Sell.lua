-- EmberSoul Coffers: the Sell page (GPL-3.0, see Core.lua).
--
-- Bag items grouped under sell rules (AH/Rules.lua), each marked Ready,
-- Holding, Check price or Needs a price. A detail pane shows the price,
-- quantity, duration, listing total, the AH cut, the deposit and what you
-- receive. A drawer creates and edits rules.
--
-- Posting: PostItem / PostCommodity (and their Confirm calls) run ONLY
-- directly inside our own button clicks, one call per press:
--   * "Post next" (the header button and the EmberSoulCoffersPostNextButton
--     key button) posts the next Ready item.
--   * "Post" in the detail pane posts the selected item as shown.
-- Nothing posts from a timer, an event or a loop.

local ADDON, ns = ...
local UI, Theme, Data, Prices, Inv = ns.UI, ns.Theme, ns.Data, ns.Prices, ns.Inv
local Rules = ns.AH.Rules

ns.AH.Sell = ns.AH.Sell or {}
local Sell = ns.AH.Sell

local floor, max, min = math.floor, math.max, math.min

local DETAIL_W = 340      -- detail pane width (mockup 340)
local DETAIL_MIN_W = 300  -- narrowest detail pane, in a small window
local DRAWER_W = 520      -- rule drawer width
local LIVE_FRESH = 15 * 60 -- a live search result counts for 15 minutes
local SEARCH_GAP = 60     -- at most one search per item per minute

-- ItemCommodityStatus (AuctionHouseDocumentation.lua:1526-1535).
local CS = (Enum and Enum.ItemCommodityStatus) or { Unknown = 0, Item = 1, Commodity = 2 }
local SORT = (Enum and Enum.AuctionHouseSortOrder) or { Price = 0, Buyout = 4 }
local SORTS_ITEM = { { sortOrder = SORT.Buyout, reverseSort = false } }
local SORTS_COMMODITY = { { sortOrder = SORT.Price, reverseSort = false } }

local STATUS = {
    ready = { "Ready", "good" },
    hold = { "Holding", "neutral" },
    none = { "Needs a price", "bad" },
    check = { "Check price", "warn" },
    skipped = { "Skipped", "neutral" },
    posted = { "Posted", "accent" },
}

-- Session state (nothing here is saved).
local S = {
    entries = {},     -- one per sellable item in the bags
    byID = {},        -- itemID -> entry
    rows = {},        -- list rows: { kind = "head"|"item"|"empty", ... }
    rowByID = {},     -- itemID -> its list row
    queue = {},       -- Ready entries in list order (Post next takes the first)
    counts = { ready = 0, hold = 0, none = 0 },
    overrides = {},   -- itemID -> { price, qty, dur } typed in the detail pane
    skipped = {},     -- itemID -> true (this AH visit)
    posted = {},      -- itemID -> true (this AH visit)
    live = {},        -- itemID -> { low = copper|0, at = GetTime() } from our own searches
    searched = {},    -- itemID -> GetTime() of the last search we queued
    searching = {},   -- itemID -> true while a search is out
    selected = nil,   -- itemID
    lastPosted = nil, -- itemID of the last post sent (undone on AUCTION_HOUSE_POST_ERROR)
    pending = nil,    -- a post waiting for the game's confirmation
    warning = false,  -- `pending` needs the player's confirm press
    ownPostAt = nil,  -- GetTime() of our last post/confirm call (Blizzard popup hiding)
    dirty = true,
    page = nil,
    edit = nil,       -- rule editor state { gi, name, draft, tplKey, armDelete }
}
local V -- view widgets, made on first show

local function ahOpen()
    return (ns.AH.IsOpen and ns.AH.IsOpen()) and true or false
end

local function visible()
    return V and V.root and V.root:IsVisible()
end

---------------------------------------------------------------------------
-- Model
---------------------------------------------------------------------------

local function itemName(itemID, link)
    local name = C_Item.GetItemNameByID(itemID)
    if name and ns.IsSecret(name) then name = nil end
    if not name and type(link) == "string" and not ns.IsSecret(link) then
        name = link:match("%[(.-)%]")
    end
    return name or ("Item " .. itemID)
end

-- What we know about an item's market: usual price, and the cheapest
-- listing (0 = nobody else selling, nil = unknown).
local function infoFor(itemID)
    local usual = Prices.GetUsual and Prices.GetUsual(itemID) or nil
    local low
    local live = S.live[itemID]
    if live and GetTime() - live.at < LIVE_FRESH then
        low = live.low
    elseif Prices.GetLowest then
        local m, seenAt = Prices.GetLowest(itemID)
        if m then
            low = m
            -- Not listed: a full scan marked it gone (listed quantity 0).
            -- A record with an unknown quantity also stores 0, so it only
            -- counts when a full scan came after that record.
            local listed = Prices.GetListed and Prices.GetListed(itemID)
            if listed == 0 then
                local market = Data.Market and Data.Market()
                local last = market and market.lastFullScan or 0
                if seenAt and last > 0 and last >= seenAt then low = 0 end
            end
        end
    end
    -- Crafting cost for a "cost" floor: what we paid (AH buys and crafts),
    -- else the recipe's reagent price (ns.Craft.Cost, looked up now: the
    -- Craft files load after this one). nil when unknown.
    local cost
    local Cost = ns.Craft and ns.Craft.Cost
    if Cost and type(Cost.FloorCost) == "function" then
        local c = Cost.FloorCost(itemID)
        if type(c) == "number" and c > 0 then cost = c end
    end
    return { usual = usual, lowest = low, cost = cost }
end

-- Sellable items in the bags, one entry per itemID (counts summed).
local function collect()
    local list, byID = {}, {}
    local slots = (Inv.BagSlots and Inv.BagSlots()) or {}
    local open = ahOpen()
    for _, s in ipairs(slots) do
        local id = s.itemID
        if id and s.bag and s.slot and not ns.AnySecret(id, s.count) and s.quality ~= 0 then
            local e = byID[id]
            if e then
                e.count = e.count + (s.count or 1)
            elseif e == nil then
                local loc = ItemLocation:CreateFromBagAndSlot(s.bag, s.slot)
                local ok = C_Item.DoesItemExist(loc) and not C_Item.IsBound(loc)
                if ok and open then ok = C_AuctionHouse.IsSellItemValid(loc, false) end
                if ok then
                    e = { itemID = id, count = s.count or 1, bag = s.bag, slot = s.slot, link = s.link,
                          quality = s.quality, icon = s.icon, name = itemName(id, s.link) }
                    byID[id] = e
                    list[#list + 1] = e
                else
                    byID[id] = false -- bound or not for sale
                end
            end
        end
    end
    for id, e in pairs(byID) do
        if not e then byID[id] = nil end
    end
    return list, byID
end

local function statusOf(e)
    if S.posted[e.itemID] then return "posted" end
    if S.skipped[e.itemID] then return "skipped" end
    if e.manual then return "ready" end
    return e.res.status
end

local function byName(a, b)
    if a.name == b.name then return a.itemID < b.itemID end
    return a.name < b.name
end

-- Prices, statuses, rows and the Post next queue from S.entries.
local function compute()
    local groups = Rules.Groups()
    local buckets, loose = {}, {}
    local counts = { ready = 0, hold = 0, none = 0 }
    for _, e in ipairs(S.entries) do
        local rule = Rules.RuleFor(e.itemID)
        e.rule = rule
        e.gi = Rules.GroupIndexOf(e.itemID)
        e.info = infoFor(e.itemID)
        e.res = Rules.Price(rule, e.info)
        local o = S.overrides[e.itemID]
        e.manual = (o and o.price and o.price > 0) and true or false
        e.price = e.manual and o.price or e.res.price
        e.status = statusOf(e)
        if counts[e.status] then counts[e.status] = counts[e.status] + 1 end
        if e.gi and groups[e.gi] then
            buckets[e.gi] = buckets[e.gi] or {}
            table.insert(buckets[e.gi], e)
        else
            e.gi = nil
            loose[#loose + 1] = e
        end
    end

    local rows, rowByID, queue = {}, {}, {}
    local function addItems(items)
        table.sort(items, byName)
        for _, e in ipairs(items) do
            local row = { kind = "item", e = e }
            rows[#rows + 1] = row
            rowByID[e.itemID] = row
            if e.status == "ready" then queue[#queue + 1] = e end
        end
    end
    for gi, g in ipairs(groups) do
        rows[#rows + 1] = { kind = "head", gi = gi, name = g.name, rule = Rules.Get(g.ruleID) }
        local items = buckets[gi]
        if items and #items > 0 then
            addItems(items)
        else
            rows[#rows + 1] = { kind = "empty", gi = gi }
        end
    end
    if #loose > 0 then
        rows[#rows + 1] = { kind = "head", gi = nil, name = "No rule yet", rule = nil }
        addItems(loose)
    end

    S.rows, S.rowByID, S.queue, S.counts = rows, rowByID, queue, counts
    if S.selected and not S.byID[S.selected] then S.selected = nil end
    if not S.selected then
        if queue[1] then
            S.selected = queue[1].itemID
        else
            for _, row in ipairs(rows) do
                if row.kind == "item" then S.selected = row.e.itemID break end
            end
        end
    end
end

-- Reads the bags again and recomputes everything.
function Sell.Rebuild()
    S.entries, S.byID = collect()
    S.dirty = false
    compute()
end

local function selectedEntry()
    return S.selected and S.byID[S.selected] or nil
end

-- The item's location; finds it again if the bags moved.
local function locationFor(e)
    local loc = ItemLocation:CreateFromBagAndSlot(e.bag, e.slot)
    if C_Item.DoesItemExist(loc) and C_Item.GetItemID(loc) == e.itemID then return loc end
    for _, s in ipairs((Inv.BagSlots and Inv.BagSlots()) or {}) do
        if s.itemID == e.itemID and s.bag and s.slot then
            loc = ItemLocation:CreateFromBagAndSlot(s.bag, s.slot)
            if C_Item.DoesItemExist(loc) and C_Item.GetItemID(loc) == e.itemID and not C_Item.IsBound(loc) then
                e.bag, e.slot = s.bag, s.slot
                return loc
            end
        end
    end
    return nil
end

-- Item or commodity? Known only with item data loaded (AH open).
local function commodityOf(e, loc)
    if not loc then return e.commodity end
    local status = C_AuctionHouse.GetItemCommodityStatus(loc)
    if not ns.IsSecret(status) and status ~= nil and status ~= CS.Unknown then
        e.commodity = (status == CS.Commodity)
    end
    return e.commodity
end

local function maxQty(e, loc)
    local n = e.count
    if loc and ahOpen() then
        local a = C_AuctionHouse.GetAvailablePostCount(loc)
        if a and not ns.IsSecret(a) and a > 0 then n = a end
    end
    return max(1, n)
end

local function qtyFor(e, loc)
    local o = S.overrides[e.itemID]
    local q = (o and o.qty) or e.count
    return max(1, min(q, maxQty(e, loc)))
end

local function durFor(e)
    local o = S.overrides[e.itemID]
    return (o and o.dur) or (e.rule and e.rule.dur) or 2
end

local function override(itemID)
    local o = S.overrides[itemID]
    if not o then
        o = {}
        S.overrides[itemID] = o
    end
    return o
end

local function deposit(e, loc, dur, qty)
    if not loc or not ahOpen() then return nil end
    local d
    if e.commodity then
        d = C_AuctionHouse.CalculateCommodityDeposit(e.itemID, dur, qty)
    else
        d = C_AuctionHouse.CalculateItemDeposit(loc, dur, qty)
    end
    if ns.IsSecret(d) or d == nil then return nil end
    if not Rules.CopperAllowed() then d = math.ceil(d / 100) * 100 end -- as Blizzard shows it
    return d
end

---------------------------------------------------------------------------
-- Live price check: one sell search for the selected item, through Scan's
-- capped queue, only after a player action (selecting, posting, opening).
---------------------------------------------------------------------------

local function requestSearch(e)
    if not e or not ahOpen() or not (ns.Scan and ns.Scan.Enqueue) then return end
    local id = e.itemID
    local last = S.searched[id]
    if last and GetTime() - last < SEARCH_GAP then return end
    S.searched[id] = GetTime()
    ns.Scan.Enqueue(function()
        -- Item or commodity is worked out at send time: item data may have
        -- loaded since the search was queued. The queue needs exactly one
        -- query from here, so an unknown status still sends (item sort).
        S.searching[id] = true
        local key = C_AuctionHouse.MakeItemKey(id)
        local commodity = commodityOf(e, locationFor(e))
        if commodity == nil then
            local info = C_AuctionHouse.GetItemKeyInfo(key)
            local isC = type(info) == "table" and info.isCommodity
            if not ns.IsSecret(isC) and isC ~= nil then
                commodity = isC and true or false
                e.commodity = commodity
            end
        end
        C_AuctionHouse.SendSellSearchQuery(key, commodity and SORTS_COMMODITY or SORTS_ITEM, false)
    end, "Sell: " .. tostring(e.name))
end

local markDirty -- defined below

local function finishLive(id, low)
    S.searching[id] = nil
    S.live[id] = { low = low, at = GetTime() }
    markDirty()
end

-- Cheapest listing that is not ours. buyoutAmount is per unit (Blizzard's
-- item sell frame posts quantity x buyout, ItemSellFrame.lua:438-441).
local function onItemResults(_, itemKey)
    if type(itemKey) ~= "table" then return end
    local id = itemKey.itemID
    if ns.IsSecret(id) or id == nil or not S.searching[id] then return end
    local n = C_AuctionHouse.GetNumItemSearchResults(itemKey)
    if ns.IsSecret(n) or n == nil then return end
    local best
    for i = 1, min(n, 100) do
        local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if r and not ns.AnySecret(r.buyoutAmount, r.containsOwnerItem, r.containsAccountItem) then
            local own = r.containsOwnerItem or r.containsAccountItem
            local buy = r.buyoutAmount
            if not own and buy and buy > 0 and (not best or buy < best) then best = buy end
        end
    end
    if best then
        finishLive(id, best)
    elseif C_AuctionHouse.HasFullItemSearchResults(itemKey) then
        finishLive(id, 0)
    end
end

local function onCommodityResults(_, itemID)
    if ns.IsSecret(itemID) or itemID == nil or not S.searching[itemID] then return end
    local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID)
    if ns.IsSecret(n) or n == nil then return end
    local best
    for i = 1, min(n, 100) do
        local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if r and not ns.AnySecret(r.unitPrice, r.containsOwnerItem, r.containsAccountItem) then
            local own = r.containsOwnerItem or r.containsAccountItem
            if not own and r.unitPrice and r.unitPrice > 0 and (not best or r.unitPrice < best) then
                best = r.unitPrice
            end
        end
    end
    if best then
        finishLive(itemID, best)
    elseif C_AuctionHouse.HasFullCommoditySearchResults(itemID) then
        finishLive(itemID, 0)
    end
end

---------------------------------------------------------------------------
-- View updates
---------------------------------------------------------------------------

local function keyHint()
    local key = GetBindingKey("CLICK EmberSoulCoffersPostNextButton:LeftButton")
    if type(key) == "string" and key ~= "" then
        return " Post next key: " .. key .. "."
    end
    return " Bind \"Post next\" in Key Bindings to post without the mouse."
end

local function updateTop()
    if not V then return end
    local c = S.counts
    -- The first form that fits: one line; else a break after "to post"
    -- (two lines fit the bar) when the second line fits; else a short form
    -- for a narrow bar (the bar's tooltip still has the full text if cut).
    local fs = V.summary
    local ready = Theme.Wrap(c.ready .. " ready", "text") .. " to post"
    local rest = c.hold .. " holding · " .. c.none .. " needs a price"
    fs:SetText(ready .. " · " .. rest)
    local w = fs:GetWidth() or 0
    if w > 0 and fs:GetUnboundedStringWidth() > w then
        if fs:GetUnboundedStringWidthForText(rest) <= w then
            fs:SetText(ready .. "\n" .. rest)
        else
            fs:SetText(Theme.Wrap(c.ready .. " ready", "text") .. " · " .. c.hold .. " holding\n"
                .. c.none .. " no price")
        end
    end
    if S.pending and S.warning then
        V.postNext:SetLabel("Confirm post")
        V.postNext:SetEnabled(true)
    else
        V.postNext:SetLabel("Post next (" .. #S.queue .. ")")
        V.postNext:SetEnabled(ahOpen() and not S.pending and #S.queue > 0)
    end
    V.newRule:SetEnabled(Rules.CanEdit())
end

local function ruleItems()
    local items = { { value = 0, label = "No rule yet" } }
    for gi, g in ipairs(Rules.Groups()) do
        items[#items + 1] = { value = gi, label = g.name }
    end
    return items
end

local function whyText(e)
    local s
    if S.posted[e.itemID] then
        s = "Posted during this visit. Post next passes it by; press Post to list more."
    elseif S.skipped[e.itemID] then
        s = "Skipped for this visit. Post next passes it by; press Post to list it anyway."
    elseif e.manual then
        s = "You typed this price. Clear the boxes to go back to the rule."
    else
        s = Rules.Why(e.rule, e.info, e.res)
    end
    if S.searching[e.itemID] then s = s .. " Checking the auction house..." end
    return s
end

-- Puts the price into the three boxes. An edit box given its text in the
-- same frame it is shown can stay scrolled past its text, so "10" showed as
-- "0" (Blizzard's own sell frames work around the same thing,
-- Blizzard_AuctionHouseSellFrame.lua:398-402): put each cursor back at the
-- start, now and once more next frame, unless the player is typing there.
local function boxesToStart()
    if not V then return end
    for _, box in ipairs({ V.money.esGold, V.money.esSilver, V.money.esCopper }) do
        if box and not box:HasFocus() then box:SetCursorPosition(0) end
    end
end

local function showPrice(copper)
    V.money:SetCopper(copper)
    boxesToStart()
    ns.After(0, boxesToStart, "sell price boxes")
end

-- fromInput: the price boxes are being typed in, so leave them alone.
local function updateDetail(fromInput)
    if not V then return end
    local e = selectedEntry()
    V.detail:SetShown(e ~= nil)
    V.emptyDetail:SetShown(e == nil)
    if not e then return end

    V.dIcon:SetItem(e.icon, e.quality)
    V.dName:SetText(e.name)
    local g = e.gi and Rules.Groups()[e.gi]
    V.dSub:SetText(e.count .. " in your bags · rule: " .. (g and g.name or "none yet"))
    V.whyText:SetText(whyText(e))
    V.why:SetHeight(V.whyText:GetStringHeight() + 16)

    if not fromInput then showPrice(e.price or 0) end
    V.ruleDD:SetItems(ruleItems())
    V.ruleDD:SetValue(e.gi or 0)

    local loc = ahOpen() and locationFor(e) or nil
    if loc then commodityOf(e, loc) end
    V.qty:SetRange(1, maxQty(e, loc))
    V.qty:SetValue(qtyFor(e, loc))
    local dur = durFor(e)
    V.dur:SetValue(dur)

    local qty = V.qty:GetValue()
    local price = e.price or 0
    local total = price * qty
    local pct = tonumber(Data.Get("ahCutPct")) or 5
    local cut = floor(total * pct / 100)
    V.cutLabel:SetText(string.format("Auction house cut (%s%%%s)", pct, Data.Get("ahCutMeasured") and "" or ", estimated"))
    V.total:SetMoney(total)
    V.cut:SetMoney(cut > 0 and -cut or 0)
    V.dep:SetMoney(deposit(e, loc, dur, qty))
    V.net:SetMoney(total - cut)

    local open = ahOpen()
    if S.pending and S.warning then
        V.post:SetLabel("Confirm post")
        V.post:SetEnabled(true)
    elseif S.pending then
        V.post:SetLabel("Posting...")
        V.post:SetEnabled(false)
    else
        V.post:SetLabel("Post " .. qty)
        V.post:SetEnabled(open and price > 0)
    end
    V.skip:SetEnabled(true) -- also the way out of a post the game never answers
    local confirming = S.pending and S.warning and true or false
    V.confirm:SetShown(confirming)
    V.note:SetShown(not confirming)
    -- In the narrow pane the key hint is left to the Post next tooltip, so
    -- the note does not push the buttons up into the totals and form rows.
    local narrow = (V.detailW or DETAIL_W) < DETAIL_W
    V.note:SetText("Every post is one click or key press. Blizzard does not allow addons to post on their own."
        .. (narrow and "" or keyHint()))
    -- The confirm strip grows to its wrapped text; the buttons sit above
    -- whichever of the note or the strip is showing.
    if confirming then
        V.confirm:SetHeight(max(42, floor(V.confirmText:GetStringHeight() + 13)))
    end
    local foot = confirming and V.confirm or V.note
    V.skip:SetPoint("BOTTOMLEFT", foot, "TOPLEFT", 0, 10)
    V.post:SetPoint("BOTTOMRIGHT", foot, "TOPRIGHT", 0, 10)
end

-- Rows, summary and detail. scrollTo: bring the selected row into view.
function Sell.Refresh(scrollTo)
    if not V then return end
    V.list:SetItems(S.rows)
    local row = S.selected and S.rowByID[S.selected]
    V.list:SetSelected(row)
    if row and scrollTo then
        for i, r in ipairs(S.rows) do
            if r == row then V.list:ScrollToIndex(i) break end
        end
    end
    updateTop()
    updateDetail()
end

markDirty = function()
    S.dirty = true
    if not visible() then return end
    ns.Debounce("sell rebuild", 0.2, function()
        if S.dirty and visible() then
            Sell.Rebuild()
            Sell.Refresh()
        end
    end, "sell rebuild")
end

function Sell.Select(itemID)
    S.selected = itemID
    updateDetail()
    requestSearch(selectedEntry())
end

-- After a price, quantity or duration change in the detail pane.
local function detailChanged(fromInput)
    compute()
    if V then
        V.list:SetItems(S.rows)
        V.list:SetSelected(S.selected and S.rowByID[S.selected])
    end
    updateTop()
    updateDetail(fromInput)
end

---------------------------------------------------------------------------
-- Posting. Every function below runs directly inside a click.
---------------------------------------------------------------------------

local function afterPost(e)
    S.posted[e.itemID] = true
    S.lastPosted = e.itemID
    S.overrides[e.itemID] = nil
    compute()
    local nextEntry = S.queue[1]
    if nextEntry then S.selected = nextEntry.itemID end
    Sell.Refresh(true)
    requestSearch(selectedEntry())
end

-- One PostItem / PostCommodity call for entry e. Only from a click.
local function doPost(e)
    if S.pending then return end
    local price = e.price
    if not price or price <= 0 then
        ns.Print("type a price for %s first.", e.name)
        return
    end
    local loc = locationFor(e)
    if not loc then
        ns.Print("%s is no longer in your bags.", e.name)
        markDirty()
        return
    end
    if not C_AuctionHouse.IsSellItemValid(loc, false) then
        ns.Print("the auction house won't take %s.", e.name)
        return
    end
    if not C_AuctionHouse.IsThrottledMessageSystemReady() then
        ns.Print("the auction house is busy. Press again in a moment.")
        return
    end
    local status = C_AuctionHouse.GetItemCommodityStatus(loc)
    if ns.IsSecret(status) or status == nil or status == CS.Unknown then
        ns.Print("item data for %s is still loading. Press again.", e.name)
        return
    end
    local commodity = (status == CS.Commodity)
    e.commodity = commodity
    local qty = qtyFor(e, loc)
    local dur = durFor(e)
    price = Rules.RoundPrice(price, "up") -- typed prices follow the AH's coin rule

    local needsConfirm
    S.ownPostAt = GetTime()
    if commodity then
        needsConfirm = C_AuctionHouse.PostCommodity(loc, dur, qty, price)
    else
        needsConfirm = C_AuctionHouse.PostItem(loc, dur, qty, nil, price)
    end
    if needsConfirm then
        -- The return value is the signal (as in Blizzard's own sell frames);
        -- AUCTION_HOUSE_POST_WARNING may fire inside the call, before this
        -- line. The next press confirms with the same arguments.
        S.pending = { itemID = e.itemID, e = e, loc = loc, dur = dur, qty = qty, price = price, commodity = commodity }
        S.warning = true
        updateTop()
        updateDetail()
        ns.Print("the game asks you to confirm this post. Press Post next again to confirm.")
        return
    end
    afterPost(e)
end

-- The second press after a post warning. Only from a click.
local function doConfirm()
    local p = S.pending
    if not p or not S.warning then return end
    S.pending, S.warning = nil, false
    S.ownPostAt = GetTime()
    if p.commodity then
        C_AuctionHouse.ConfirmPostCommodity(p.loc, p.dur, p.qty, p.price)
    else
        C_AuctionHouse.ConfirmPostItem(p.loc, p.dur, p.qty, nil, p.price)
    end
    afterPost(S.byID[p.itemID] or p.e)
end

-- "Post next": the header button and the key button.
function Sell.PostNextClick()
    if S.pending then
        if S.warning then
            doConfirm()
        else
            ns.Print("waiting for the game to answer the last post.")
        end
        return
    end
    if not ahOpen() then
        ns.Print("visit an auctioneer to post.")
        return
    end
    if S.dirty or #S.entries == 0 then Sell.Rebuild() end
    local e = selectedEntry()
    if not e or e.status ~= "ready" then e = S.queue[1] end
    if not e then
        ns.Print("nothing is ready to post.")
        return
    end
    if S.selected ~= e.itemID then
        S.selected = e.itemID
        Sell.Refresh(true)
    end
    doPost(e)
end

-- "Post N" in the detail pane: the selected item, as shown.
function Sell.PostSelectedClick()
    if S.pending then
        if S.warning then doConfirm() end
        return
    end
    if not ahOpen() then
        ns.Print("visit an auctioneer to post.")
        return
    end
    local e = selectedEntry()
    if e then doPost(e) end
end

function Sell.Skip()
    if S.pending then S.pending, S.warning = nil, false end
    local e = selectedEntry()
    if not e then return end
    S.skipped[e.itemID] = true
    compute()
    local nextEntry = S.queue[1]
    if nextEntry then S.selected = nextEntry.itemID end
    Sell.Refresh(true)
    requestSearch(selectedEntry())
end

---------------------------------------------------------------------------
-- AH events: registered only while the Auction House is open.
---------------------------------------------------------------------------

-- Blizzard's AuctionHouseFrame stays registered for the post events while
-- parked and opens its own popup. For our posts that popup is useless (its
-- Accept confirms Blizzard's own sell frames, which have nothing pending),
-- so hide it. Next frame, so Blizzard's handler has run first.
local OWN_POST_WINDOW = 10 -- seconds after our own post/confirm call
local function hideBlizzardPopup(which)
    if not (S.ownPostAt and GetTime() - S.ownPostAt < OWN_POST_WINDOW) then return end
    ns.After(0, function()
        local parked = ns.AH.IsParked and ns.AH.IsParked()
        local ours = not ns.AH.Owner or ns.AH.Owner() == "coffers"
        if parked and ours and StaticPopup_Hide then StaticPopup_Hide(which) end
    end, "sell hide blizzard popup")
end

local function onPostWarning()
    hideBlizzardPopup("AUCTION_HOUSE_POST_WARNING")
    -- Backup only: doPost already set the warning from PostItem's return.
    if not S.pending or S.warning then return end
    S.warning = true
    updateTop()
    updateDetail()
end

local function onPostError()
    hideBlizzardPopup("AUCTION_HOUSE_POST_ERROR")
    -- A refused post: either the one waiting for confirmation, or the last one sent.
    if not S.pending and not S.lastPosted then return end
    if not S.pending then S.posted[S.lastPosted] = nil end
    S.pending, S.warning, S.lastPosted = nil, false, nil
    compute()
    Sell.Refresh()
    ns.Print("the game could not post that item.")
end

local AH_EVENTS = {
    AUCTION_HOUSE_POST_WARNING = onPostWarning,
    AUCTION_HOUSE_POST_ERROR = onPostError,
    ITEM_SEARCH_RESULTS_UPDATED = onItemResults,
    COMMODITY_SEARCH_RESULTS_UPDATED = onCommodityResults,
}

ns.Listen("AHOpened", function()
    for event, fn in pairs(AH_EVENTS) do ns.On(event, fn, "sell " .. event) end
    S.posted, S.skipped, S.searched, S.searching = {}, {}, {}, {}
    S.pending, S.warning = nil, false
    markDirty()
    if visible() then requestSearch(selectedEntry()) end
    if V then updateTop() end
end, "sell ah opened")

ns.Listen("AHClosed", function()
    for event, fn in pairs(AH_EVENTS) do ns.Off(event, fn) end
    S.pending, S.warning = nil, false
    S.searching = {}
    markDirty()
    if V then
        updateTop()
        updateDetail()
    end
end, "sell ah closed")

ns.Listen("InventoryChanged", function() markDirty() end, "sell inventory")
ns.Listen("PricesUpdated", function() markDirty() end, "sell prices")
ns.Listen("RulesChanged", function() markDirty() end, "sell rules")
-- Crafting costs (Craft/Recipes.lua) feed the "cost" floor.
ns.Listen("CraftCostsChanged", function() markDirty() end, "sell craft costs")
ns.Listen("SettingsChanged", function(path)
    if path == "ahCutPct" or path == "ahCutMeasured" then updateDetail() end
end, "sell settings")

-- The key button exists from login, so the binding works before the page is built.
ns.Listen("PlayerReady", function()
    if not S.keyButton then
        S.keyButton = UI.KeyButton("EmberSoulCoffersPostNextButton", function() Sell.PostNextClick() end)
    end
end, "sell key button")

---------------------------------------------------------------------------
-- Rule editor (the drawer)
---------------------------------------------------------------------------

local editorChanged -- defined below

local function closeEditor()
    if not V or not V.drawer then return end
    S.edit = nil
    UI.ClosePopover()
    V.scrim:Hide()
    UI.FadeOut(V.drawer)
end
Sell.CloseEditor = closeEditor

local function sampleFor(gi)
    local pick
    for _, e in ipairs(S.entries) do
        if gi and e.gi == gi and e.info and (e.info.usual or (e.info.lowest and e.info.lowest > 0)) then
            pick = e
            break
        end
    end
    if not pick then
        local e = selectedEntry()
        if e and e.info and (e.info.usual or (e.info.lowest and e.info.lowest > 0)) then pick = e end
    end
    if not pick then return nil end
    return { name = pick.name, usual = pick.info.usual, lowest = pick.info.lowest, cost = pick.info.cost }
end

local function appliesText(gi)
    if not gi then return "Add items to it after you save, with Rule in the item's details." end
    local names = {}
    for _, row in ipairs(S.rows) do
        if row.kind == "item" and row.e.gi == gi then names[#names + 1] = row.e.name end
    end
    if #names == 0 then return "Applies to no items yet" end
    if #names > 3 then
        return "Applies to " .. table.concat(names, ", ", 1, 3) .. " and " .. (#names - 3) .. " more"
    end
    return "Applies to " .. table.concat(names, ", ")
end

-- Puts the draft into every control (open, template pick).
local function fillEditor()
    local ed, d = S.edit, S.edit.draft
    V.edName:SetText(ed.name or "")
    V.edMode:SetValue(d.mode)
    V.edPct:SetText(tostring(d.pct))
    V.edAmt:SetCopper(d.amt)
    V.edFloor:SetValue(d.floor)
    V.edFloorPct:SetText(tostring(d.floorPct))
    V.edFloorFixed:SetCopper(d.floorFixed)
    V.edBelow:SetValue(d.below)
    V.edEmpty:SetValue(d.empty)
    V.edDur:SetValue(d.dur)
    editorChanged()
end

-- Shows the right boxes and rewrites the sentence and example.
editorChanged = function()
    local ed = S.edit
    if not ed or not V.drawer then return end
    local d = ed.draft
    ed.tplKey = Rules.MatchTemplate(d)
    for _, card in ipairs(V.edCards) do card:esPaint() end
    local t = ed.tplKey and Rules.GetTemplate(ed.tplKey)
    V.edBadge:SetPill(t and ("From \"" .. t.name .. "\"") or "Your own", t and "accent" or "neutral")

    V.edPct:SetShown(d.mode == "pct")
    V.edPctSuffix:SetShown(d.mode == "pct")
    V.edAmt:SetShown(d.mode == "amt")
    local pctFloor = d.floor == "usual" or d.floor == "cost"
    V.edFloorPlus:SetShown(d.floor == "cost")
    V.edFloorPct:ClearAllPoints()
    if d.floor == "cost" then
        V.edFloorPct:SetPoint("LEFT", V.edFloorPlus, "RIGHT", 4, 0)
    else
        V.edFloorPct:SetPoint("LEFT", V.edFloor, "RIGHT", 8, 0)
    end
    V.edFloorPct:SetShown(pctFloor)
    V.edFloorPctSuffix:SetText(d.floor == "cost" and "%" or "% of usual")
    V.edFloorPctSuffix:SetShown(pctFloor)
    V.edFloorFixed:SetShown(d.floor == "fixed")
    V.edBelowRow:SetAlpha(d.floor == "none" and 0.4 or 1)

    V.edSentence:SetText(Rules.Sentence(d))
    V.edExample:SetText(Rules.Example(d, sampleFor(ed.gi)))
    V.edBox:SetHeight(10 + 14 + 6 + V.edSentence:GetStringHeight() + 6 + V.edExample:GetStringHeight() + 12)

    V.edDelete:SetShown(ed.gi ~= nil)
    V.edDelete:SetLabel(ed.armDelete and "Really delete?" or "Delete rule")
    V.edSave:SetEnabled(Rules.CanEdit())
end

local function buildDrawer(pageFrame)
    -- Overlays the whole window, like the mockup's drawer.
    local host = (ns.Window.frame) or pageFrame
    local base = host:GetFrameLevel() + 100

    local scrim = CreateFrame("Button", nil, host)
    scrim:SetFrameLevel(base)
    scrim:SetAllPoints(host)
    scrim:RegisterForClicks("AnyUp")
    -- "fit": the dimming follows the window's rounded corners.
    scrim.esShade = UI.RoundRect(scrim, { role = "fit" })
    Theme.Register(scrim.esShade, function(shade) shade:Paint("bg0", 0.55) end)
    UI.Script(scrim, "OnClick", function() closeEditor() end, "sell scrim")
    scrim:Hide()
    V.scrim = scrim

    local dr = CreateFrame("Frame", nil, host)
    dr:SetFrameLevel(base + 5)
    -- "fit": square on the left, rounded where it meets the window's
    -- right-hand corners (the mockup's drawer sits inside the window).
    UI.Backdrop(dr, "fit")
    dr:SetPoint("TOPRIGHT", host, "TOPRIGHT", 0, 0)
    dr:SetPoint("BOTTOMRIGHT", host, "BOTTOMRIGHT", 0, 0)
    dr:SetWidth(DRAWER_W)
    dr:EnableMouse(true)
    dr:Hide()
    V.drawer = dr

    local edge = dr:CreateTexture(nil, "ARTWORK")
    edge:SetHeight(2)
    -- The top edge stops short of the rounded top-right corner.
    function dr:esPlaceEdge()
        local r = UI.GetRadius(self)
        edge:ClearAllPoints()
        edge:SetPoint("TOPLEFT", self, "TOPLEFT", 0, 0)
        edge:SetPoint("TOPRIGHT", self, "TOPRIGHT", -r, 0)
    end
    Theme.Register(dr, function(self)
        UI.PaintBackdrop(self, "bg", nil, "border", nil)
        Theme.Gradient(edge, "RIGHT", "accentA", "accentB")
        self:esPlaceEdge()
    end)
    UI.Script(dr, "OnSizeChanged", function(self) self:esPlaceEdge() end, "sell drawer size")

    -- Header
    V.edTitle = UI.Text(dr, "head", "text")
    V.edTitle:SetPoint("TOPLEFT", dr, "TOPLEFT", 20, -14)
    V.edTitle:SetPoint("RIGHT", dr, "RIGHT", -50, 0)
    V.edApplies = UI.Text(dr, "small", "textDim")
    V.edApplies:SetPoint("TOPLEFT", V.edTitle, "BOTTOMLEFT", 0, -4)
    V.edApplies:SetPoint("RIGHT", dr, "RIGHT", -50, 0)
    local close = UI.IconButton(dr, "close", "Close rule editor", function() closeEditor() end, { glyph = true })
    close:SetPoint("TOPRIGHT", dr, "TOPRIGHT", -10, -10)
    local div = UI.Divider(dr, false, "line")
    div:SetPoint("TOPLEFT", dr, "TOPLEFT", 0, -54)
    div:SetPoint("TOPRIGHT", dr, "TOPRIGHT", 0, -54)

    -- Ready-made rules: 3 columns x 2 rows of cards.
    local lbl = UI.Label(dr, "Start from a ready-made rule")
    lbl:SetPoint("TOPLEFT", dr, "TOPLEFT", 20, -64)
    V.edCards = {}
    local cw = floor((DRAWER_W - 40 - 12) / 3)
    for i, t in ipairs(Rules.TEMPLATES) do
        local col, rowN = (i - 1) % 3, floor((i - 1) / 3)
        local card = CreateFrame("Button", nil, dr)
        card:RegisterForClicks("AnyUp")
        card:SetSize(cw, 44)
        card:SetPoint("TOPLEFT", dr, "TOPLEFT", 20 + col * (cw + 6), -80 - rowN * 48)
        UI.Backdrop(card, "control")
        card.esT = t
        card.esName = UI.Text(card, "small", "text", { text = t.name })
        card.esName:SetPoint("TOPLEFT", card, "TOPLEFT", 8, -6)
        card.esName:SetPoint("RIGHT", card, "RIGHT", -8, 0)
        card.esLine = UI.Text(card, "label", "textDim", { wrap = true, justifyV = "TOP" })
        card.esLine:SetPoint("TOPLEFT", card.esName, "BOTTOMLEFT", 0, -2)
        card.esLine:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -8, 4)
        function card:esPaint()
            local on = S.edit and S.edit.tplKey == self.esT.key
            if on then
                UI.PaintBackdrop(self, "raised", nil, "highlight", 0.8)
            elseif self.esHover and not self.esT.disabled then
                UI.PaintBackdrop(self, "raised", nil, "border2", nil)
            else
                UI.PaintBackdrop(self, "sunk", nil, "border", nil)
            end
            self:SetAlpha(self.esT.disabled and 0.45 or 1)
            self.esLine:SetText(Rules.TemplateLine(self.esT))
        end
        Theme.Register(card, function(self) self:esPaint() end)
        card:HookScript("OnEnter", ns.Guard(function(self) self.esHover = true; self:esPaint() end, "sell card enter"))
        card:HookScript("OnLeave", ns.Guard(function(self) self.esHover = false; self:esPaint() end, "sell card leave"))
        UI.Script(card, "OnClick", function(self)
            if self.esT.disabled or not S.edit then return end
            S.edit.draft = Rules.FromTemplate(self.esT.key)
            fillEditor()
        end, "sell card click")
        UI.AttachTooltip(card, t.name, function(self)
            if self.esT.disabled then return self.esT.note end
            return Rules.Sentence(self.esT.fields)
        end)
        V.edCards[i] = card
    end

    local lbl2 = UI.Label(dr, "Or set it yourself")
    lbl2:SetPoint("TOPLEFT", dr, "TOPLEFT", 20, -184)
    V.edBadge = UI.Pill(dr, "Your own", "neutral")
    V.edBadge:SetPoint("LEFT", lbl2, "RIGHT", 8, 0)

    -- Form rows: a label column (96) and the controls.
    local y = -202
    local function formRow(label)
        local f = CreateFrame("Frame", nil, dr)
        f:SetPoint("TOPLEFT", dr, "TOPLEFT", 20, y)
        f:SetPoint("RIGHT", dr, "RIGHT", -20, 0)
        f:SetHeight(28)
        local l = UI.Text(f, "small", "text2", { text = label })
        l:SetPoint("LEFT")
        l:SetWidth(96)
        y = y - 32
        return f
    end
    local function draft() return S.edit and S.edit.draft end

    local nameRow = formRow("Name")
    V.edName = UI.Input(nameRow, { width = 240, maxLetters = 32, placeholder = "Rule name",
        onChange = function(text, userInput)
            if userInput and S.edit then S.edit.name = text end
        end })
    V.edName:SetPoint("LEFT", nameRow, "LEFT", 104, 0)

    local underRow = formRow("Undercut")
    V.edMode = UI.Segmented(underRow, {
        { value = "pct", label = "Percent", tooltip = "Go a percentage under the cheapest listing." },
        { value = "amt", label = "Amount", tooltip = "Go a fixed amount under the cheapest listing." },
        { value = "match", label = "Match", tooltip = "Post at the usual price." },
    }, function(v) local d = draft(); if d then d.mode = v; editorChanged() end end, { value = "pct" })
    V.edMode:SetPoint("LEFT", underRow, "LEFT", 104, 0)
    V.edPct = UI.Input(underRow, { width = 40, numeric = true, maxLetters = 2,
        onChange = function(text, userInput)
            local d = draft()
            if userInput and d then
                d.pct = max(0, min(50, tonumber(text) or 0))
                editorChanged()
            end
        end })
    V.edPct:SetPoint("LEFT", V.edMode, "RIGHT", 8, 0)
    V.edPctSuffix = UI.Text(underRow, "small", "textDim", { text = "% under" })
    V.edPctSuffix:SetPoint("LEFT", V.edPct, "RIGHT", 4, 0)
    V.edAmt = UI.MoneyInput(underRow, { goldWidth = 40, onChange = function(c)
        local d = draft()
        if d then d.amt = max(0, c); editorChanged() end
    end })
    V.edAmt:SetPoint("LEFT", V.edMode, "RIGHT", 8, 0)

    local floorRow = formRow("Never below")
    -- "Cost" (crafting cost + N %) is short so the Fixed money boxes still fit.
    V.edFloor = UI.Segmented(floorRow, {
        { value = "cost", label = "Cost", tooltip = "Your crafting cost plus a margin." },
        { value = "usual", label = "Usual", tooltip = "A percentage of the usual price." },
        { value = "fixed", label = "Fixed", tooltip = "A fixed price." },
        { value = "none", label = "None", tooltip = "No floor." },
    }, function(v)
        local d = draft()
        if d then
            local was = d.floor
            d.floor = v
            -- One percent field serves both: a fresh choice starts from its default.
            if v == "usual" and was ~= "usual" then d.floorPct = 90 end
            if v == "cost" and was ~= "cost" then d.floorPct = 10 end
            V.edFloorPct:SetText(tostring(d.floorPct))
            editorChanged()
        end
    end, { value = "none" })
    V.edFloor:SetPoint("LEFT", floorRow, "LEFT", 104, 0)
    V.edFloorPlus = UI.Text(floorRow, "small", "textDim", { text = "+" })
    V.edFloorPlus:SetPoint("LEFT", V.edFloor, "RIGHT", 8, 0)
    V.edFloorPct = UI.Input(floorRow, { width = 44, numeric = true, maxLetters = 3,
        onChange = function(text, userInput)
            local d = draft()
            if userInput and d then
                d.floorPct = max(0, min(d.floor == "cost" and 500 or 200, tonumber(text) or 0))
                editorChanged()
            end
        end })
    V.edFloorPct:SetPoint("LEFT", V.edFloor, "RIGHT", 8, 0) -- re-anchored after "+" for a cost floor
    V.edFloorPctSuffix = UI.Text(floorRow, "small", "textDim", { text = "% of usual" })
    V.edFloorPctSuffix:SetPoint("LEFT", V.edFloorPct, "RIGHT", 4, 0)
    V.edFloorFixed = UI.MoneyInput(floorRow, { goldWidth = 40, onChange = function(c)
        local d = draft()
        if d then d.floorFixed = max(0, c); editorChanged() end
    end })
    V.edFloorFixed:SetPoint("LEFT", V.edFloor, "RIGHT", 8, 0)

    V.edBelowRow = formRow("If it would")
    V.edBelow = UI.Segmented(V.edBelowRow, {
        { value = "hold", label = "Hold in bags" },
        { value = "floor", label = "Post at the floor" },
    }, function(v) local d = draft(); if d then d.below = v; editorChanged() end end, { value = "hold" })
    V.edBelow:SetPoint("LEFT", V.edBelowRow, "LEFT", 104, 0)

    local emptyRow = formRow("Nobody selling")
    V.edEmpty = UI.Segmented(emptyRow, {
        { value = "usual", label = "Usual price" },
        { value = "usual120", label = "Usual + 20%" },
    }, function(v) local d = draft(); if d then d.empty = v; editorChanged() end end, { value = "usual" })
    V.edEmpty:SetPoint("LEFT", emptyRow, "LEFT", 104, 0)

    local durRow = formRow("Duration")
    V.edDur = UI.Segmented(durRow, {
        { value = 1, label = Rules.DurationShort(1), tooltip = Rules.DurationLabel(1) },
        { value = 2, label = Rules.DurationShort(2), tooltip = Rules.DurationLabel(2) },
        { value = 3, label = Rules.DurationShort(3), tooltip = Rules.DurationLabel(3) },
    }, function(v) local d = draft(); if d then d.dur = v; editorChanged() end end, { value = 2 })
    V.edDur:SetPoint("LEFT", durRow, "LEFT", 104, 0)

    -- In plain words
    local box = UI.Panel(dr, { bg = "panel", border = "line" })
    box:SetPoint("TOPLEFT", dr, "TOPLEFT", 20, y - 4)
    box:SetPoint("RIGHT", dr, "RIGHT", -20, 0)
    box:SetHeight(90)
    V.edBox = box
    local pl = UI.Label(box, "In plain words")
    pl:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -10)
    V.edSentence = UI.Text(box, "body", "text", { wrap = true })
    V.edSentence:SetPoint("TOPLEFT", pl, "BOTTOMLEFT", 0, -6)
    V.edSentence:SetPoint("RIGHT", box, "RIGHT", -12, 0)
    V.edExample = UI.Text(box, "small", "textDim", { wrap = true })
    V.edExample:SetPoint("TOPLEFT", V.edSentence, "BOTTOMLEFT", 0, -6)
    V.edExample:SetPoint("RIGHT", box, "RIGHT", -12, 0)

    -- Footer
    local fdiv = UI.Divider(dr, false, "line")
    fdiv:SetPoint("BOTTOMLEFT", dr, "BOTTOMLEFT", 0, 56)
    fdiv:SetPoint("BOTTOMRIGHT", dr, "BOTTOMRIGHT", 0, 56)
    V.edSave = UI.Button(dr, "Save rule", function()
        local ed = S.edit
        if not ed then return end
        if ed.gi then
            Rules.SaveGroup(ed.gi, ed.name, ed.draft)
        else
            Rules.CreateGroup(ed.name, ed.draft)
        end
        closeEditor()
        Sell.Rebuild()
        Sell.Refresh()
    end, { kind = "primary", height = 34 })
    V.edSave:SetPoint("BOTTOMRIGHT", dr, "BOTTOMRIGHT", -20, 12)
    local cancel = UI.Button(dr, "Cancel", function() closeEditor() end, { height = 34 })
    cancel:SetPoint("RIGHT", V.edSave, "LEFT", -8, 0)
    V.edDelete = UI.Button(dr, "Delete rule", function()
        local ed = S.edit
        if not ed or not ed.gi then return end
        if not ed.armDelete then
            ed.armDelete = true -- a second press deletes
            editorChanged()
            return
        end
        Rules.DeleteGroup(ed.gi)
        closeEditor()
        S.selected = nil
        Sell.Rebuild()
        Sell.Refresh()
    end, { kind = "danger", height = 34,
           tooltip = "Delete rule", tooltipBody = "Its items go back to No rule yet. Press twice to delete." })
    V.edDelete:SetPoint("BOTTOMLEFT", dr, "BOTTOMLEFT", 20, 12)
end

-- Opens the drawer for group gi, or for a new rule (gi nil).
function Sell.OpenEditor(gi)
    if not V then return end
    if not Rules.CanEdit() then
        ns.Print("your settings are not loaded yet.")
        return
    end
    if not V.drawer then buildDrawer(V.root) end
    local g = gi and Rules.Groups()[gi]
    if gi and not g then return end
    local draft
    if g and Rules.Get(g.ruleID) then
        draft = Rules.Normalize(Rules.Get(g.ruleID))
    else
        draft = Rules.FromTemplate("copper")
    end
    S.edit = { gi = gi, name = g and g.name or Rules.NextName(), draft = draft }
    V.edTitle:SetText(g and ("Rule · " .. g.name) or "New rule")
    V.edApplies:SetText(appliesText(gi))
    fillEditor()
    V.scrim:Show()
    -- "fit" shapes check the window's corners again (built while hidden,
    -- and the window may have changed size or look since).
    V.scrim.esShade:Relayout()
    -- FadeIn shows the drawer first, so its rect is valid for the relayout.
    UI.FadeIn(V.drawer)
    V.drawer.esBd:Relayout()
    V.drawer:esPlaceEdge()
end

---------------------------------------------------------------------------
-- The page
---------------------------------------------------------------------------

-- Fixed columns are sized to their content: Have fits a stack count, Will
-- post at a gold/silver/copper price, Status the widest pill ("Needs a
-- price"). The item name takes everything else (at least minWidth).
local COLS = {
    { key = "icon", label = "", width = 24 },
    { key = "name", label = "Item", width = "fill", minWidth = 110 },
    { key = "have", label = "Have", width = 34, justify = "RIGHT" },
    { key = "price", label = "Will post at", width = 90, minWidth = 82, justify = "RIGHT" },
    { key = "status", label = "Status", width = 94 },
}
local COL_OPTS = { padLeft = 10, padRight = 6, gap = 8 }

local function showRegions(row, kind)
    local item, head, empty = kind == "item", kind == "head", kind == "empty"
    row.esIcon:SetShown(item)
    row.esName:SetShown(item)
    row.esHave:SetShown(item)
    row.esPrice:SetShown(item)
    row.esStatus:SetShown(item)
    row.esHeadBg:SetShown(head)
    row.esHeadName:SetShown(head)
    row.esHeadRule:SetShown(head)
    row.esHeadBtn:SetShown(head)
    row.esEmpty:SetShown(empty)
end

-- The group name gets at most ~a third of the row; the rule line the rest.
local function sizeHeadName(row)
    local rw = row:GetWidth() or 0
    local cap = rw > 0 and max(90, floor(rw * 0.35)) or 200
    row.esHeadName:SetWidth(min(row.esHeadName:GetUnboundedStringWidth() + 2, min(cap, 200)))
end

local function createRow(row)
    -- Item cells
    row.esIcon = UI.ItemIcon(row, 24)
    row.esName = UI.Text(row, "body", "text")
    row.esHave = UI.Text(row, "number", "text2")
    row.esPrice = UI.Money(row, "number", "text")
    row.esStatus = CreateFrame("Frame", nil, row)
    row.esStatus:SetHeight(18)
    row.esPill = UI.Pill(row.esStatus, "", "neutral")
    row.esPill:SetPoint("LEFT", row.esStatus, "LEFT", 0, 0)
    UI.PlaceColumns(row, COLS, { icon = row.esIcon, name = row.esName, have = row.esHave,
                                 price = row.esPrice, status = row.esStatus }, COL_OPTS)
    -- Group header cells. The rule line and the empty-group line wrap onto
    -- a second line in a narrow window instead of cutting mid-word.
    -- A rounded band inset like the row highlights, so it stays inside the
    -- card's rounded corners (drawn below the hover and selection).
    row.esHeadBg = UI.RoundRect(row, { role = "small", inset = { 4, 4, 1, 1 }, sublevel = 0 })
    Theme.Register(row.esHeadBg, function(shade) shade:Paint("sunk") end)
    row.esHeadName = UI.Text(row, "body", "text")
    row.esHeadName:SetPoint("LEFT", row, "LEFT", 12, 0)
    row.esHeadBtn = UI.Button(row, "Edit rule", function(b)
        local item = b:GetParent().esItem
        if item and item.kind == "head" then Sell.OpenEditor(item.gi) end
    end, { height = 22, role = "small" })
    row.esHeadBtn:SetPoint("RIGHT", row, "RIGHT", -10, 0)
    row.esHeadRule = UI.Text(row, "small", "textDim", { wrap = true })
    row.esHeadRule:SetMaxLines(2)
    row.esHeadRule:SetPoint("LEFT", row.esHeadName, "RIGHT", 10, 0)
    row.esHeadRule:SetPoint("RIGHT", row.esHeadBtn, "LEFT", -10, 0)
    -- Empty group line
    row.esEmpty = UI.Text(row, "small", "textDim", { wrap = true })
    row.esEmpty:SetMaxLines(2)
    row.esEmpty:SetPoint("LEFT", row, "LEFT", 12, 0)
    row.esEmpty:SetPoint("RIGHT", row, "RIGHT", -12, 0)
    -- The name's cap follows the row's width (window resize, scroll bar).
    row:HookScript("OnSizeChanged", ns.Guard(function(self)
        local item = self.esItem
        if item and item.kind == "head" then sizeHeadName(self) end
    end, "sell head size"))
    -- Anything still cut off shows in full on hover (item rows keep the
    -- item tooltip; these font strings are hidden on item rows).
    if UI.TruncTooltip then
        UI.TruncTooltip(row.esHeadName, row)
        UI.TruncTooltip(row.esHeadRule, row)
        UI.TruncTooltip(row.esEmpty, row)
    end
end

local function updateRow(row, item)
    showRegions(row, item.kind)
    if item.kind == "item" then
        local e = item.e
        row.esIcon:SetItem(e.icon, e.quality)
        row.esName:SetText(e.name)
        row.esHave:SetText(tostring(e.count))
        row.esPrice:SetMoney(e.price)
        local st = STATUS[e.status] or STATUS.none
        row.esPill:SetPill(st[1], st[2])
    elseif item.kind == "head" then
        row.esHeadName:SetText(item.name)
        sizeHeadName(row)
        row.esHeadRule:SetText(Rules.Short(item.rule))
        row.esHeadBtn:SetLabel(item.gi and "Edit rule" or "New rule")
    else
        row.esEmpty:SetText("No items yet. Pick an item and choose this rule under Rule in its details.")
    end
end

local function build(parent, page)
    V = { root = parent }
    local t = Theme.Get()

    -- Left: the item list. It takes all the width beside the detail pane.
    local left = UI.Panel(parent, { bg = "panel", border = "line" })
    left:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    left:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", -(DETAIL_W + 14), 0)

    -- "fit": its top corners follow the card's rounded corners.
    local bar = UI.Panel(left, { bg = "sunk", border = false, role = "fit" })
    bar:SetPoint("TOPLEFT", left, "TOPLEFT", 1, -1)
    bar:SetPoint("TOPRIGHT", left, "TOPRIGHT", -1, -1)
    bar:SetHeight(44)
    local barLine = UI.Divider(bar, false, "line")
    barLine:SetPoint("BOTTOMLEFT")
    barLine:SetPoint("BOTTOMRIGHT")

    V.postNext = UI.Button(bar, "Post next", function() Sell.PostNextClick() end, {
        kind = "primary",
        tooltip = "Post next",
        tooltipBody = function()
            if not ahOpen() then return "Visit an auctioneer to post." end
            return "Posts the next Ready item, one per press." .. keyHint()
        end,
    })
    V.postNext:SetPoint("RIGHT", bar, "RIGHT", -10, 0)
    V.newRule = UI.Button(bar, "New rule", function() Sell.OpenEditor(nil) end)
    V.newRule:SetPoint("RIGHT", V.postNext, "LEFT", -8, 0)
    V.summary = UI.Text(bar, "body", "text2", { wrap = true })
    V.summary:SetMaxLines(2)
    V.summary:SetPoint("LEFT", bar, "LEFT", 12, 0)
    V.summary:SetPoint("RIGHT", V.newRule, "LEFT", -10, 0)
    -- Re-pick one or two lines when the bar's width changes.
    bar:HookScript("OnSizeChanged", ns.Guard(function() updateTop() end, "sell summary size"))
    if UI.TruncTooltip then
        bar:EnableMouse(true) -- for the cut-off summary's tooltip; the buttons sit above it
        UI.TruncTooltip(V.summary, bar)
    end

    local header = UI.HeaderRow(left, COLS, nil, COL_OPTS)
    header:SetPoint("TOPLEFT", bar, "BOTTOMLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", bar, "BOTTOMRIGHT", 0, 0)

    V.list = UI.ScrollList(left, {
        rowHeight = t.rowHeight + 4,
        selectable = true,
        keyOf = function(item)
            if item.kind == "item" then return item.e.itemID end
            return item.kind .. ":" .. tostring(item.gi or 0)
        end,
        emptyTitle = "Nothing to sell",
        emptyText = "Items you can post from your bags show here.",
        createRow = createRow,
        updateRow = updateRow,
        onClick = function(item, row, mouseButton, list)
            if item.kind == "item" then
                Sell.Select(item.e.itemID)
            else
                -- Headers are not selectable: keep the item selection.
                list:SetSelected(S.selected and S.rowByID[S.selected])
            end
        end,
        onEnter = function(item, row)
            if item.kind ~= "item" then return end
            local link = item.e.link
            if type(link) ~= "string" or ns.IsSecret(link) then return end
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            GameTooltip:SetHyperlink(link)
            GameTooltip:Show()
        end,
        onLeave = function(item, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    V.list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    -- The list's clipped bottom edge stays above the card's rounded
    -- corners, so a cut-off row's band (inset 4) never pokes past them:
    -- 4 for Round, 2 for Soft, 1 for Sharp.
    local list = V.list
    local function placeListBottom()
        local r = UI.GetRadius(left)
        local pad = 1
        if r > 4 then
            pad = math.ceil(r - math.sqrt(r * r - (r - 4) * (r - 4)))
        end
        list:SetPoint("BOTTOMRIGHT", left, "BOTTOMRIGHT", -1, pad)
    end
    placeListBottom()
    ns.Listen("ThemeChanged", placeListBottom, "sell list pad")

    -- Right: the detail pane
    local right = UI.Panel(parent, { bg = "panel", border = "line" })
    right:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, 0)
    right:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    right:SetWidth(DETAIL_W)

    V.emptyDetail = UI.Empty(right, "Nothing selected", "Pick an item on the left to see its price.")
    V.emptyDetail:SetPoint("CENTER")

    local d = CreateFrame("Frame", nil, right)
    d:SetAllPoints(right)
    V.detail = d

    V.dIcon = UI.ItemIcon(d, 40)
    V.dIcon:SetPoint("TOPLEFT", d, "TOPLEFT", 14, -14)
    V.dName = UI.Text(d, "body", "text")
    V.dName:SetPoint("TOPLEFT", V.dIcon, "TOPRIGHT", 10, -3)
    V.dName:SetPoint("RIGHT", d, "RIGHT", -14, 0)
    V.dSub = UI.Text(d, "small", "textDim")
    V.dSub:SetPoint("TOPLEFT", V.dName, "BOTTOMLEFT", 0, -4)
    V.dSub:SetPoint("RIGHT", d, "RIGHT", -14, 0)

    V.why = UI.Panel(d, { bg = "raised", border = false })
    V.why:SetPoint("TOPLEFT", V.dIcon, "BOTTOMLEFT", 0, -12)
    V.why:SetPoint("RIGHT", d, "RIGHT", -14, 0)
    V.why:SetHeight(40)
    V.whyText = UI.Text(V.why, "small", "text2", { wrap = true, justifyV = "TOP" })
    V.whyText:SetPoint("TOPLEFT", V.why, "TOPLEFT", 10, -8)
    V.whyText:SetPoint("TOPRIGHT", V.why, "TOPRIGHT", -10, -8)

    local function formRow(anchor, label, gapY)
        local r = CreateFrame("Frame", nil, d)
        r:SetHeight(28)
        r:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -(gapY or 6))
        r:SetPoint("RIGHT", d, "RIGHT", -14, 0)
        local l = UI.Label(r, label)
        l:SetPoint("LEFT")
        return r
    end

    local priceRow = formRow(V.why, "Price each", 12)
    V.money = UI.MoneyInput(priceRow, { goldWidth = 60, onChange = function(copper)
        local e = selectedEntry()
        if not e then return end
        local o = override(e.itemID)
        o.price = (copper and copper > 0) and copper or nil
        S.skipped[e.itemID] = nil
        detailChanged(true)
    end })
    V.money:SetPoint("RIGHT", priceRow, "RIGHT", 0, 0)
    -- Narrower text insets than UI.Input's 8px, so the 34-wide silver and
    -- copper boxes hold two digits at the larger font sizes too.
    for _, box in ipairs({ V.money.esGold, V.money.esSilver, V.money.esCopper }) do
        if box then box:SetTextInsets(4, 4, 0, 0) end
    end

    local ruleRow = formRow(priceRow, "Rule")
    V.ruleDD = UI.Dropdown(ruleRow, ruleItems(), function(value)
        local e = selectedEntry()
        if not e then return end
        Rules.SetItemGroup(e.itemID, (value and value ~= 0) and value or nil)
        compute()
        Sell.Refresh()
    end, { width = 180 })
    V.ruleDD:SetPoint("RIGHT", ruleRow, "RIGHT", 0, 0)

    local qtyRow = formRow(ruleRow, "Quantity")
    V.qty = UI.Stepper(qtyRow, { min = 1, max = 1, value = 1, onChange = function(v)
        local e = selectedEntry()
        if not e then return end
        override(e.itemID).qty = v
        updateDetail(true)
    end })
    V.qty:SetPoint("RIGHT", qtyRow, "RIGHT", 0, 0)

    local durRow = formRow(qtyRow, "Duration")
    V.dur = UI.Segmented(durRow, {
        { value = 1, label = Rules.DurationShort(1), tooltip = Rules.DurationLabel(1) },
        { value = 2, label = Rules.DurationShort(2), tooltip = Rules.DurationLabel(2) },
        { value = 3, label = Rules.DurationShort(3), tooltip = Rules.DurationLabel(3) },
    }, function(v)
        local e = selectedEntry()
        if not e then return end
        override(e.itemID).dur = v
        updateDetail(true)
    end, { value = 2 })
    V.dur:SetPoint("RIGHT", durRow, "RIGHT", 0, 0)

    -- Bottom, built upwards: note (or the confirm strip), buttons, totals.
    -- No fixed height: the note grows to its lines when the pane is narrow.
    V.note = UI.Text(d, "small", "textDim", { wrap = true, justifyV = "TOP" })
    V.note:SetPoint("BOTTOMLEFT", d, "BOTTOMLEFT", 14, 12)
    V.note:SetPoint("BOTTOMRIGHT", d, "BOTTOMRIGHT", -14, 12)

    V.confirm = UI.Panel(d, { bg = "raised", border = "warn" })
    V.confirm:SetPoint("BOTTOMLEFT", d, "BOTTOMLEFT", 14, 12)
    V.confirm:SetPoint("BOTTOMRIGHT", d, "BOTTOMRIGHT", -14, 12)
    V.confirm:SetHeight(42)
    local ct = UI.Text(V.confirm, "small", "warn", { wrap = true,
        text = "The game asks you to confirm this post. Press Confirm post (or the Post next key) to list it, or Skip." })
    -- Bound by width only, so updateDetail can size the strip to its lines.
    ct:SetPoint("TOPLEFT", V.confirm, "TOPLEFT", 10, -6)
    ct:SetPoint("TOPRIGHT", V.confirm, "TOPRIGHT", -10, -6)
    V.confirmText = ct
    V.confirm:Hide()

    local inner = DETAIL_W - 28
    V.skip = UI.Button(d, "Skip", function() Sell.Skip() end, { height = 36, width = floor((inner - 8) / 3),
        tooltip = "Skip", tooltipBody = "Post next passes this item by for this visit." })
    V.skip:SetPoint("BOTTOMLEFT", V.note, "TOPLEFT", 0, 10)
    V.post = UI.Button(d, "Post", function() Sell.PostSelectedClick() end, { kind = "primary", height = 36,
        width = inner - 8 - floor((inner - 8) / 3) })
    V.post:SetPoint("BOTTOMRIGHT", V.note, "TOPRIGHT", 0, 10)
    V.post:SetPoint("BOTTOMLEFT", V.skip, "BOTTOMRIGHT", 8, 0) -- takes the rest of the row

    local function totalLine(anchor, label, role, color)
        local f = CreateFrame("Frame", nil, d)
        f:SetHeight(20)
        f:SetPoint("BOTTOMLEFT", anchor, "TOPLEFT", 0, 2)
        f:SetPoint("RIGHT", d, "RIGHT", -14, 0)
        f.esLabel = UI.Text(f, role == "body" and "body" or "small", role == "body" and "text" or "textDim", { text = label })
        f.esLabel:SetPoint("LEFT")
        f.esMoney = UI.Money(f, role == "body" and "body" or "number", color)
        f.esMoney:SetPoint("RIGHT")
        return f
    end
    local netLine = totalLine(V.skip, "You receive", "body", "good")
    netLine:SetPoint("BOTTOMLEFT", V.skip, "TOPLEFT", 0, 10)
    local depLine = totalLine(netLine, "Deposit, returned if it sells", "small", "text")
    local cutLine = totalLine(depLine, "Auction house cut", "small", "bad")
    local totLine = totalLine(cutLine, "Listing total", "small", "text")
    V.net, V.dep, V.cut, V.total = netLine.esMoney, depLine.esMoney, cutLine.esMoney, totLine.esMoney
    V.cutLabel = cutLine.esLabel
    local tdiv = UI.Divider(d, false, "line")
    tdiv:SetPoint("BOTTOMLEFT", totLine, "TOPLEFT", 0, 6)
    tdiv:SetPoint("RIGHT", d, "RIGHT", -14, 0)

    -- Pane widths follow the page: the detail pane is 340 wide (the mockup)
    -- and narrows to 300 in a small window so item names keep their room;
    -- the list takes everything else. Skip keeps a third of the button row.
    local function layoutPanes()
        local pw = parent:GetWidth() or 0
        if pw <= 0 then return end
        local dw = max(DETAIL_MIN_W, min(DETAIL_W, floor(pw * 0.4)))
        if dw ~= V.detailW then
            V.detailW = dw
            right:SetWidth(dw)
            left:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", -(dw + 14), 0)
            V.skip:SetWidth(floor((dw - 28 - 8) / 3))
            -- The "why" box is sized to its wrapped text: measure it again
            -- once the new width has settled (boxes left alone).
            ns.Debounce("sell detail width", 0.05, function()
                if V and V.root:IsVisible() then updateDetail(true) end
            end, "sell detail width")
        end
    end
    parent:HookScript("OnSizeChanged", ns.Guard(layoutPanes, "sell panes size"))
    layoutPanes()
end

local function onShow()
    if S.dirty or #S.entries == 0 then Sell.Rebuild() end
    Sell.Refresh(true)
    requestSearch(selectedEntry())
end

local function onHide()
    if S.edit then closeEditor() end
end

if ns.Window.RegisterPage then
    S.page = ns.Window.RegisterPage("sell", {
        title = "Sell",
        order = 20,
        navGroup = "ah",
        build = build,
        onShow = onShow,
        onHide = onHide,
    })
end

ns.Listen("WindowHidden", function() if S.edit then closeEditor() end end, "sell window hidden")

---------------------------------------------------------------------------
-- Probe (read-only: no posting, no queries)
---------------------------------------------------------------------------

ns.Probe.Register("sell", function(add)
    add("page built: %s, entries %d, ready %d, pending post: %s",
        tostring(V ~= nil), #S.entries, #S.queue, tostring(S.pending ~= nil))
    local kb = _G.EmberSoulCoffersPostNextButton
    local key = GetBindingKey("CLICK EmberSoulCoffersPostNextButton:LeftButton")
    add("Post next key button: %s, bound key: %s (T10)", tostring(kb ~= nil), tostring(key))
    add("AH open: %s", tostring(ahOpen()))
    if ahOpen() then
        local e = selectedEntry()
        local loc = e and locationFor(e)
        if loc then
            local status = C_AuctionHouse.GetItemCommodityStatus(loc)
            add("%s: commodity status %s, can post %s (T4)", e.name, tostring(status),
                tostring(C_AuctionHouse.GetAvailablePostCount(loc)))
            for dur = 1, 3 do
                local d1 = C_AuctionHouse.CalculateItemDeposit(loc, dur, 1)
                local d5 = C_AuctionHouse.CalculateItemDeposit(loc, dur, 5)
                add("deposit %s: x1 %s, x5 %s (T7)", Rules.DurationLabel(dur), tostring(d1), tostring(d5))
            end
        else
            add("select an item on the Sell page for deposit lines (T7)")
        end
    end
end)
