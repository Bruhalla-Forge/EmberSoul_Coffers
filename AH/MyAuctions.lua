-- EmberSoul Coffers: the My auctions page (GPL-3.0, see Core.lua).
--
-- Tiles (listed, undercut, sold today, expired), three tabs, and two "next"
-- buttons: Cancel next undercut and Repost next expired. Each press makes at
-- most one restricted call (CancelAuction, PostItem / PostCommodity, or the
-- matching Confirm call), directly inside our own click handler or the key
-- binding's click of the same kind of button. Nothing here loops or calls a
-- restricted function from a timer or event.
--
-- Data: QueryOwnedAuctions runs when the AH opens (only when we own it), on
-- the Refresh button, and (debounced, through the capped queue) after a post
-- (AUCTION_HOUSE_AUCTION_CREATED, our Sell / repost presses) or a cancel, so
-- a burst of posts makes one query. A post shows at once as a "Just posted"
-- row until the next owned list arrives. OWNED_AUCTIONS_UPDATED is read
-- whenever it fires, and the page redraws even while another page shows,
-- so with Blizzard's or DaylightUI's AH we still follow what their window
-- loads. Undercut = someone else's lowest price each is below ours: from our
-- own searches this visit (sent through the capped queue on AH open), else
-- from a price captured in the last two hours.
--
-- Expired auctions: an auction that vanished at or after its end time this
-- session, or one the game reported expired. They are kept in the saved list
-- (status "expired") until reposted; Repost next expired works on the ones
-- that are back in your bags. The Sold tab's "Collect from mailbox" button
-- shows once the mailbox helper (Gold/Mail.lua) is loaded.

local ADDON, ns = ...
local UI, Theme, Data = ns.UI, ns.Theme, ns.Data
local Rules = ns.AH.Rules
local CS = (Enum and Enum.ItemCommodityStatus) or { Unknown = 0, Item = 1, Commodity = 2 }

ns.AH.Auctions = ns.AH.Auctions or {}
local A = ns.AH.Auctions

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local REPOST_DURATION = 2       -- luaIndex 1-3 (AUCTION_DURATION_TWO); hours are T7
local MAX_EXPIRED = 30          -- saved expired rows kept at most (oldest dropped)
local SEARCH_CAP = 20           -- own items price-checked per AH visit
local LOWEST_FRESH = 2 * 3600   -- a captured lowest price counts for undercuts this long
local END_SLACK = 120           -- seconds of slack around an auction's end time
local ALERT_GAP = 30            -- seconds between two undercut chat lines
local REQUERY_DELAY = 1.0       -- quiet seconds after a post / cancel before the owned query
local OPTIMISTIC_TTL = 60       -- a "Just posted" row the server never confirmed goes after this
-- NEEDS PARENT DECISION: saving each auction's end time (an extra `endsAt`
-- field in chars[].auctions.list) lets expiries that happen while you are
-- logged out be told apart from sales. Off until approved: the saved shape
-- stays { itemID, qty, buyout, status }.
local SAVE_END_TIME = false

local ROW_HEIGHT = 34
-- Fixed columns are sized to their content: Qty a stack count, the two
-- price columns a g/s/c price (and their labels), Time left "In your bags",
-- Status a pill plus the Cancel/Repost button (the wide "You are cheapest"
-- pill never has a button). The item cell takes the rest, at least minWidth.
local COLS = {
    { key = "name", label = "Item", width = "fill", minWidth = 150 },
    { key = "qty", label = "Qty", width = 36, justify = "RIGHT" },
    { key = "mine", label = "Your price each", width = 104, minWidth = 90, justify = "RIGHT" },
    { key = "other", label = "Cheapest now", width = 104, minWidth = 86, justify = "RIGHT" },
    { key = "time", label = "Time left", width = 76, justify = "RIGHT" },
    { key = "status", label = "Status", width = 152 },
}
local COL_OPTS = { padLeft = 10, padRight = 10, gap = 8 }
local COL4 = { active = "Cheapest now", sold = "You received", expired = "Cheapest now" }
local COL5 = { active = "Time left", sold = "Sold at", expired = "Where" }

---------------------------------------------------------------------------
-- State (session only; the saved part is chars[].auctions)
---------------------------------------------------------------------------

local state = {
    live = nil,          -- rows from the last OWNED_AUCTIONS_UPDATED this session
    byID = {},           -- auctionID -> live row (to see what vanished)
    expired = {},        -- saved expired entries { itemID, qty, buyout, status }
    cancelling = {},     -- auctionID -> true: we pressed cancel on it
    expiredIDs = {},     -- auctionID -> true: the game said it expired
    others = {},         -- itemID -> { each = lowest by others or nil, at } (this visit)
    pending = {},        -- itemID -> itemKey: our price checks in flight
    searched = {},       -- itemID -> true: price-checked this visit
    alerted = {},        -- itemID -> cheapest price we already alerted for (this visit)
    alertQueue = {},     -- itemID -> row waiting for the next chat line
    lastAlertAt = 0,
    armed = nil,         -- auctionID armed for a paid cancel (second press confirms)
    pendingPost = nil,   -- { loc, dur, qty, price, commodity, row } waiting for a confirm press
    optimistic = {},     -- "Just posted" rows { itemID, qty, each, at, clock, name, icon, quality, link }
    querySentAt = nil,   -- time() our last owned query went out
    querySentClock = nil, -- GetTime() of the same: sub-second, so posts order against it
    visitQueried = false,
    loadedAt = nil,      -- time() of the last owned-auctions read
    rows = {},
    counts = { active = 0, undercut = 0, sold = 0, soldValue = 0, worth = 0, expired = 0, inBags = 0 },
    tab = "active",
}

local pageObj   -- the Window page object (nil if Window failed to load)
local ui        -- built page widgets

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function ahOpen()
    return ns.AH.IsOpen and ns.AH.IsOpen() and true or false
end

local function weOwnAH()
    return ns.AH.Owner and ns.AH.Owner() == "coffers"
end

-- A plain number, or nil (secret values are dropped).
local function num(v)
    if ns.IsSecret(v) or v == nil then return nil end
    return tonumber(v)
end

local function money(c, opts)
    return UI.FormatMoney(c, opts)
end

local function cutPct()
    return tonumber(Data.Get("ahCutPct")) or 5
end

-- Fills r.name, r.icon, r.quality from the item cache (asks for it if missing).
local function describe(r)
    if r.name and r.icon then return end
    local name, link, quality, icon
    local ok = pcall(function()
        local _
        name, link, quality, _, _, _, _, _, _, icon = C_Item.GetItemInfo(r.link or r.itemID)
    end)
    if not ok or ns.AnySecret(name, link, quality, icon) then name, link, quality, icon = nil, nil, nil, nil end
    if not name and C_Item.RequestLoadItemDataByID then
        pcall(C_Item.RequestLoadItemDataByID, r.itemID)
    end
    if not icon then
        local ok2, _, _, _, _, ic = pcall(C_Item.GetItemInfoInstant, r.itemID)
        if ok2 and not ns.IsSecret(ic) then icon = ic end
    end
    r.name = name or r.name
    r.link = r.link or link
    r.quality = quality or r.quality
    r.icon = icon or r.icon
end

local function displayName(r)
    return r.name or ("item " .. tostring(r.itemID))
end

local function timeLeftText(r, now)
    if r.endsAt then
        local s = r.endsAt - now
        if s <= 0 then return "ending" end
        if s < 3600 then return math.max(1, math.floor(s / 60)) .. " min" end
        return math.floor(s / 3600) .. " h"
    end
    -- AuctionHouseTimeLeftBand: Short 0, Medium 1, Long 2, VeryLong 3.
    local band = r.timeLeft
    if band == 0 then return "< 30 min" end
    if band == 1 then return "< 2 h" end
    if band == 2 then return "< 12 h" end
    if band == 3 then return "> 12 h" end
    return "-"
end

local function durationLabel(d)
    local names = { AUCTION_DURATION_ONE, AUCTION_DURATION_TWO, AUCTION_DURATION_THREE }
    local s = names[d]
    if type(s) == "string" and not ns.IsSecret(s) then return s end
    return "duration " .. d
end

---------------------------------------------------------------------------
-- Reading the game's owned-auction list
---------------------------------------------------------------------------

-- Price each of an owned auction. Commodities report a unit price; item
-- auctions the whole auction (one unit on Mainline).
-- UNVERIFIED (T4): owned buyoutAmount per unit for commodities and per
-- auction for items. When the item key is not cached yet, a quantity above
-- one is taken as a commodity (unit price), which is harmless either way.
local function eachOf(info, key, qty)
    local buyout = num(info.buyoutAmount)
    if not buyout or buyout <= 0 then return nil end
    local isCommodity
    local ok, keyInfo = pcall(C_AuctionHouse.GetItemKeyInfo, key)
    if ok and type(keyInfo) == "table" and not ns.IsSecret(keyInfo.isCommodity) then
        isCommodity = keyInfo.isCommodity
    end
    if isCommodity == nil then isCommodity = qty > 1 end
    if isCommodity then return buyout end
    return math.floor(buyout / math.max(1, qty))
end

local function readOwned()
    local ok, list = pcall(C_AuctionHouse.GetOwnedAuctions)
    if not ok or type(list) ~= "table" then return nil end
    local now = time()
    local out = {}
    for _, info in ipairs(list) do
        if type(info) == "table" then
            local id = num(info.auctionID)
            local key = info.itemKey
            local itemID = type(key) == "table" and num(key.itemID) or nil
            local qty = num(info.quantity)
            if id and itemID and qty and qty > 0 then
                local left = num(info.timeLeftSeconds)
                local link = info.itemLink
                if ns.IsSecret(link) or type(link) ~= "string" then link = nil end
                local status = (num(info.status) == Enum.AuctionStatus.Sold) and "sold" or "active"
                out[#out + 1] = {
                    auctionID = id, itemKey = key, itemID = itemID, link = link, qty = qty,
                    each = eachOf(info, key, qty), status = status,
                    endsAt = left and (now + left) or nil, timeLeft = num(info.timeLeft),
                }
            end
        end
    end
    return out
end

---------------------------------------------------------------------------
-- Saved list (chars[charKey].auctions = { at, list })
---------------------------------------------------------------------------

local function savedAuctions()
    local c = Data.Char(false)
    return c and type(c.auctions) == "table" and c.auctions or nil
end

-- Reloads the expired entries from the saved list (login, market change).
local function loadSaved()
    state.expired = {}
    local saved = savedAuctions()
    if saved and type(saved.list) == "table" then
        for _, e in ipairs(saved.list) do
            if type(e) == "table" and e.status == "expired" and e.itemID then
                state.expired[#state.expired + 1] = e
            end
        end
    end
end

-- Writes the current list: live rows plus the expired entries.
local function save()
    if not state.live or not Data.CanWrite() then return end
    local c = Data.Char(true)
    if not c then return end
    local list = {}
    for _, r in ipairs(state.live) do
        local e = { itemID = r.itemID, qty = r.qty, buyout = r.each, status = r.status }
        if SAVE_END_TIME then e.endsAt = r.endsAt end
        list[#list + 1] = e
    end
    for _, e in ipairs(state.expired) do list[#list + 1] = e end
    c.auctions = { at = state.loadedAt or time(), list = list }
end

local function addExpired(itemID, qty, each)
    local e = { itemID = itemID, qty = qty, buyout = each, status = "expired" }
    state.expired[#state.expired + 1] = e
    while #state.expired > MAX_EXPIRED do table.remove(state.expired, 1) end
end

-- Removes one expired entry, also from the saved list when no live list
-- has been read yet this session (so the save does not lose active rows).
local function removeExpired(e)
    for i = #state.expired, 1, -1 do
        if state.expired[i] == e then table.remove(state.expired, i) break end
    end
    local saved = savedAuctions()
    if saved and type(saved.list) == "table" and Data.CanWrite() then
        for i = #saved.list, 1, -1 do
            if saved.list[i] == e then table.remove(saved.list, i) break end
        end
    end
end

-- First read this session: saved active rows that are gone now. Only with a
-- saved end time can we tell an expiry from a sale (see SAVE_END_TIME).
local function compareWithSaved(list, now)
    local saved = savedAuctions()
    if not saved or type(saved.list) ~= "table" then return end
    local seen = {}
    for _, r in ipairs(list) do
        local k = r.itemID .. ":" .. r.qty .. ":" .. tostring(r.each)
        seen[k] = (seen[k] or 0) + 1
    end
    for _, e in ipairs(saved.list) do
        if type(e) == "table" and e.status == "active" and e.itemID and e.qty then
            local k = e.itemID .. ":" .. e.qty .. ":" .. tostring(e.buyout)
            if (seen[k] or 0) > 0 then
                seen[k] = seen[k] - 1
            elseif tonumber(e.endsAt) and now >= e.endsAt - END_SLACK then
                addExpired(e.itemID, e.qty, e.buyout)
            end
        end
    end
end

---------------------------------------------------------------------------
-- Building the rows and the numbers
---------------------------------------------------------------------------

-- Someone else's lowest price each: (price or nil, known).
local function cheapestFor(itemID)
    local o = state.others[itemID]
    if o then return o.each, true end
    local Prices = ns.Prices
    if Prices.GetLowest then
        local min, seenAt = Prices.GetLowest(itemID)
        if min and seenAt and (time() - seenAt) <= LOWEST_FRESH then return min, true end
    end
    return nil, false
end

-- First bag slot that can hold a repost: itemID -> slot row.
local function bagSlotsByItem()
    local map = {}
    if not ns.Inv.BagSlots then return map end
    for _, s in ipairs(ns.Inv.BagSlots()) do
        if s.itemID and not s.bound and not s.locked and not map[s.itemID] then
            map[s.itemID] = s
        end
    end
    return map
end

local function savedRows()
    local rows = {}
    local saved = savedAuctions()
    if saved and type(saved.list) == "table" then
        -- Sold rows from an earlier day are not "sold today".
        local soldToday = Data.Day(tonumber(saved.at) or 0) == Data.Day()
        for _, e in ipairs(saved.list) do
            if type(e) == "table" and e.itemID
                and (e.status == "active" or (e.status == "sold" and soldToday)) then
                rows[#rows + 1] = { itemID = e.itemID, qty = e.qty or 0, each = e.buyout,
                    status = e.status, fromSave = true }
            end
        end
    end
    return rows
end

local function rebuild()
    local now = time()
    local rows = {}
    for _, r in ipairs(state.live or savedRows()) do rows[#rows + 1] = r end
    for _, e in ipairs(state.expired) do
        rows[#rows + 1] = { itemID = e.itemID, qty = e.qty or 0, each = e.buyout, status = "expired", entry = e }
    end
    -- Posts the server has not listed back yet.
    for i = #state.optimistic, 1, -1 do
        if now - state.optimistic[i].at > OPTIMISTIC_TTL then table.remove(state.optimistic, i) end
    end
    for _, o in ipairs(state.optimistic) do
        rows[#rows + 1] = { itemID = o.itemID, qty = o.qty, each = o.each, status = "active", optimistic = true,
            name = o.name, icon = o.icon, quality = o.quality, link = o.link }
    end
    local slots = bagSlotsByItem()
    local cut = cutPct()
    local n = { active = 0, undercut = 0, sold = 0, soldValue = 0, worth = 0, expired = 0, inBags = 0 }
    for _, r in ipairs(rows) do
        describe(r)
        if r.status == "active" then
            r.cheapest, r.known = cheapestFor(r.itemID)
            r.undercut = (not r.optimistic and r.each and r.cheapest and r.cheapest < r.each) and true or false
            n.active = n.active + 1
            if r.each then n.worth = n.worth + r.each * r.qty end
            if r.undercut and not (r.auctionID and state.cancelling[r.auctionID]) then
                n.undercut = n.undercut + 1
            end
        elseif r.status == "sold" then
            n.sold = n.sold + 1
            if r.each then
                r.received = math.floor(r.each * r.qty * (100 - cut) / 100)
                n.soldValue = n.soldValue + r.received
            end
        else
            r.cheapest = cheapestFor(r.itemID)
            r.slot = slots[r.itemID]
            n.expired = n.expired + 1
            if r.slot and r.each then n.inBags = n.inBags + 1 end
        end
    end
    state.rows = rows
    state.counts = n
    state.builtAt = now
end

-- Rows of one tab, in display order.
function A.GetRows(tab)
    local out = {}
    for _, r in ipairs(state.rows) do
        if r.status == tab then out[#out + 1] = r end
    end
    if tab == "active" then
        table.sort(out, function(a, b)
            if a.undercut ~= b.undercut then return a.undercut end
            return displayName(a) < displayName(b)
        end)
    elseif tab == "sold" then
        table.sort(out, function(a, b) return (a.soldAt or 0) > (b.soldAt or 0) end)
    else
        table.sort(out, function(a, b)
            if (a.slot ~= nil) ~= (b.slot ~= nil) then return a.slot ~= nil end
            return displayName(a) < displayName(b)
        end)
    end
    return out
end

-- Counts for other pages (Overview's Best moves in chunk 3).
function A.GetCounts()
    return state.counts
end

local function nextUndercut()
    for _, r in ipairs(A.GetRows("active")) do
        if r.undercut and r.auctionID and not state.cancelling[r.auctionID] then return r end
    end
end

local function nextExpired()
    for _, r in ipairs(A.GetRows("expired")) do
        if r.slot and r.each and r.each > 0 then return r end
    end
end

---------------------------------------------------------------------------
-- Undercut alert (chat, only while at the AH, throttled)
---------------------------------------------------------------------------

local function flushAlerts()
    if not ahOpen() or Data.Get("alerts.undercut") == false then
        state.alertQueue = {}
        return
    end
    local list = {}
    for _, r in pairs(state.alertQueue) do list[#list + 1] = r end
    state.alertQueue = {}
    if #list == 0 then return end
    state.lastAlertAt = time()
    if #list == 1 then
        local r = list[1]
        ns.Print("your %s is undercut: %s each (yours %s).", displayName(r),
            money(r.cheapest, { style = "letters" }), money(r.each, { style = "letters" }))
    else
        ns.Print("%d of your auctions are undercut. Cancel next undercut is on My auctions.", #list)
    end
end

local function checkAlerts()
    if not ahOpen() or Data.Get("alerts.undercut") == false then return end
    local any = false
    for _, r in ipairs(state.rows) do
        if r.status == "active" and r.undercut then
            local last = state.alerted[r.itemID]
            if not last or r.cheapest < last then
                state.alerted[r.itemID] = r.cheapest
                state.alertQueue[r.itemID] = r
                any = true
            end
        end
    end
    if not any then return end
    local wait = math.max(2, ALERT_GAP - (time() - state.lastAlertAt))
    ns.Debounce("auctions undercut alert", wait, flushAlerts, "auctions alert")
end

---------------------------------------------------------------------------
-- Queries (AH open and the Refresh button only)
---------------------------------------------------------------------------

local function sendOwnedQuery()
    if not ahOpen() then return end
    state.querySentAt = time()
    state.querySentClock = GetTime()
    C_AuctionHouse.QueryOwnedAuctions({
        { sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false },
        { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false },
    })
end

local queryHandle -- the owned query waiting in the queue, if any

local function queryOwned()
    if not ahOpen() then return false end
    -- One waiting owned query is enough.
    if queryHandle and not queryHandle.sent and not queryHandle.cancelled then return true end
    if ns.Scan.Enqueue then
        queryHandle = ns.Scan.Enqueue(sendOwnedQuery, "your auctions")
    else
        sendOwnedQuery()
    end
    return true
end

-- After a post or a cancel: one owned query once things go quiet.
-- Only while Coffers runs the AH: another window's list keeps its own sort.
local function requeryOwned()
    if not (ahOpen() and weOwnAH()) then return end
    ns.Debounce("auctions requery", REQUERY_DELAY, function()
        if ahOpen() and weOwnAH() then queryOwned() end
    end, "auctions requery")
end

-- One price check per own item through the capped queue (AH open only).
local function searchOwnItems()
    if not (weOwnAH() and ns.Scan.Enqueue and state.live) then return end
    local sent = 0
    for _, r in ipairs(state.live) do
        if sent >= SEARCH_CAP then break end
        local id = r.itemID
        if r.status == "active" and r.itemKey and not state.searched[id] then
            state.searched[id] = true
            state.pending[id] = r.itemKey
            sent = sent + 1
            local key = r.itemKey
            ns.Scan.Enqueue(function()
                if not ahOpen() then return end
                C_AuctionHouse.SendSearchQuery(key,
                    { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }, true)
            end, "price check: " .. displayName(r))
        end
    end
end

---------------------------------------------------------------------------
-- Page rendering
---------------------------------------------------------------------------

local render, renderTiles -- defined with the page

local function renderIfShown()
    if pageObj and pageObj.frame and pageObj.frame:IsVisible() and render then render() end
end

-- Tiles, tabs and list follow the data even while another page shows.
local function renderIfBuilt()
    if ui and render then render() end
end

local function refreshAll()
    rebuild()
    checkAlerts()
    renderIfShown()
end

---------------------------------------------------------------------------
-- Owned-auction updates
---------------------------------------------------------------------------

local function onOwnedUpdated()
    if not Data.ready then return end
    local list = readOwned()
    if not list then return end
    local now = time()
    local newByID = {}
    for _, r in ipairs(list) do newByID[r.auctionID] = r end

    -- Vanished since the last read this session: expired if it reached its
    -- end time or the game told us; otherwise sold and paid, or cancelled.
    for id, old in pairs(state.byID) do
        if not newByID[id] then
            if not state.cancelling[id] and old.status ~= "sold"
                and (state.expiredIDs[id] or (old.endsAt and now >= old.endsAt - END_SLACK)) then
                addExpired(old.itemID, old.qty, old.each)
            end
            state.cancelling[id] = nil
            state.expiredIDs[id] = nil
            if state.armed == id then state.armed = nil end
        end
    end
    if not state.live then compareWithSaved(list, now) end

    -- Keep what we already know about rows we saw before.
    for _, r in ipairs(list) do
        local old = state.byID[r.auctionID]
        if old then
            r.name, r.icon, r.quality = old.name, old.icon, old.quality
            if r.status == "sold" then
                r.soldAt = old.soldAt or (old.status ~= "sold" and now or nil)
            end
        end
    end

    local first = not state.visitQueried
    state.visitQueried = true
    state.byID = newByID
    state.live = list
    state.loadedAt = now
    -- "Just posted" rows made before our last query went out are in this list
    -- now. GetTime() stamps (sub-second), strictly before: a post in the same
    -- second as the query, but after it, keeps its row until the next answer.
    local sentClock = state.querySentClock
    if sentClock then
        for i = #state.optimistic, 1, -1 do
            local c = state.optimistic[i].clock
            if c and c < sentClock then table.remove(state.optimistic, i) end
        end
    end
    save()
    rebuild()
    if ns.Window.SetStatus then
        ns.Window.SetStatus("auctions", "Your auctions refreshed at " .. date("%H:%M", now), nil, 15)
    end
    if first and ahOpen() then searchOwnItems() end
    checkAlerts()
    renderIfBuilt()
    ns.Fire("AuctionsUpdated", state.rows)
end

-- Our price checks: the lowest price each among other sellers.
local function onItemResults(_, itemKey)
    local id = type(itemKey) == "table" and num(itemKey.itemID) or nil
    if not id or not state.pending[id] then return end
    state.pending[id] = nil
    local n = num(C_AuctionHouse.GetNumItemSearchResults(itemKey)) or 0
    local best
    for i = 1, math.min(n, 100) do
        local res = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if type(res) == "table" and not ns.IsSecret(res.containsOwnerItem) and not res.containsOwnerItem then
            local buyout, qty = num(res.buyoutAmount), num(res.quantity)
            if buyout and buyout > 0 then
                local each = buyout / math.max(1, qty or 1)   -- same rule as Prices (T4)
                if not best or each < best then best = each end
            end
        end
    end
    state.others[id] = { each = best, at = time() }
    refreshAll()
end

local function onCommodityResults(_, itemID)
    local id = num(itemID)
    if not id or not state.pending[id] then return end
    state.pending[id] = nil
    local n = num(C_AuctionHouse.GetNumCommoditySearchResults(id)) or 0
    local best
    for i = 1, math.min(n, 100) do
        local res = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
        if type(res) == "table" then
            local unit, qty, mine = num(res.unitPrice), num(res.quantity), num(res.numOwnerItems)
            -- A price point counts if someone other than us lists at it.
            if unit and unit > 0 and qty and qty - (mine or 0) > 0 then
                if not best or unit < best then best = unit end
            end
        end
    end
    state.others[id] = { each = best, at = time() }
    refreshAll()
end

ns.On("OWNED_AUCTIONS_UPDATED", onOwnedUpdated, "auctions owned")
ns.On("ITEM_SEARCH_RESULTS_UPDATED", onItemResults, "auctions item check")
ns.On("COMMODITY_SEARCH_RESULTS_UPDATED", onCommodityResults, "auctions commodity check")
ns.On("AUCTION_CANCELED", function(_, auctionID)
    local id = num(auctionID)
    if id then state.cancelling[id] = true end
    refreshAll()
    requeryOwned()
end, "auctions canceled")
-- AuctionHouseDocumentation.lua:1114-1123 (payload auctionID; "not used in
-- the base UI but is included for AddOn ease-of-use").
ns.On("AUCTION_HOUSE_AUCTION_CREATED", function()
    requeryOwned()
end, "auctions created")
-- A refused post: its "Just posted" row goes (the newest one).
ns.On("AUCTION_HOUSE_POST_ERROR", function()
    if #state.optimistic == 0 then return end
    table.remove(state.optimistic)
    rebuild()
    renderIfBuilt()
end, "auctions post error")
ns.On("AUCTION_HOUSE_AUCTIONS_EXPIRED", function(_, auctionID)
    local id = num(auctionID)
    if id then state.expiredIDs[id] = true end
end, "auctions expired")

---------------------------------------------------------------------------
-- Actions. Each one runs directly inside a click (button or key binding).
---------------------------------------------------------------------------

local function cancelCost(id)
    local ok, cost = pcall(C_AuctionHouse.GetCancelCost, id)
    if ok then return num(cost) end
    return nil
end

-- Cancels one auction. A cancel that costs money needs a second press on
-- the same auction (the cost is shown first, as Blizzard's popup does).
function A.CancelRow(r)
    if ns.dead then return ns.DeadNotice() end
    if not ahOpen() then return ns.Print("open the auction house to cancel auctions.") end
    if not r or not r.auctionID or r.status ~= "active" then return end
    local id = r.auctionID
    if state.cancelling[id] then return end
    if not C_AuctionHouse.CanCancelAuction(id) then
        return ns.Print("%s can't be cancelled right now.", displayName(r))
    end
    local cost = cancelCost(id)
    if cost == nil then
        return ns.Print("could not read the cancel cost of %s; nothing was cancelled.", displayName(r))
    end
    if cost > 0 and state.armed ~= id then
        state.armed = id
        renderIfShown()
        return ns.Print("cancelling %s costs %s. Press again to confirm.", displayName(r), money(cost, { style = "letters" }))
    end
    state.armed = nil
    state.cancelling[id] = true
    C_AuctionHouse.CancelAuction(id)   -- restricted: one call, inside this press
    if ns.Ledger and type(ns.Ledger.Expect) == "function" then ns.Ledger.Expect("ahCancel", { copper = cost, itemID = r.itemID, qty = r.qty }) end
    rebuild()
    renderIfShown()
end

function A.CancelNext()
    if ns.dead then return ns.DeadNotice() end
    if not ahOpen() then return ns.Print("open the auction house to cancel auctions.") end
    -- A pending paid cancel is confirmed first.
    if state.armed then
        for _, r in ipairs(state.rows) do
            if r.auctionID == state.armed then return A.CancelRow(r) end
        end
        state.armed = nil
    end
    local r = nextUndercut()
    if not r then return ns.Print("none of your auctions are undercut.") end
    A.CancelRow(r)
end

-- A post we just sent: shown at once, then a debounced owned query.
local function addOptimistic(itemID, qty, each, r)
    if not itemID or not qty or qty < 1 then return end
    state.optimistic[#state.optimistic + 1] = { itemID = itemID, qty = qty, each = each, at = time(),
        clock = GetTime(), name = r and r.name, icon = r and r.icon, quality = r and r.quality, link = r and r.link }
    rebuild()
    renderIfBuilt()
    requeryOwned()
end

local function finishRepost(p)
    if ns.Ledger and type(ns.Ledger.Expect) == "function" then ns.Ledger.Expect("ahDeposit", { itemID = p.row and p.row.itemID, qty = p.qty }) end
    local e = p.row and p.row.entry
    if e then
        e.qty = (e.qty or 0) - p.qty
        if e.qty <= 0 then removeExpired(e) end
    end
    if p.row then addOptimistic(p.row.itemID, p.qty, p.price, p.row) end
    -- The post's result comes later; the line says "posting", not "posted".
    ns.Print("posting %s x%d at %s each.", displayName(p.row), p.qty, money(p.price, { style = "letters" }))
    save()
    rebuild()
    renderIfShown()
end

-- Reposts one expired row from your bags at your last price each.
function A.RepostRow(r)
    if ns.dead then return ns.DeadNotice() end
    if not ahOpen() then return ns.Print("open the auction house to repost.") end
    if not r or r.status ~= "expired" then return end
    if not r.slot then return ns.Print("%s is not in your bags yet. Collect it from your mail first.", displayName(r)) end
    if not r.each or r.each <= 0 then return ns.Print("no price for %s; post it from Sell.", displayName(r)) end
    local loc = ItemLocation:CreateFromBagAndSlot(r.slot.bag, r.slot.slot)
    if not (loc and loc:IsValid() and C_AuctionHouse.IsSellItemValid(loc, false)) then
        return ns.Print("%s can't be posted from that bag slot.", displayName(r))
    end
    local avail = num(C_AuctionHouse.GetAvailablePostCount(loc)) or 0
    local qty = math.min(r.qty, avail)
    if qty < 1 then return ns.Print("%s is not in your bags.", displayName(r)) end
    if not C_AuctionHouse.IsThrottledMessageSystemReady() then
        return ns.Print("the auction house is busy. Press again in a moment.")
    end
    local status = C_AuctionHouse.GetItemCommodityStatus(loc)
    if ns.IsSecret(status) or status == nil or status == CS.Unknown then
        return ns.Print("item data for %s is still loading. Press again.", displayName(r))
    end
    local commodity = (status == CS.Commodity)
    -- Same coin rule as Sell. Per unit for both calls: Blizzard's item sell
    -- frame also passes a per-unit buyout with the quantity (T4).
    local price = Rules.RoundPrice(math.floor(r.each), "up")
    local p = { loc = loc, dur = REPOST_DURATION, qty = qty, price = price, commodity = commodity, row = r }
    local needsConfirm
    -- Restricted: one call, inside this press. Prices are per unit (T4).
    if commodity then
        needsConfirm = C_AuctionHouse.PostCommodity(loc, REPOST_DURATION, qty, price)
    else
        needsConfirm = C_AuctionHouse.PostItem(loc, REPOST_DURATION, qty, nil, price)
    end
    if needsConfirm then
        state.pendingPost = p
        renderIfShown()
        return ns.Print("the game asks you to confirm posting %s: press Repost again.", displayName(r))
    end
    finishRepost(p)
end

function A.RepostNext()
    if ns.dead then return ns.DeadNotice() end
    if not ahOpen() then return ns.Print("open the auction house to repost.") end
    local p = state.pendingPost
    if p then
        if not C_AuctionHouse.IsThrottledMessageSystemReady() then
            return ns.Print("the auction house is busy. Press again in a moment.")
        end
        state.pendingPost = nil
        -- The stack may have moved since the first press.
        if not (p.loc and p.loc:IsValid() and C_AuctionHouse.IsSellItemValid(p.loc, false)) then
            rebuild()
            renderIfShown()
            return ns.Print("%s moved; press Repost again.", displayName(p.row))
        end
        -- Restricted: the confirm is this press's one call.
        if p.commodity then
            C_AuctionHouse.ConfirmPostCommodity(p.loc, p.dur, p.qty, p.price)
        else
            C_AuctionHouse.ConfirmPostItem(p.loc, p.dur, p.qty, nil, p.price)
        end
        return finishRepost(p)
    end
    local r = nextExpired()
    if not r then
        return ns.Print("nothing to repost: expired items show up here once they are back in your bags.")
    end
    A.RepostRow(r)
end

-- Sends a fresh owned-auctions query (the Refresh button).
function A.Refresh()
    if ns.dead then return ns.DeadNotice() end
    if not queryOwned() then return ns.Print("open the auction house to refresh your auctions.") end
    state.cancelling = {}
    state.armed = nil
end

---------------------------------------------------------------------------
-- The page
---------------------------------------------------------------------------

local function makeTile(parent, label)
    local t = UI.Panel(parent, { bg = "panel", border = "line" })
    t.esLabel = UI.Label(t, label)
    t.esLabel:SetPoint("TOPLEFT", t, "TOPLEFT", 12, -10)
    t.esNum = UI.Text(t, "big", "text")
    t.esNum:SetPoint("BOTTOMLEFT", t, "BOTTOMLEFT", 12, 9)
    t.esSub = UI.Text(t, "small", "textDim")
    t.esSub:SetPoint("BOTTOMLEFT", t.esNum, "BOTTOMRIGHT", 8, 2)
    t.esSub:SetPoint("RIGHT", t, "RIGHT", -10, 0)
    return t
end

local function rowAction(btn)
    local row = btn.esRow
    local r = row and row.esItem
    if not r then return end
    if r.status == "active" then
        A.CancelRow(r)
    elseif state.pendingPost and state.pendingPost.row and state.pendingPost.row.entry == r.entry then
        A.RepostNext()   -- this row is waiting for its confirm press
    else
        A.RepostRow(r)
    end
end

local function createRow(row)
    local cells = {}
    cells.name = CreateFrame("Frame", nil, row)
    cells.name:SetHeight(ROW_HEIGHT)
    cells.icon = UI.ItemIcon(cells.name, 22)
    cells.icon:SetPoint("LEFT", cells.name, "LEFT", 0, 0)
    cells.label = UI.Text(cells.name, "body", "text")
    cells.label:SetPoint("LEFT", cells.icon, "RIGHT", 8, 0)
    cells.label:SetPoint("RIGHT", cells.name, "RIGHT", 0, 0)
    cells.qty = UI.Text(row, "number", "text2")
    cells.mine = UI.Money(row)
    cells.other = UI.Money(row)
    cells.time = UI.Text(row, "small", "textDim")
    cells.status = CreateFrame("Frame", nil, row)
    cells.status:SetHeight(ROW_HEIGHT)
    cells.pill = UI.Pill(cells.status, "", "neutral")
    cells.pill:SetPoint("LEFT", cells.status, "LEFT", 0, 0)
    cells.act = UI.Button(cells.status, "Cancel", function(self) rowAction(self) end, { height = 22, role = "small" })
    cells.act:SetPoint("RIGHT", cells.status, "RIGHT", 0, 0)
    cells.act.esRow = row
    UI.AttachTooltip(cells.act, function(self)
        local r = self.esRow and self.esRow.esItem
        if not r then return nil end
        return r.status == "active" and "Cancel this auction" or "Repost this item"
    end, function(self)
        local r = self.esRow and self.esRow.esItem
        if not r then return nil end
        if r.status == "active" then
            return "One cancel per press. The game keeps the deposit."
        end
        return string.format("Posts it again at your last price each, %s.", durationLabel(REPOST_DURATION))
    end)
    UI.PlaceColumns(row, COLS, {
        name = cells.name, qty = cells.qty, mine = cells.mine, other = cells.other,
        time = cells.time, status = cells.status,
    }, COL_OPTS)
    row.esCells = cells
end

local function updateRow(row, r)
    local c = row.esCells
    local now = time()
    c.icon:SetItem(r.icon, r.quality)
    c.label:SetText(displayName(r))
    c.qty:SetText(tostring(r.qty))
    c.mine:SetMoney(r.each)
    local act, actLabel, actOn = false, nil, true
    if r.optimistic then
        c.other:SetMoney(r.cheapest)
        c.other.esColor = "text"
        c.time:SetText("new")
        c.pill:SetPill("Just posted", "accent")
    elseif r.status == "active" then
        c.other:SetMoney(r.cheapest)
        c.other.esColor = r.undercut and "warn" or "text"
        c.time:SetText(timeLeftText(r, now))
        if r.auctionID and state.cancelling[r.auctionID] then
            c.pill:SetPill("Cancelling", "neutral")
        elseif r.undercut then
            c.pill:SetPill("Undercut", "warn")
            act = true
            actLabel = (state.armed == r.auctionID) and "Confirm" or "Cancel"
            actOn = ahOpen() and r.auctionID ~= nil
        elseif not r.each then
            c.pill:SetPill("Bid only", "neutral")
        elseif r.known then
            c.pill:SetPill("You are cheapest", "good")
        else
            c.pill:SetPill("No price yet", "neutral")
        end
    elseif r.status == "sold" then
        c.other:SetMoney(r.received)
        c.other.esColor = "good"
        c.time:SetText(r.soldAt and date("%H:%M", r.soldAt) or "-")
        c.pill:SetPill("Sold · in mail", "accent")
    else
        c.other:SetMoney(r.cheapest)
        c.other.esColor = "text"
        c.time:SetText(r.slot and "In your bags" or "In your mail")
        c.pill:SetPill("Expired", "neutral")
        act = true
        actLabel = (state.pendingPost and state.pendingPost.row and state.pendingPost.row.entry == r.entry)
            and "Confirm" or "Repost"
        actOn = ahOpen() and r.slot ~= nil and r.each ~= nil
    end
    Theme.TextColor(c.other, c.other.esColor)
    c.act:SetShown(act)
    if act then
        c.act:SetLabel(actLabel)
        c.act:SetEnabled(actOn)
    end
end

local function buildPage(parent, page)
    ui = {}
    local T = Theme.Get()

    -- Tiles.
    local tiles = CreateFrame("Frame", nil, parent)
    tiles:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    tiles:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, 0)
    tiles:SetHeight(64)
    ui.tiles = {
        listed = makeTile(tiles, "Listed now"),
        undercut = makeTile(tiles, "Undercut"),
        sold = makeTile(tiles, "Sold today"),
        expired = makeTile(tiles, "Expired"),
    }
    local order = { "listed", "undercut", "sold", "expired" }
    local function layoutTiles(width)
        local gap = Theme.Get().gap
        local w = math.max(60, (width - gap * 3) / 4)
        for i, key in ipairs(order) do
            local t = ui.tiles[key]
            t:ClearAllPoints()
            t:SetPoint("TOPLEFT", tiles, "TOPLEFT", (i - 1) * (w + gap), 0)
            t:SetSize(w, 64)
        end
    end
    UI.Script(tiles, "OnSizeChanged", function(self, width) layoutTiles(width) end, "auctions tiles")
    layoutTiles(tiles:GetWidth() > 0 and tiles:GetWidth() or 700)

    -- The card: tabs, actions, next line, table, footer.
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", tiles, "BOTTOMLEFT", 0, -T.gap - 2)
    card:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    ui.card = card

    ui.tabs = UI.Segmented(card, {
        { value = "active", label = "Active" },
        { value = "sold", label = "Sold today" },
        { value = "expired", label = "Expired" },
    }, function(value)
        state.tab = value
        if ui.list then ui.list:ScrollToIndex(1) end
        render()
    end, { value = state.tab })
    ui.tabs:SetPoint("TOPLEFT", card, "TOPLEFT", 12, -12)

    ui.action = UI.Button(card, "Cancel next undercut", function()
        if state.tab == "active" then A.CancelNext() elseif state.tab == "expired" then A.RepostNext() end
    end, { kind = "primary" })
    ui.action:SetPoint("TOPRIGHT", card, "TOPRIGHT", -12, -12)
    UI.AttachTooltip(ui.action, function()
        return state.tab == "active" and "Cancel next undercut" or "Repost next expired"
    end, "One auction per press. You can bind a key to it in the game's Key Bindings, under EmberSoul Coffers.")

    ui.refresh = UI.Button(card, "Refresh", function() A.Refresh() end, { kind = "ghost",
        tooltip = "Refresh your auctions", tooltipBody = "Asks the auction house for your list again." })
    ui.refresh:SetPoint("RIGHT", ui.action, "LEFT", -8, 0)

    -- Extension point: the mailbox helper (chunk 3) provides ns.Mail.Open.
    ui.mail = UI.Button(card, "Collect from mailbox", function()
        if ns.Mail and ns.Mail.Open then ns.Mail.Open() end
    end, { kind = "normal" })
    ui.mail:SetPoint("TOPRIGHT", card, "TOPRIGHT", -12, -12)
    ui.mail:Hide()

    -- The "Next: ..." line wraps onto a second line in a narrow window (the
    -- table below moves down with it); past two lines it shows "..." and
    -- the full text on hover.
    ui.next = UI.Text(card, "small", "textDim", { wrap = true, justifyV = "TOP" })
    ui.next:SetMaxLines(2)
    ui.next:SetPoint("TOPLEFT", ui.tabs, "BOTTOMLEFT", 2, -8)
    ui.next:SetPoint("RIGHT", card, "RIGHT", -12, 0)
    if UI.TruncTooltip then
        local hover = CreateFrame("Frame", nil, card)
        hover:SetAllPoints(ui.next)
        hover:EnableMouse(true)
        UI.TruncTooltip(ui.next, hover)
    end

    ui.header = UI.HeaderRow(card, COLS, nil, COL_OPTS)
    ui.header:SetPoint("TOPLEFT", ui.next, "BOTTOMLEFT", -13, -8)
    ui.header:SetPoint("RIGHT", card, "RIGHT", -1, 0)

    ui.footLeft = UI.Text(card, "small", "textDim")
    ui.footLeft:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 12, 9)
    ui.footRight = UI.Text(card, "small", "textDim", { justify = "RIGHT",
        text = "Each cancel or repost is one press. The game keeps the deposit on a cancel." })
    ui.footRight:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -12, 9)
    ui.footRight:SetPoint("BOTTOMLEFT", ui.footLeft, "BOTTOMRIGHT", 16, 0) -- never runs into the count

    ui.list = UI.ScrollList(card, {
        rowHeight = ROW_HEIGHT,
        createRow = createRow,
        updateRow = updateRow,
        onEnter = function(r, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            if r.link then GameTooltip:SetHyperlink(r.link) else GameTooltip:SetItemByID(r.itemID) end
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    ui.list:SetPoint("TOPLEFT", ui.header, "BOTTOMLEFT", 0, 0)
    ui.list:SetPoint("RIGHT", card, "RIGHT", -1, 0)
    ui.list:SetPoint("BOTTOM", ui.footLeft, "TOP", 0, 8)

    -- Money markup in the tile texts bakes in coin colours: redraw them on
    -- theme changes (cheap; no frames are made here). Registered on the bare
    -- tiles frame: the card keeps its own backdrop paint.
    Theme.Register(tiles, function() if ui and ui.list then renderTiles() end end)
    page.ui = ui
end

local EMPTY = {
    active = { "No auctions listed", "Post something from Sell, or visit an auctioneer to load your list." },
    sold = { "Nothing sold yet", "Sold auctions show here until the gold reaches your mail." },
    expired = { "Nothing expired", "Auctions that time out show here. Collect them from your mail, then repost them from here." },
}

local function setTile(t, number, sub, color)
    t.esNum:SetText(tostring(number))
    Theme.TextColor(t.esNum, color or "text")
    t.esSub:SetText(sub or "")
end

local function nextLine(n)
    local open = ahOpen()
    if not open then
        if state.loadedAt then
            return "Visit an auctioneer to act on these. Saved from " .. date("%H:%M", state.loadedAt) .. "."
        end
        return "Visit an auctioneer to load your auctions."
    end
    if state.tab == "active" then
        if state.armed then
            for _, r in ipairs(state.rows) do
                if r.auctionID == state.armed then
                    return string.format("Cancelling %s x%d costs %s. Press again to confirm.",
                        displayName(r), r.qty, money(cancelCost(r.auctionID)))
                end
            end
        end
        local r = nextUndercut()
        if not r then
            if not state.visitQueried then
                return weOwnAH() and "Loading your auctions..."
                    or "Your auctions load when the auction house window lists them."
            end
            return "None of your auctions are undercut."
        end
        return string.format("Next: %s x%d at %s each · cheapest now %s · cancel costs %s",
            displayName(r), r.qty, money(r.each), money(r.cheapest), money(cancelCost(r.auctionID)))
    elseif state.tab == "expired" then
        local p = state.pendingPost
        if p then
            return string.format("Confirm posting %s x%d at %s each: press Repost again.",
                displayName(p.row), p.qty, money(p.price))
        end
        local r = nextExpired()
        if not r then
            if n.expired > 0 then return "Your expired items are still in the mail. Collect them, then repost." end
            return "Nothing to repost."
        end
        local deposit
        local loc = ItemLocation:CreateFromBagAndSlot(r.slot.bag, r.slot.slot)
        local ok, d = pcall(function()
            if C_AuctionHouse.GetItemCommodityStatus(loc) == Enum.ItemCommodityStatus.Commodity then
                return C_AuctionHouse.CalculateCommodityDeposit(r.itemID, REPOST_DURATION, r.qty)
            end
            return C_AuctionHouse.CalculateItemDeposit(loc, REPOST_DURATION, r.qty)
        end)
        if ok then deposit = num(d) end
        return string.format("Next: %s x%d at %s each (your last price) · %s · deposit %s",
            displayName(r), r.qty, money(r.each), durationLabel(REPOST_DURATION), money(deposit))
    end
    return string.format("Sold auctions pay out by mail, after the %d%% cut%s.", cutPct(),
        Data.Get("ahCutMeasured") and "" or " (estimated)")
end

renderTiles = function()
    if not ui then return end
    local n = state.counts
    setTile(ui.tiles.listed, n.active, "worth " .. money(n.worth, { goldOnly = true }))
    setTile(ui.tiles.undercut, n.undercut, n.undercut > 0 and "someone is cheaper" or "none right now",
        n.undercut > 0 and "warn" or "text")
    setTile(ui.tiles.sold, n.sold, money(n.soldValue, { goldOnly = true }) .. " after the cut")
    setTile(ui.tiles.expired, n.expired, n.inBags > 0 and (n.inBags .. " in your bags") or "back in your mail")
end

render = function()
    if not ui then return end
    local n = state.counts
    local open = ahOpen()

    renderTiles()

    ui.tabs:SetItems({
        { value = "active", label = "Active  " .. n.active },
        { value = "sold", label = "Sold today  " .. n.sold },
        { value = "expired", label = "Expired  " .. n.expired },
    })
    ui.tabs:SetValue(state.tab)

    -- Toolbar.
    local tab = state.tab
    if tab == "active" then
        ui.action:Show()
        ui.action:SetLabel(state.armed and "Confirm cancel" or ("Cancel next undercut (" .. n.undercut .. ")"))
        ui.action:SetEnabled(open and (state.armed ~= nil or nextUndercut() ~= nil))
        ui.mail:Hide()
    elseif tab == "expired" then
        ui.action:Show()
        ui.action:SetLabel(state.pendingPost and "Confirm repost" or ("Repost next expired (" .. n.inBags .. ")"))
        ui.action:SetEnabled(open and (state.pendingPost ~= nil or nextExpired() ~= nil))
        ui.mail:Hide()
    else
        ui.action:Hide()
        ui.mail:SetShown(ns.Mail ~= nil and ns.Mail.Open ~= nil)
    end
    ui.refresh:ClearAllPoints()
    if ui.action:IsShown() then
        ui.refresh:SetPoint("RIGHT", ui.action, "LEFT", -8, 0)
    elseif ui.mail:IsShown() then
        ui.refresh:SetPoint("RIGHT", ui.mail, "LEFT", -8, 0)
    else
        ui.refresh:SetPoint("TOPRIGHT", ui.card, "TOPRIGHT", -12, -12)
    end
    ui.refresh:SetEnabled(open)
    ui.next:SetText(nextLine(n))

    -- Column titles for this tab.
    local cells = ui.header.esCells
    if cells then
        if cells.other then cells.other.esText:SetText(string.upper(COL4[tab])) end
        if cells.time then cells.time.esText:SetText(string.upper(COL5[tab])) end
    end

    local rows = A.GetRows(tab)
    local e = EMPTY[tab]
    ui.list:SetEmpty(e[1], e[2])
    ui.list:SetItems(rows)

    if tab == "active" then
        ui.footLeft:SetText(string.format("%d listed · %d undercut", n.active, n.undercut))
    elseif tab == "sold" then
        ui.footLeft:SetText(string.format("%d sold · after the %d%% cut", n.sold, cutPct()))
    else
        ui.footLeft:SetText(string.format("%d came back · %d in your bags", n.expired, n.inBags))
    end
end

if ns.Window.RegisterPage then
    pageObj = ns.Window.RegisterPage("auctions", {
        title = "My auctions",
        order = 30,
        navGroup = "ah",
        build = buildPage,
        onShow = function()
            ns.On("GET_ITEM_INFO_RECEIVED", A.OnItemInfo, "auctions item info")
            rebuild()
            render()
        end,
        onHide = function()
            ns.Off("GET_ITEM_INFO_RECEIVED", A.OnItemInfo)
        end,
    })
end

-- Item names arrive late on a fresh cache: redraw once they settle.
function A.OnItemInfo()
    ns.Debounce("auctions item info", 0.3, function()
        rebuild()
        renderIfShown()
    end, "auctions item info")
end

---------------------------------------------------------------------------
-- Lifecycle and signals
---------------------------------------------------------------------------

ns.Listen("PlayerReady", function()
    loadSaved()
    rebuild()
    -- Key-binding buttons (contract 7.6). A key press clicks them.
    UI.KeyButton("EmberSoulCoffersCancelNextButton", function() A.CancelNext() end)
    UI.KeyButton("EmberSoulCoffersRepostNextButton", function() A.RepostNext() end)
end, "auctions ready")

ns.Listen("MarketChanged", function()
    loadSaved()
    rebuild()
    renderIfShown()
end, "auctions market")

ns.Listen("AHOpened", function()
    state.searched, state.alerted, state.others, state.pending = {}, {}, {}, {}
    state.alertQueue = {}
    state.armed, state.pendingPost = nil, nil
    state.visitQueried = false
    if weOwnAH() then queryOwned() end
    refreshAll()
end, "auctions ah open")

ns.Listen("AHClosed", function()
    state.armed, state.pendingPost = nil, nil
    state.pending = {}
    rebuild()
    renderIfShown()
end, "auctions ah closed")

-- Sell's posts (AH/Sell.lua fires this right after its post or confirm call).
ns.Listen("SellPosted", function(p)
    if type(p) ~= "table" then return end
    addOptimistic(p.itemID, p.qty, p.each, p)
end, "auctions sell posted")

ns.Listen("PricesUpdated", function()
    if #state.rows == 0 then return end
    ns.Debounce("auctions prices", 0.5, refreshAll, "auctions prices")
end, "auctions prices")

ns.Listen("InventoryChanged", function()
    if #state.expired == 0 then return end
    ns.Debounce("auctions bags", 0.5, function() rebuild(); renderIfShown() end, "auctions bags")
end, "auctions bags")

ns.Listen("SettingsChanged", function(path)
    if path == "ahCutPct" or path == "ahCutMeasured" then
        rebuild()
        renderIfShown()
    end
end, "auctions settings")

---------------------------------------------------------------------------
-- Probe (read-only: no queries, posts or cancels)
---------------------------------------------------------------------------

ns.Probe.Register("auctions", function(add)
    local n = state.counts
    add("page registered: %s; AH open: %s; we own the AH: %s", tostring(pageObj ~= nil),
        tostring(ahOpen()), tostring(weOwnAH() and true or false))
    add("owned list read this session: %s (%d rows, at %s)", tostring(state.live ~= nil),
        state.live and #state.live or 0, state.loadedAt and date("%H:%M:%S", state.loadedAt) or "-")
    add("listed %d, undercut %d, sold %d, expired %d (%d in bags)", n.active, n.undercut, n.sold, n.expired, n.inBags)
    local sample = state.live and state.live[1]
    if sample then
        add("first owned: item %s qty %s each %s status %s timeLeftSeconds-based end %s (T4)",
            tostring(sample.itemID), tostring(sample.qty), tostring(sample.each), sample.status,
            sample.endsAt and date("%H:%M", sample.endsAt) or "-")
    end
    local checks = 0
    for _ in pairs(state.others) do checks = checks + 1 end
    add("price checks answered this visit: %d; queue present: %s", checks, tostring(ns.Scan.Enqueue ~= nil))
    add("key buttons: cancel %s, repost %s (T10)",
        tostring(_G.EmberSoulCoffersCancelNextButton ~= nil), tostring(_G.EmberSoulCoffersRepostNextButton ~= nil))
    add("CancelAuction/PostItem run from our presses only: press Cancel next undercut and Repost next expired (T3)")
    add("saving end times: %s (needs approval)", tostring(SAVE_END_TIME))
    add("just-posted rows: %d; last owned query sent: %s", #state.optimistic,
        state.querySentAt and date("%H:%M:%S", state.querySentAt) or "-")
end)
