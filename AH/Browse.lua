-- EmberSoul Coffers: Auction House, Browse and buy (GPL-3.0, see Core.lua).
--
-- The Browse page (mockup Browse.dc.html): a search with filters (Deals
-- only, Usable by me, level range, category), a results table (listed,
-- lowest each, usual price, % vs usual) and a detail pane (14-day chart,
-- ~sells per day, you own, quantity, average each, Bid and Buy now).
--
-- Buying is one press per call, always directly inside our button's click:
--   * Items: Buy now buys the cheapest listing (PlaceBid with its buyout).
--     After it lands, the next press buys the next listing.
--   * Commodities: the first press asks for a quote
--     (StartCommoditiesPurchase), the second press confirms it
--     (ConfirmCommoditiesPurchase).
--   * Bid places the minimum bid on the cheapest listing (PlaceBid).
--   * The price is checked again at the moment of the press; anything above
--     120% of the usual price needs one more press first.
-- Queries (browse, listings, more results) go through the search queue
-- (ns.Scan.Enqueue) and only start from a player action.
--
-- Shopping list (chunk 2): the "Shopping list" chip swaps the results card
-- for the shopping panel (built by AH/Shopping.lua into the same spot).
-- Its Buy next uses this page's own buy path: Browse.ShopStep runs one step
-- per press for the next item (select and look up, then Buy now, or quote
-- then confirm for commodities), with the same price re-check and 120% ask.
-- Every buy that lands fires ShoppingBought(itemID, qty).

local ADDON, ns = ...
local AH, UI, Theme, Data = ns.AH, ns.UI, ns.Theme, ns.Data
local Prices, Inv, Scan, Window = ns.Prices, ns.Inv, ns.Scan, ns.Window

AH.Browse = AH.Browse or {}
local Browse = AH.Browse

local HIGH_ASK = 1.20      -- above this share of the usual price, ask twice
local DEAL = 0.95          -- "Deals only": at least 5% under usual
local ASK_SECONDS = 10     -- how long a "press again" stays armed
local REPLY_SECONDS = 10   -- how long we wait for the AH to answer a buy
local DETAIL_WIDTH = 270
local ROW_HEIGHT = 34

-- Fixed columns are sized to their content (a count, a g/s/c price, a
-- "+12%" pill); header labels are kept short (a column is never narrower
-- than its label plus the sort arrow, see UI.HeaderRow). The
-- item cell (icon + name) takes the rest, at least minWidth: in a small
-- window the price columns give up a little width first, but keep room
-- for a full "12g 34s 56c" price.
local COLUMNS = {
    { key = "name", label = "Item", width = "fill", minWidth = 120 },
    { key = "lvl", label = "Lvl", width = 30, justify = "RIGHT", sortable = true },
    { key = "listed", label = "Listed", width = 48, justify = "RIGHT", sortable = true },
    { key = "lowest", label = "Lowest", width = 84, minWidth = 72, justify = "RIGHT", sortable = true },
    { key = "usual", label = "Usual", width = 84, minWidth = 72, justify = "RIGHT", sortable = true },
    { key = "pct", label = "vs usual", width = 60, justify = "RIGHT", sortable = true },
}
local COLUMN_OPTS = { padLeft = 10, padRight = 8, gap = 8 }
-- The same columns without Lvl (the same column tables, so header label
-- widths carry over): used when the list is too narrow to keep the Item
-- column at its minWidth with Lvl shown (fitLvl below).
local COLUMNS_NO_LVL = {}
for _, col in ipairs(COLUMNS) do
    if col.key ~= "lvl" then COLUMNS_NO_LVL[#COLUMNS_NO_LVL + 1] = col end
end

-- Quality filters sent with every browse query (the game's own defaults:
-- every quality on). Only names that exist in this client's enum are used.
local QUALITY_FILTERS = { "PoorQuality", "CommonQuality", "UncommonQuality", "RareQuality",
                          "EpicQuality", "LegendaryQuality", "ArtifactQuality" }

-- Level range: presets (rows of chips in the level popover) and a custom
-- Min - Max pair. The range lives in S.lvMin / S.lvMax / S.lvMine for the
-- session. Query fields minLevel / maxLevel: V-doc AuctionHouseBrowseQuery
-- (AuctionHouseDocumentation.lua); 0 means no limit, as the game's own
-- search bar sends it (Blizzard_AuctionHouseSearchBar.lua / AuctionHouseFrame.lua:818).
local MAX_LEVEL = 60
local DASH = "\226\128\147" -- en dash
local LEVELS = {
    { { label = "Any level" }, { label = "Up to my level", mine = true } },
    { { label = "1" .. DASH .. "10", min = 1, max = 10 }, { label = "11" .. DASH .. "20", min = 11, max = 20 },
      { label = "21" .. DASH .. "30", min = 21, max = 30 } },
    { { label = "31" .. DASH .. "40", min = 31, max = 40 }, { label = "41" .. DASH .. "50", min = 41, max = 50 },
      { label = "51" .. DASH .. "60", min = 51, max = 60 } },
}

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local S = {
    page = nil,           -- our page object (Window.RegisterPage)
    raw = {},             -- BrowseResultInfo from our last search
    rows = {},            -- one row per item key
    byKey = {},           -- rows by key string (to add a further page)
    shown = {},           -- rows after Deals only + sort
    sent = false,         -- our browse query has been sent this AH visit
    awaiting = false,     -- waiting for our results
    failed = false,
    searched = false,     -- a search has run this AH visit
    searchHandle = nil,
    lookupHandle = nil,   -- queued listing search for the selection
    text = "",
    usable = false,
    lvMin = nil,          -- level range: lowest required level (nil = no limit)
    lvMax = nil,          -- ...highest (nil = no limit)
    lvMine = false,       -- "Up to my level"
    reqAsked = {},        -- itemIDs whose item data we asked for (Lvl column), once per session
    reqPending = {},      -- ...still waiting for an answer
    reqHooked = false,    -- the item data events are registered
    category = nil,       -- { label, filters, implicit } or nil for all
    deals = false,
    sortKey = nil, sortAsc = true,
    prevSortKey = nil, prevSortAsc = true, -- the sort before the current one (Lvl hiding falls back to it)
    lvlShown = true,      -- the Lvl column fits (fitLvl)
    listRows = {},        -- every list row built (to re-place their columns)
    sel = nil,            -- selected row
    listings = nil,       -- listings of the selected item (items or commodities)
    listingsFull = true,
    lookup = false,       -- a listing search for the selection is out
    lookupTimedOut = nil, -- itemID whose listing search got no answer (Buy next skips it)
    target = nil,         -- items: the cheapest listing we would buy
    qty = 1,              -- commodities: quantity on the stepper
    status = nil,         -- one-line message in the detail pane
    waitingInfo = false,  -- some rows wait for ITEM_KEY_ITEM_INFO_RECEIVED
    shopping = false,     -- the shopping panel shows instead of the results
    quietUntil = 0,       -- GetTime(): browse results before this are not ours (shopping key search)
}

-- The buy in progress (one at a time).
local B = {
    stage = "idle",       -- idle | quoting | quoted | buying
    kind = nil,           -- "item" | "bid" | "commodity"
    askFor = nil,         -- the extra 120% press was made on: "buy" | "bid" | "commodity"
    askID = nil,          -- ...for this auctionID (items) or itemID (commodities)
    askEach = nil,        -- ...at this price each or lower
    askTimer = nil,
    replyTimer = nil,
    quoteTimer = nil,
}

local d = {} -- detail pane widgets

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function isOpen() return AH.IsOpen and AH.IsOpen() or false end

local function count(n)
    if n == nil then return "-" end
    if BreakUpLargeNumbers then return BreakUpLargeNumbers(n) end
    return tostring(n)
end

local function money(c) return UI.FormatMoney(c) end

local function keyString(k)
    return (k.itemID or 0) .. ":" .. (k.itemLevel or 0) .. ":" .. (k.itemSuffix or 0) .. ":" .. (k.battlePetSpeciesID or 0)
end

-- Rounded percent of price against usual, or nil.
local function pctOf(each, usual)
    if not each or not usual or usual <= 0 then return nil end
    return math.floor((each - usual) / usual * 100 + 0.5)
end

local function pctText(p)
    if not p then return "-" end
    if p > 0 then return "+" .. p .. "%" end
    return p .. "%"
end

local function isHigh(each, usual)
    return each and usual and usual > 0 and each > usual * HIGH_ASK
end

-- Player's gold, or nil if it cannot be read (then the server decides).
local function myMoney()
    local m = GetMoney()
    if ns.IsSecret(m) or m == nil then return nil end
    return m
end

local qualityColors = {}
local function qualityColor(q)
    if q == nil then return nil end
    local c = qualityColors[q]
    if not c and C_Item and C_Item.GetItemQualityColor then
        local r, g, b = C_Item.GetItemQualityColor(q)
        if r then
            c = { r = r, g = g, b = b, a = 1 }
            qualityColors[q] = c
        end
    end
    return c
end

-- Through the search queue (Scan). Without it, send only when the
-- throttled system is ready.
local function send(fn, label)
    if Scan.Enqueue then return Scan.Enqueue(fn, label) end
    if C_AuctionHouse.IsThrottledMessageSystemReady() then fn() end
end

local function cancelHandle(h)
    if type(h) == "table" and type(h.Cancel) == "function" then h:Cancel() end
end

local function sortsByPrice()
    return {
        { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false },
        { sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false },
    }
end

---------------------------------------------------------------------------
-- Rows from browse results
---------------------------------------------------------------------------

local updateList, updateDetail, updateBuy, applyView -- forward
local fitLvl -- forward (the Lvl column, below)

-- Required level for the Lvl column: itemMinLevel, the 5th return of
-- C_Item.GetItemInfo (V-doc ItemDocumentation.lua GetItemInfo). 0 means no
-- requirement. nil while the item is not cached.
local function readReq(r)
    local ok, name, _, _, _, minLevel = pcall(C_Item.GetItemInfo, r.itemID)
    if not ok or not name or ns.IsSecret(minLevel) or type(minLevel) ~= "number" then return false end
    r.req = minLevel
    return true
end

-- Item data arrived (GET_ITEM_INFO_RECEIVED / ITEM_DATA_LOAD_RESULT, V-doc
-- ItemDocumentation.lua, payload itemID, success): re-read the levels once
-- the answers settle. The events stay registered only while we wait.
local onReqInfo
local function refreshReq()
    for _, r in ipairs(S.rows) do
        if r.req == nil then readReq(r) end
    end
    if S.sel and S.sel.req == nil then readReq(S.sel) end
    if S.sortKey == "lvl" then applyView() end
    if updateList then updateList() end
end
onReqInfo = function(_, itemID, success)
    if not itemID or not S.reqPending[itemID] then return end
    S.reqPending[itemID] = nil
    if not next(S.reqPending) and S.reqHooked then
        S.reqHooked = false
        ns.Off("GET_ITEM_INFO_RECEIVED", onReqInfo)
        ns.Off("ITEM_DATA_LOAD_RESULT", onReqInfo)
    end
    if success == false then return end -- bad or removed id: stays "-"
    ns.Debounce("browse req level", 0.3, refreshReq, "browse req level")
end

-- Asks the client for an item's data, once per session per item.
local function wantReq(itemID)
    if not itemID or S.reqAsked[itemID] then return end
    S.reqAsked[itemID] = true
    S.reqPending[itemID] = true
    if not S.reqHooked then
        S.reqHooked = true
        ns.On("GET_ITEM_INFO_RECEIVED", onReqInfo, "browse req level")
        ns.On("ITEM_DATA_LOAD_RESULT", onReqInfo, "browse req level")
    end
    if C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, itemID) end
end

-- Fills name, quality, icon, kind, usual price and % from the caches.
local function fillRow(r)
    local info = C_AuctionHouse.GetItemKeyInfo(r.key)
    if info then
        r.name, r.quality, r.icon = info.itemName, info.quality, info.iconFileID
        r.isCommodity, r.isEquipment = info.isCommodity, info.isEquipment
        r.loaded = true
    else
        r.loaded = false
        S.waitingInfo = true
    end
    local _, _, subType, _, icon = C_Item.GetItemInfoInstant(r.itemID)
    r.subType = subType
    r.icon = r.icon or icon
    r.stack = select(8, C_Item.GetItemInfo(r.itemID))
    -- minPrice is a price per unit for commodities and for items that do not
    -- stack. For stackable non-commodity items it may be a whole listing's
    -- price, so we do not compare it with the usual price.
    -- UNVERIFIED (T4/T8): browse minPrice for stackable items.
    r.unitOK = (r.isCommodity or r.isEquipment or r.stack == 1) and true or false
    r.usual = call(Prices, "GetUsual", r.itemID)
    r.pct = r.unitOK and pctOf(r.min, r.usual) or nil
    if r.req == nil and not readReq(r) then wantReq(r.itemID) end
end

local function makeRow(info)
    local k = info and info.itemKey
    if not k then return nil end
    if ns.AnySecret(k.itemID, info.minPrice, info.totalQuantity) then return nil end
    local r = { key = k, ks = keyString(k), itemID = k.itemID, qty = info.totalQuantity, min = info.minPrice }
    fillRow(r)
    return r
end

local SORTERS = {
    name = function(r) return r.name end,
    -- No requirement (0) sorts as the lowest level; not yet known sorts last.
    lvl = function(r) return r.req end,
    listed = function(r) return r.qty end,
    lowest = function(r) return r.min end,
    usual = function(r) return r.usual end,
    pct = function(r) return r.pct end,
}

applyView = function()
    local shown = {}
    for _, r in ipairs(S.rows) do
        if not S.deals or (r.pct and r.usual and r.min < r.usual * DEAL) then
            shown[#shown + 1] = r
        end
    end
    local get = S.sortKey and SORTERS[S.sortKey]
    if get then
        local asc = S.sortAsc
        table.sort(shown, function(a, b)
            local va, vb = get(a), get(b)
            if va == nil and vb == nil then return a.ks < b.ks end
            if va == nil then return false end   -- unknown values last
            if vb == nil then return true end
            if va == vb then return a.ks < b.ks end
            if asc then return va < vb end
            return va > vb
        end)
    end
    S.shown = shown
end

-- Records unit prices from browse rows we can trust as per-unit.
local function recordRows(rows)
    if not Prices.Record then return end
    call(Prices, "BeginBatch")
    for _, r in ipairs(rows) do
        if r.unitOK and r.min and r.min > 0 then
            Prices.Record(r.itemID, r.min, r.qty)
        end
    end
    call(Prices, "EndBatch")
end

local function rebuildRows(fresh)
    local rows, byKey = {}, {}
    S.waitingInfo = false
    for _, info in ipairs(S.raw) do
        local r = makeRow(info)
        if r and not byKey[r.ks] then
            byKey[r.ks] = r
            rows[#rows + 1] = r
        end
    end
    S.rows, S.byKey = rows, byKey
    if fresh then recordRows(rows) end
    -- Keep the selection pointing at the new row object.
    if S.sel and byKey[S.sel.ks] then
        S.sel = byKey[S.sel.ks]
    end
    applyView()
end

-- A further page of results: build and record only the new rows.
local function appendRows(added)
    local byKey = S.byKey or {}
    S.byKey = byKey
    local new = {}
    for _, info in ipairs(added) do
        local r = makeRow(info)
        if r and not byKey[r.ks] then
            byKey[r.ks] = r
            S.rows[#S.rows + 1] = r
            new[#new + 1] = r
        end
    end
    recordRows(new)
    applyView()
end

---------------------------------------------------------------------------
-- Searching
---------------------------------------------------------------------------

local function buildQuery()
    local filters = {}
    for _, name in ipairs(QUALITY_FILTERS) do
        local v = Enum.AuctionHouseFilter[name]
        if v then filters[#filters + 1] = v end
    end
    if S.usable and Enum.AuctionHouseFilter.UsableOnly then
        filters[#filters + 1] = Enum.AuctionHouseFilter.UsableOnly
    end
    local classFilters = {}
    if S.category then
        for i, f in ipairs(S.category.filters) do
            classFilters[i] = { classID = f.classID, subClassID = f.subClassID, inventoryType = f.inventoryType }
        end
        if S.category.implicit then filters[#filters + 1] = S.category.implicit end
    end
    local q = { searchString = S.text or "", sorts = sortsByPrice(), filters = filters,
                itemClassFilters = classFilters }
    if S.lvMine then
        local mine = UnitLevel("player")
        if mine and not ns.IsSecret(mine) then q.minLevel, q.maxLevel = 0, mine end
    elseif S.lvMin or S.lvMax then
        -- A minimum of 1 sends no lower bound, so items with no level
        -- requirement (thread, cloth, reagents) still show in "1-10".
        local lo = S.lvMin or 0
        if lo <= 1 then lo = 0 end
        q.minLevel, q.maxLevel = lo, S.lvMax or 0
    end
    return q
end

-- Sends a browse search (from a player action only).
function Browse.Search(text)
    if not isOpen() then
        S.status = "Visit an auctioneer to search."
        if updateDetail then updateDetail() end
        return
    end
    if text ~= nil then S.text = text end
    if S.shopping and Browse.ShowShopping then Browse.ShowShopping(false) end
    S.quietUntil = 0
    local query = buildQuery()
    cancelHandle(S.searchHandle)
    S.awaiting, S.failed, S.searched = true, false, true
    S.raw, S.rows, S.shown, S.byKey = {}, {}, {}, {}
    if updateList then updateList() end
    S.searchHandle = send(function()
        if not isOpen() then return end
        S.sent = true
        S.freshSearch = true -- the next full results answer this search
        C_AuctionHouse.SendBrowseQuery(query)
    end, "browse search")
end

-- Re-runs the last search after a filter change, if there was one.
local function researchIfActive()
    if S.searched and isOpen() then Browse.Search() end
end

-- Next page of results (button press).
function Browse.MoreResults()
    if not isOpen() or not S.sent then return end
    if C_AuctionHouse.HasFullBrowseResults() then return end
    S.awaiting = true
    if updateList then updateList() end
    send(function()
        if isOpen() then C_AuctionHouse.RequestMoreBrowseResults() end
    end, "browse more")
end

-- Looks up the selected item's listings (on select or Refresh).
local function lookupListings()
    local r = S.sel
    if not r or not isOpen() then return end
    S.lookup = true
    S.lookupTimedOut = nil
    local key, ks = r.key, r.ks
    -- Only the newest lookup waits in the queue (each one spends throttle).
    cancelHandle(S.lookupHandle)
    S.lookupHandle = send(function()
        if not isOpen() or not S.sel or S.sel.ks ~= ks then return end
        C_AuctionHouse.SendSearchQuery(key, sortsByPrice(), false)
    end, "browse listings")
    -- If no answer comes (dropped query), let Refresh work again.
    if S.lookupTimer then S.lookupTimer:Cancel() end
    S.lookupTimer = ns.NewTimer(REPLY_SECONDS * 2, function()
        S.lookupTimer = nil
        if S.lookup then
            S.lookup = false
            -- Buy next skips this item instead of asking again forever.
            S.lookupTimedOut = S.sel and S.sel.itemID
            if updateBuy then updateBuy() end
        end
    end, "browse lookup timer")
end

---------------------------------------------------------------------------
-- Listings of the selected item
---------------------------------------------------------------------------

-- Items: every listing, cheapest buyout each first; our own skipped as target.
local function readItemListings(key)
    local list = {}
    local n = C_AuctionHouse.GetNumItemSearchResults(key) or 0
    for i = 1, n do
        local info = C_AuctionHouse.GetItemSearchResultInfo(key, i)
        if info and not ns.AnySecret(info.auctionID, info.quantity, info.buyoutAmount, info.minBid, info.bidAmount) then
            local qty = (info.quantity and info.quantity > 0) and info.quantity or 1
            list[#list + 1] = {
                auctionID = info.auctionID, qty = qty,
                -- UNVERIFIED (T4): buyoutAmount is taken as the price of the
                -- whole listing (each = buyout / quantity).
                buyout = info.buyoutAmount, minBid = info.minBid, bid = info.bidAmount,
                each = info.buyoutAmount and (info.buyoutAmount / qty) or nil,
                own = info.containsOwnerItem and true or false,
                timeLeft = info.timeLeft, seconds = info.timeLeftSeconds,
                bidder = info.bidder,
            }
        end
    end
    table.sort(list, function(a, b)
        if a.each == nil then return false end
        if b.each == nil then return true end
        return a.each < b.each
    end)
    return list, C_AuctionHouse.HasFullItemSearchResults(key)
end

-- Commodities: price levels, cheapest first, with our own units taken out.
local function readCommodityListings(itemID)
    local list = {}
    local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
    for i = 1, n do
        local info = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        if info and not ns.AnySecret(info.quantity, info.unitPrice, info.numOwnerItems) then
            local avail = (info.quantity or 0) - (info.numOwnerItems or 0)
            if avail > 0 then
                list[#list + 1] = { qty = avail, unit = info.unitPrice, seconds = info.timeLeftSeconds }
            end
        end
    end
    return list, C_AuctionHouse.HasFullCommoditySearchResults(itemID)
end

-- Total and average price to buy qty units from the loaded price levels.
local function commodityCost(qty)
    local list = S.listings
    if not list or qty < 1 then return nil end
    local left, total = qty, 0
    for _, l in ipairs(list) do
        local take = math.min(l.qty, left)
        total = total + take * l.unit
        left = left - take
        if left <= 0 then break end
    end
    if left > 0 then return nil end
    return total, total / qty
end

local function availableUnits()
    local n = 0
    for _, l in ipairs(S.listings or {}) do n = n + l.qty end
    return n
end

local function findTarget()
    for _, l in ipairs(S.listings or {}) do
        if not l.own and l.buyout and l.buyout > 0 then return l end
    end
    -- No buyout anywhere: a listing we can bid on.
    for _, l in ipairs(S.listings or {}) do
        if not l.own and l.minBid and l.minBid > 0 then return l end
    end
    return nil
end

local function pickTarget()
    S.target = findTarget()
    -- A "press again" was for one listing: a new target drops it.
    if B.askFor and B.askFor ~= "commodity" and B.askID ~= (S.target and S.target.auctionID) then
        if B.askTimer then B.askTimer:Cancel() end
        B.askTimer, B.askFor, B.askID, B.askEach = nil, nil, nil, nil
    end
end

-- Stores what the listing search tells us about the price.
local function recordListings(r)
    if not Prices.Record or not S.listings or #S.listings == 0 then return end
    local cheapest, total = nil, 0
    for _, l in ipairs(S.listings) do
        local each = r.isCommodity and l.unit or l.each
        if each and each > 0 and (not cheapest or each < cheapest) then cheapest = each end
        total = total + (l.qty or 0)
    end
    if cheapest then
        call(Prices, "BeginBatch")
        Prices.Record(r.itemID, math.floor(cheapest + 0.5), total)
        call(Prices, "EndBatch")
    end
end

local function onListings(r, list, full)
    S.listings, S.listingsFull, S.lookup = list, full, false
    S.lookupTimedOut = nil
    if r.isCommodity then
        local maxQty = math.max(1, availableUnits())
        if S.qty > maxQty then S.qty = maxQty end
    else
        pickTarget()
    end
    recordListings(r)
    if updateDetail then updateDetail() end
end

---------------------------------------------------------------------------
-- Buy state
---------------------------------------------------------------------------

local function cancelTimer(t)
    if t then t:Cancel() end
end

local function resetBuy(keepStatus)
    if (B.stage == "quoting" or B.stage == "quoted") and isOpen() then
        C_AuctionHouse.CancelCommoditiesPurchase()
    end
    cancelTimer(B.askTimer)
    cancelTimer(B.replyTimer)
    cancelTimer(B.quoteTimer)
    B.stage, B.kind, B.askFor, B.askID, B.askEach = "idle", nil, nil, nil, nil
    B.askTimer, B.replyTimer, B.quoteTimer = nil, nil, nil
    B.itemID, B.qty, B.auctionID, B.amount, B.estTotal = nil, nil, nil, nil, nil
    B.quoteUnit, B.quoteTotal, B.needAsk = nil, nil, nil
    if not keepStatus then S.status = nil end
end

local function setStatus(text)
    S.status = text
    if updateBuy then updateBuy() end
end

-- The extra press above 120%: arms for ASK_SECONDS, for one listing (id)
-- at one price each. key: which button was pressed ("buy", "bid",
-- "commodity"); label: its name.
local function armAsk(pct, key, label, id, each)
    B.askFor, B.askID, B.askEach = key, id, each
    cancelTimer(B.askTimer)
    B.askTimer = ns.NewTimer(ASK_SECONDS, function()
        B.askTimer = nil
        if B.stage == "idle" then
            B.askFor, B.askID, B.askEach = nil, nil, nil
            setStatus(nil)
        end
    end, "browse ask timer")
    setStatus(string.format("This is %d%% above the usual price. Press %s again to go ahead.", pct or 0, label))
end

-- The extra press was made for this button, this listing, at this price or more.
local function askGiven(key, id, each)
    return B.askFor == key and id ~= nil and B.askID == id
        and each ~= nil and B.askEach ~= nil and each <= B.askEach
end

-- No answer in time: never retry (a lost answer may still have charged).
local function startReplyTimer()
    cancelTimer(B.replyTimer)
    B.replyTimer = ns.NewTimer(REPLY_SECONDS, function()
        B.replyTimer = nil
        if B.stage == "buying" or B.stage == "quoting" then
            resetBuy()
            setStatus("No answer from the auction house. Check your bags and mail before trying again.")
        end
    end, "browse reply timer")
end

local function itemName(r)
    return (r and r.name) or "the item"
end

---------------------------------------------------------------------------
-- Button handlers. Every restricted call below runs directly in the click.
---------------------------------------------------------------------------

-- Finds a listing again in the current results (the buy-time re-check).
local function freshListing(auctionID)
    local r = S.sel
    if not r or r.isCommodity then return nil end
    local list = readItemListings(r.key)
    for _, l in ipairs(list) do
        if l.auctionID == auctionID then return l end
    end
    return nil
end

local function onBuyItem()
    local r, t = S.sel, S.target
    if not isOpen() or not r or not t or B.stage ~= "idle" then return end
    local l = freshListing(t.auctionID)
    if not l then
        S.target = nil
        setStatus("That listing is gone. Press Refresh to look again.")
        return
    end
    if not l.buyout or l.buyout <= 0 then
        setStatus("This listing can only be bid on.")
        return
    end
    if l.buyout ~= t.buyout then
        S.target = l
        cancelTimer(B.askTimer)   -- a new price needs its own extra press
        B.askTimer, B.askFor, B.askID, B.askEach = nil, nil, nil, nil
        if updateDetail then updateDetail() end
        setStatus("The price changed. Check it, then press Buy now again.")
        return
    end
    local m = myMoney()
    if m and m < l.buyout then
        setStatus("You do not have enough gold for this listing.")
        return
    end
    if isHigh(l.each, r.usual) and not askGiven("buy", l.auctionID, l.each) then
        armAsk(pctOf(l.each, r.usual), "buy", "Buy now", l.auctionID, l.each)
        return
    end
    cancelTimer(B.askTimer)
    B.stage, B.kind = "buying", "item"
    B.itemID, B.qty, B.auctionID, B.amount = r.itemID, l.qty, l.auctionID, l.buyout
    S.status = "Buying..."
    startReplyTimer()
    C_AuctionHouse.PlaceBid(l.auctionID, l.buyout)
    if ns.Ledger and type(ns.Ledger.Expect) == "function" then ns.Ledger.Expect("ahBuy", { copper = l.buyout, itemID = r.itemID, qty = l.qty }) end
    updateBuy()
end

local function onBid()
    local r, t = S.sel, S.target
    if not isOpen() or not r or not t or B.stage ~= "idle" then return end
    local l = freshListing(t.auctionID)
    if not l or not l.minBid or l.minBid <= 0 then
        setStatus("That listing is gone or takes no bids. Press Refresh to look again.")
        return
    end
    local amount = l.minBid
    local m = myMoney()
    if m and m < amount then
        setStatus("You do not have enough gold for this bid.")
        return
    end
    local each = amount / (l.qty or 1)
    if isHigh(each, r.usual) and not askGiven("bid", l.auctionID, each) then
        armAsk(pctOf(each, r.usual), "bid", "Bid", l.auctionID, each)
        return
    end
    cancelTimer(B.askTimer)
    B.stage, B.kind = "buying", "bid"
    B.itemID, B.qty, B.auctionID, B.amount = r.itemID, l.qty, l.auctionID, amount
    S.status = "Placing your bid..."
    startReplyTimer()
    C_AuctionHouse.PlaceBid(l.auctionID, amount)
    if ns.Ledger and type(ns.Ledger.Expect) == "function" then ns.Ledger.Expect("ahBuy", { copper = amount, itemID = r.itemID, qty = l.qty, detail = "Bid" }) end
    updateBuy()
end

-- Commodity button: first press asks for a quote, second press confirms.
local function onBuyCommodity()
    local r = S.sel
    if not isOpen() or not r or not r.isCommodity then return end
    if B.stage == "quoting" or B.stage == "buying" then return end

    if B.stage == "quoted" then
        if B.needAsk and not askGiven("commodity", B.itemID, B.quoteUnit) then
            B.askFor, B.askID, B.askEach = "commodity", B.itemID, B.quoteUnit
            setStatus(string.format("The quote is %d%% above the usual price. Press once more to buy.",
                pctOf(B.quoteUnit, r.usual) or 0))
            return
        end
        local m = myMoney()
        if m and B.quoteTotal and m < B.quoteTotal then
            resetBuy()
            setStatus("You do not have enough gold for this quote.")
            return
        end
        cancelTimer(B.quoteTimer)
        B.quoteTimer = nil
        B.stage = "buying"
        S.status = "Buying..."
        startReplyTimer()
        C_AuctionHouse.ConfirmCommoditiesPurchase(B.itemID, B.qty)
        if ns.Ledger and type(ns.Ledger.Expect) == "function" then ns.Ledger.Expect("ahBuy", { copper = B.quoteTotal, itemID = B.itemID, qty = B.qty }) end
        -- Cost basis: Prices adds it when COMMODITY_PURCHASED arrives, and
        -- marks this as our own buy so its last-quote fallback skips it.
        call(Prices, "ExpectPurchase", { commodity = true, itemID = B.itemID, qty = B.qty, copper = B.quoteTotal })
        updateBuy()
        return
    end

    -- Idle: check the price, then ask the AH for a quote.
    local qty = S.qty
    local total, each = commodityCost(qty)
    if not total then
        setStatus("Not enough listed for that quantity. Press Refresh to look again.")
        return
    end
    local m = myMoney()
    if m and m < total then
        setStatus("You do not have enough gold for that many.")
        return
    end
    if isHigh(each, r.usual) and not askGiven("commodity", r.itemID, each) then
        armAsk(pctOf(each, r.usual), "commodity", "Buy", r.itemID, each)
        return
    end
    cancelTimer(B.askTimer)
    B.askTimer = nil
    B.stage, B.kind = "quoting", "commodity"
    B.itemID, B.qty, B.estTotal = r.itemID, qty, total
    S.status = "Getting the price..."
    startReplyTimer()
    C_AuctionHouse.StartCommoditiesPurchase(r.itemID, qty)
    updateBuy()
end

---------------------------------------------------------------------------
-- AH events for buying and results
---------------------------------------------------------------------------

local function onBrowseResults(event, added)
    if not S.sent then return end -- not our search (e.g. the game's favourites)
    -- The shopping list's one-query key search (T26) may answer here: those
    -- rows are not this page's search results (Prices still records them).
    if GetTime() < S.quietUntil then return end
    S.awaiting = false
    if event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" and type(added) == "table" then
        for _, info in ipairs(added) do S.raw[#S.raw + 1] = info end
        appendRows(added)
    else
        S.raw = C_AuctionHouse.GetBrowseResults() or {}
        rebuildRows(true)
        -- A new search of ours: keep the selection only if it is in the new
        -- results. A refresh (e.g. after a buy took the last listing) keeps it.
        local fresh = S.freshSearch
        S.freshSearch = false
        if fresh and S.sel and not S.byKey[S.sel.ks] then Browse.ClearSelection() end
    end
    if updateList then updateList() end
end
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", onBrowseResults, "browse results")
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", onBrowseResults, "browse results added")

ns.On("AUCTION_HOUSE_BROWSE_FAILURE", function()
    if not S.awaiting then return end
    S.awaiting, S.failed = false, true
    if updateList then updateList() end
end, "browse failure")

-- Names and icons arrive later for keys the client had not cached.
ns.On("ITEM_KEY_ITEM_INFO_RECEIVED", function()
    if not S.waitingInfo then return end
    ns.Debounce("browse item info", 0.2, function()
        if not S.waitingInfo then return end
        S.waitingInfo = false
        for _, r in ipairs(S.rows) do
            if not r.loaded then fillRow(r) end
        end
        -- A shopping-list item selected outside the results.
        if S.sel and not S.sel.loaded then fillRow(S.sel) end
        applyView()
        if updateList then updateList() end
        if updateDetail then updateDetail() end
    end, "browse item info")
end, "browse item info")

ns.On("ITEM_SEARCH_RESULTS_UPDATED", function(_, itemKey)
    local r = S.sel
    if not r or not itemKey or keyString(itemKey) ~= r.ks then return end
    if r.isCommodity == nil then r.isCommodity = false end -- a shopping item not yet known
    local list, full = readItemListings(r.key)
    onListings(r, list, full)
end, "browse item listings")
ns.On("ITEM_SEARCH_RESULTS_ADDED", function(_, itemKey)
    local r = S.sel
    if not r or not itemKey or keyString(itemKey) ~= r.ks then return end
    local list, full = readItemListings(r.key)
    onListings(r, list, full)
end, "browse item listings added")

local function onCommodityResults(_, itemID)
    local r = S.sel
    if not r or itemID ~= r.itemID then return end
    if r.isCommodity == nil then r.isCommodity = true end
    local list, full = readCommodityListings(itemID)
    onListings(r, list, full)
end
ns.On("COMMODITY_SEARCH_RESULTS_UPDATED", onCommodityResults, "browse commodity listings")
ns.On("COMMODITY_SEARCH_RESULTS_ADDED", onCommodityResults, "browse commodity listings added")

-- A quote, or a new price for a quote we hold (also after the Confirm
-- press, like the game's own buy dialog). Every new price goes back to
-- "quoted", so the next press confirms it. No restricted call here.
ns.On("COMMODITY_PRICE_UPDATED", function(_, unit, total)
    local stage = B.stage
    if B.kind ~= "commodity" then return end
    if stage ~= "quoting" and stage ~= "quoted" and stage ~= "buying" then return end
    cancelTimer(B.replyTimer)
    cancelTimer(B.quoteTimer)
    B.replyTimer, B.quoteTimer = nil, nil
    if ns.AnySecret(unit, total) then
        resetBuy()
        setStatus("The quote could not be read. Try again.")
        return
    end
    local before = B.quoteTotal or B.estTotal
    B.stage, B.quoteUnit, B.quoteTotal = "quoted", unit, total
    local r = S.sel
    B.needAsk = r and isHigh(unit, r.usual) or false
    if before and total > before then
        S.status = "The price went up to " .. money(total) .. ". Press again to buy, or pick another quantity."
    elseif stage == "buying" then
        S.status = "The price is now " .. money(total) .. ". Press again to buy."
    else
        S.status = "Press again to confirm."
    end
    -- The quote runs out; drop it then.
    local secs = C_AuctionHouse.GetQuoteDurationRemaining()
    if type(secs) == "number" and not ns.IsSecret(secs) and secs > 0 then
        B.quoteTimer = ns.NewTimer(secs, function()
            B.quoteTimer = nil
            if B.stage == "quoted" then
                resetBuy()
                setStatus("The quote ran out. Press Buy to get a new one.")
            end
        end, "browse quote timer")
    end
    updateBuy()
end, "browse quote")

ns.On("COMMODITY_PRICE_UNAVAILABLE", function()
    if B.kind ~= "commodity" then return end
    if B.stage ~= "quoting" and B.stage ~= "quoted" and B.stage ~= "buying" then return end
    resetBuy()
    setStatus("That price is no longer available. Press Refresh, then try again.")
end, "browse quote gone")

ns.On("COMMODITY_PURCHASE_SUCCEEDED", function()
    if B.stage ~= "buying" or B.kind ~= "commodity" then return end
    local r = S.sel
    local qty, total, itemID = B.qty, B.quoteTotal, B.itemID
    resetBuy()
    -- Those units are gone: take them off the cheapest price levels so the
    -- next Buy next step (and the stepper) works from what is left.
    if S.listings and qty and qty > 0 then
        local left = qty
        while left > 0 and S.listings[1] do
            local l = S.listings[1]
            local take = math.min(l.qty, left)
            l.qty = l.qty - take
            left = left - take
            if l.qty <= 0 then table.remove(S.listings, 1) end
        end
        S.qty = math.max(1, math.min(S.qty, availableUnits()))
    end
    -- The cost was handed to Prices.ExpectPurchase at the confirm press.
    ns.Print("bought %d %s for %s.", qty or 0, itemName(r), money(total))
    if itemID and qty then ns.Fire("ShoppingBought", itemID, qty) end
    S.status = "Bought. Press Refresh to see what is left."
    if updateDetail then updateDetail() end
end, "browse commodity bought")

ns.On("COMMODITY_PURCHASE_FAILED", function()
    if B.stage ~= "buying" or B.kind ~= "commodity" then return end
    resetBuy()
    setStatus("The purchase failed. Nothing was bought.")
end, "browse commodity failed")

ns.On("AUCTION_HOUSE_PURCHASE_COMPLETED", function(_, auctionID)
    if B.stage ~= "buying" or B.kind ~= "item" or auctionID ~= B.auctionID then return end
    local r = S.sel
    local qty, amount, itemID = B.qty, B.amount, B.itemID
    resetBuy()
    if itemID and qty and amount then call(Prices, "AddCost", itemID, qty, amount) end
    ns.Print("bought %s for %s.", itemName(r), money(amount))
    if itemID and qty then ns.Fire("ShoppingBought", itemID, qty) end
    -- That listing is gone; the next press buys the next cheapest one.
    if S.listings then
        for i, l in ipairs(S.listings) do
            if l.auctionID == auctionID then
                table.remove(S.listings, i)
                break
            end
        end
        pickTarget()
    end
    S.status = S.target and "Bought. Press Buy now for the next listing." or "Bought. That was the last listing."
    if updateDetail then updateDetail() end
end, "browse item bought")

ns.On("BID_ADDED", function()
    if B.stage ~= "buying" or B.kind ~= "bid" then return end
    local r, amount = S.sel, B.amount
    resetBuy()
    ns.Print("bid %s on %s.", money(amount), itemName(r))
    setStatus("Bid placed. You will get mail if you are outbid or win.")
end, "browse bid placed")

ns.On("AUCTION_HOUSE_SHOW_ERROR", function()
    if B.stage == "idle" then return end
    resetBuy()
    setStatus("The auction house turned that down. Press Refresh and try again.")
end, "browse ah error")

---------------------------------------------------------------------------
-- Selection
---------------------------------------------------------------------------

function Browse.Select(r)
    if S.sel and r and S.sel.ks == r.ks then return end
    -- A buy or quote answer still needs the current selection: keep it and
    -- put the list highlight back on it.
    if S.sel and (B.stage == "buying" or B.stage == "quoting") then
        if S.list then S.list:SetSelected(S.sel) end
        return
    end
    resetBuy()
    S.sel = r
    S.listings, S.target, S.listingsFull = nil, nil, true
    S.lookupTimedOut = nil
    S.qty = 1
    if r then lookupListings() end
    if updateDetail then updateDetail() end
end

-- Empties the detail pane (the close button, a cleared search box, or a new
-- search without the selected item). Never while a buy or quote request is
-- out: its answer still needs the selection. Returns true if cleared.
function Browse.ClearSelection()
    if not S.sel then return true end
    if B.stage == "buying" or B.stage == "quoting" then return false end
    cancelHandle(S.lookupHandle)
    S.lookupHandle = nil
    if S.lookupTimer then S.lookupTimer:Cancel() end
    S.lookupTimer = nil
    S.lookup = false
    Browse.Select(nil)
    if S.list then S.list:SetSelected(nil) end
    if updateBuy then updateBuy() end -- the shopping panel's Buy next follows
    return true
end

---------------------------------------------------------------------------
-- Categories (the game's own list, read once Blizzard_AuctionHouseUI loads)
---------------------------------------------------------------------------

local categoryItems, categoryByValue

local function copyFilters(src)
    local out = {}
    for i, f in ipairs(src or {}) do
        out[i] = { classID = f.classID, subClassID = f.subClassID, inventoryType = f.inventoryType }
    end
    return out
end

local function buildCategories()
    categoryItems = { { value = 0, label = "All categories" } }
    categoryByValue = {}
    -- AuctionCategories: V-src, Blizzard_AuctionHouseUI/Shared/Blizzard_AuctionData.lua:52.
    if type(AuctionCategories) ~= "table" then return end
    for i, cat in ipairs(AuctionCategories) do
        if type(cat) == "table" and cat.name then
            local filters = copyFilters(cat.filters)
            if #filters > 0 or cat.implicitFilter then
                local v = i * 100
                categoryItems[#categoryItems + 1] = { value = v, label = cat.name }
                categoryByValue[v] = { label = cat.name, filters = filters, implicit = cat.implicitFilter }
            end
            for j, sub in ipairs(cat.subCategories or {}) do
                local sf = copyFilters(sub.filters)
                if sub.name and (#sf > 0 or sub.implicitFilter) and j < 100 then
                    local v = i * 100 + j
                    local label = cat.name .. ": " .. sub.name
                    categoryItems[#categoryItems + 1] = { value = v, label = "   " .. sub.name, tooltip = label }
                    categoryByValue[v] = { label = label, filters = sf, implicit = sub.implicitFilter }
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Detail pane: price chart (drawn here: two lines and a soft area)
---------------------------------------------------------------------------

local function chartPaint(c)
    for _, line in ipairs(c.esLines) do line:SetColorTexture(Theme.Color("highlight")) end
    for _, tex in ipairs(c.esAreas) do Theme.Gradient(tex, "DOWN", "highlight", "highlight", 0.25, 0) end
    for _, tex in ipairs(c.esDashes) do Theme.Fill(tex, "textDim", 0.8) end
end

local function buildChart(parent)
    local c = CreateFrame("Frame", nil, parent)
    c:SetHeight(64)
    c.esLines, c.esAreas, c.esDashes = {}, {}, {}
    c.esEmpty = UI.Text(c, "small", "textDim", { justify = "CENTER" })
    c.esEmpty:SetPoint("CENTER")
    c.esBase = UI.Divider(c, false, "line")
    c.esBase:SetPoint("BOTTOMLEFT")
    c.esBase:SetPoint("BOTTOMRIGHT")
    Theme.Register(c, chartPaint)
    return c
end

local function chartLine(c, i)
    local line = c.esLines[i]
    if not line then
        line = c:CreateLine(nil, "OVERLAY")
        line:SetThickness(2)
        line:SetColorTexture(Theme.Color("highlight"))
        c.esLines[i] = line
    end
    return line
end

local function chartArea(c, i)
    local tex = c.esAreas[i]
    if not tex then
        tex = c:CreateTexture(nil, "ARTWORK")
        Theme.Gradient(tex, "DOWN", "highlight", "highlight", 0.25, 0)
        c.esAreas[i] = tex
    end
    return tex
end

local function chartDash(c, i)
    local tex = c.esDashes[i]
    if not tex then
        tex = c:CreateTexture(nil, "ARTWORK", nil, 2)
        tex:SetSize(4, 1)
        Theme.Fill(tex, "textDim", 0.8)
        c.esDashes[i] = tex
    end
    return tex
end

local function drawChart(c, itemID, usual)
    for _, x in ipairs(c.esLines) do x:Hide() end
    for _, x in ipairs(c.esAreas) do x:Hide() end
    for _, x in ipairs(c.esDashes) do x:Hide() end
    c.esEmpty:Hide()
    local W, H = c:GetWidth(), c:GetHeight()
    if not itemID or not W or W <= 10 then return end

    local today = Data.Day()
    local first = today - 13
    local pts = {}
    for _, p in ipairs(call(Prices, "GetHistory", itemID, 14) or {}) do
        local day, v = p.day or p[1], p.min or p[2]
        if day and v and not ns.AnySecret(day, v) and day >= first and v > 0 then
            pts[#pts + 1] = { day = day, v = v }
        end
    end
    if #pts < 2 then
        c.esEmpty:SetText("Not enough price history yet")
        c.esEmpty:Show()
        return
    end
    local lo, hi = math.huge, 0
    for _, p in ipairs(pts) do
        lo, hi = math.min(lo, p.v), math.max(hi, p.v)
    end
    if usual and usual > 0 then lo, hi = math.min(lo, usual), math.max(hi, usual) end
    local span = hi - lo
    if span <= 0 then span = math.max(1, hi * 0.1) end
    lo, hi = lo - span * 0.08, hi + span * 0.08
    local function X(day) return (day - first) / 13 * W end
    local function Y(v) return (v - lo) / (hi - lo) * H end

    for i = 1, #pts - 1 do
        local x1, y1 = X(pts[i].day), Y(pts[i].v)
        local x2, y2 = X(pts[i + 1].day), Y(pts[i + 1].v)
        local line = chartLine(c, i)
        line:SetStartPoint("BOTTOMLEFT", c, x1, y1)
        line:SetEndPoint("BOTTOMLEFT", c, x2, y2)
        line:Show()
        -- The area under the segment: a quad with its lower top corner pulled down.
        local w = x2 - x1
        if w >= 1 then
            local tex = chartArea(c, i)
            tex:ClearAllPoints()
            tex:SetPoint("BOTTOMLEFT", c, "BOTTOMLEFT", x1, 0)
            tex:SetSize(w, math.max(1, math.max(y1, y2)))
            tex:SetVertexOffset(UPPER_LEFT_VERTEX or 1, 0, y1 < y2 and -(y2 - y1) or 0)
            tex:SetVertexOffset(UPPER_RIGHT_VERTEX or 3, 0, y2 < y1 and -(y1 - y2) or 0)
            tex:Show()
        end
    end
    -- Usual price: a dashed line.
    if usual and usual > 0 then
        local y = Y(usual)
        local n = math.floor(W / 7)
        for i = 1, n do
            local tex = chartDash(c, i)
            tex:ClearAllPoints()
            tex:SetPoint("BOTTOMLEFT", c, "BOTTOMLEFT", (i - 1) * 7, y)
            tex:Show()
        end
    end
end

---------------------------------------------------------------------------
-- Building the page
---------------------------------------------------------------------------

local function stat(parent, label)
    -- A tile inside the detail card: one step rounder than square, a step
    -- less than the card (the mockup's 8px tiles in a 10px card).
    local f = UI.Panel(parent, { bg = "raised", border = false, role = "control" })
    f:SetHeight(40)
    f.esLabel = UI.Label(f, label)
    f.esLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -6)
    f.esValue = UI.Money(f, "body", "text")
    f.esValue:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 8, 6)
    f.esValue:SetPoint("RIGHT", f, "RIGHT", -6, 0)
    return f
end

---------------------------------------------------------------------------
-- Level range popover: preset chips, a custom Min - Max pair, Clear.
-- Built on first open; closes on a pick, Apply / Enter, Clear, a click
-- outside, or when the Level chip hides. The range is kept for the session.
---------------------------------------------------------------------------

local LP -- the popover frame

local function levelActive()
    return S.lvMine or S.lvMin ~= nil or S.lvMax ~= nil
end

local function levelLabel()
    if S.lvMine then return "Up to my level" end
    local lo, hi = S.lvMin, S.lvMax
    if lo and hi then
        if lo == hi then return "Level " .. lo end
        return "Level " .. lo .. DASH .. hi
    elseif lo then
        return "Level " .. lo .. "+"
    elseif hi then
        return "Up to level " .. hi
    end
    return "Any level"
end

local function presetMatches(p)
    if p.mine then return S.lvMine and true or false end
    return not S.lvMine and S.lvMin == p.min and S.lvMax == p.max
end

-- Chip label, preset chips and the two boxes follow the current range.
local function syncLevel()
    if S.levelChip then
        S.levelChip:SetLabel(levelLabel())
        S.levelChip:SetOn(levelActive())
    end
    if LP then
        for _, c in ipairs(LP.esChips) do c:SetOn(presetMatches(c.esPreset)) end
        LP.esMin:SetText(S.lvMin and tostring(S.lvMin) or "")
        LP.esMax:SetText(S.lvMax and tostring(S.lvMax) or "")
    end
end

local function closeLevelPop()
    if not LP or not LP:IsShown() then return end
    LP.esMin:ClearFocus()
    LP.esMax:ClearFocus()
    LP:Hide()
    LP.esCatcher:Hide()
end

-- Sets the range, closes the popover and re-runs the search if it changed.
local function setLevel(lo, hi, mine)
    mine = mine and true or false
    local same = (S.lvMin == lo and S.lvMax == hi and S.lvMine == mine)
    S.lvMin, S.lvMax, S.lvMine = lo, hi, mine
    -- Kept across sessions (settings.ah.level); restored when the page builds.
    if not same then Data.Set("ah.level", { min = lo, max = hi, mine = mine }) end
    syncLevel()
    closeLevelPop()
    if not same then researchIfActive() end
end

-- A box's level, clamped to 1..MAX_LEVEL; nil when empty (no limit).
local function readLevelBox(box)
    local n = tonumber(box:GetText() or "")
    if not n then return nil end
    return math.max(1, math.min(MAX_LEVEL, math.floor(n)))
end

-- The saved range (settings.ah.level), checked: numbers in 1..MAX_LEVEL, low
-- before high. Restored once, when the page builds.
local function restoreLevel()
    local saved = Data.Get("ah.level")
    if type(saved) ~= "table" then return end
    local function lvl(v)
        if type(v) ~= "number" then return nil end
        return math.max(1, math.min(MAX_LEVEL, math.floor(v)))
    end
    local lo, hi = lvl(saved.min), lvl(saved.max)
    if lo and hi and lo > hi then lo, hi = hi, lo end
    S.lvMine = saved.mine == true
    if S.lvMine then lo, hi = nil, nil end
    S.lvMin, S.lvMax = lo, hi
end

local function applyCustom()
    if not LP then return end
    local lo, hi = readLevelBox(LP.esMin), readLevelBox(LP.esMax)
    if lo and hi and lo > hi then lo, hi = hi, lo end
    setLevel(lo, hi, false)
end

local function buildLevelPop()
    -- A full-screen catcher closes the popover on any click outside it.
    local catcher = CreateFrame("Button", nil, UIParent)
    catcher:SetAllPoints(UIParent)
    catcher:SetFrameStrata("FULLSCREEN_DIALOG")
    catcher:RegisterForClicks("AnyUp")
    catcher:Hide()
    UI.Script(catcher, "OnClick", function() closeLevelPop() end, "browse level catcher")

    local f = UI.Panel(UIParent, { bg = "raised", border = "border" })
    f:SetFrameStrata("FULLSCREEN_DIALOG")
    f:SetFrameLevel(catcher:GetFrameLevel() + 10)
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    f:Hide()
    f.esCatcher = catcher

    f.esTitle = UI.Label(f, "Level range")
    f.esClear = UI.Button(f, "Clear", function() setLevel(nil, nil, false) end,
        { kind = "ghost", height = 22, tooltip = "Clear", tooltipBody = "Search every level again." })

    f.esChips, f.esRows = {}, {}
    for i, row in ipairs(LEVELS) do
        f.esRows[i] = {}
        for j, p in ipairs(row) do
            local c = UI.Chip(f, p.label, function() setLevel(p.min, p.max, p.mine) end)
            c.esPreset = p
            f.esChips[#f.esChips + 1] = c
            f.esRows[i][j] = c
        end
    end

    f.esCustom = UI.Label(f, "Custom range")
    local tip = "From 1 to " .. MAX_LEVEL .. ". Leave a box empty for no limit. Press Enter to apply."
    f.esMin = UI.Input(f, { width = 54, numeric = true, maxLetters = 2, placeholder = "Min",
        onEnter = function() applyCustom() end })
    f.esMax = UI.Input(f, { width = 54, numeric = true, maxLetters = 2, placeholder = "Max",
        onEnter = function() applyCustom() end })
    UI.AttachTooltip(f.esMin, "Lowest level", tip)
    UI.AttachTooltip(f.esMax, "Highest level", tip)
    UI.Script(f.esMin, "OnTabPressed", function() f.esMax:SetFocus() end, "browse level tab")
    UI.Script(f.esMax, "OnTabPressed", function() f.esMin:SetFocus() end, "browse level tab")
    f.esDash = UI.Text(f, "body", "textDim", { text = DASH })
    f.esApply = UI.Button(f, "Apply", function() applyCustom() end,
        { tooltip = "Apply", tooltipBody = "Search this level range." })
    return f
end

-- Lays the popover out from the current theme sizes (chips size to their text).
local function layoutLevelPop(f)
    local PAD, GAP = 12, 6
    local ch = Theme.tokens and Theme.tokens.controlHeight or 24
    local y = 10
    f.esClear:ClearAllPoints()
    f.esClear:SetPoint("TOPRIGHT", f, "TOPRIGHT", -8, -y)
    f.esTitle:ClearAllPoints()
    f.esTitle:SetPoint("LEFT", f, "TOPLEFT", PAD, -(y + 11))
    y = y + 22 + 8
    local widest = 0
    for _, row in ipairs(f.esRows) do
        local w = 0
        for j, c in ipairs(row) do
            c:ClearAllPoints()
            if j == 1 then
                c:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -y)
            else
                c:SetPoint("LEFT", row[j - 1], "RIGHT", GAP, 0)
                w = w + GAP
            end
            w = w + (c:GetWidth() or 0)
        end
        widest = math.max(widest, w)
        y = y + ch + GAP
    end
    y = y + 6
    f.esCustom:ClearAllPoints()
    f.esCustom:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -y)
    y = y + math.max(12, math.ceil(f.esCustom:GetStringHeight() or 12)) + 6
    f.esMin:ClearAllPoints()
    f.esMin:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -y)
    f.esDash:ClearAllPoints()
    f.esDash:SetPoint("LEFT", f.esMin, "RIGHT", 6, 0)
    f.esMax:ClearAllPoints()
    f.esMax:SetPoint("LEFT", f.esDash, "RIGHT", 6, 0)
    local ih = f.esMin:GetHeight() or (ch + 2)
    f.esApply:SetHeight(ih)
    f.esApply:ClearAllPoints()
    f.esApply:SetPoint("TOPRIGHT", f, "TOPRIGHT", -PAD, -y)
    y = y + ih + PAD
    local inputs = f.esMin:GetWidth() + f.esMax:GetWidth() + 12
        + (f.esDash:GetUnboundedStringWidth() or 8) + 12 + (f.esApply:GetWidth() or 60)
    f:SetWidth(math.ceil(math.max(widest, inputs, 180)) + PAD * 2)
    f:SetHeight(y)
end

-- Opens the popover under the Level chip, or closes it if open.
local function toggleLevelPop(chip)
    if LP and LP:IsShown() then
        closeLevelPop()
        return
    end
    UI.ClosePopover()
    if not LP then LP = buildLevelPop() end
    syncLevel()
    layoutLevelPop(LP)
    LP:ClearAllPoints()
    LP:SetPoint("TOPRIGHT", chip, "BOTTOMRIGHT", 0, -4)
    if not chip.esLevelPopHooked then
        chip.esLevelPopHooked = true
        ns.HookScript(chip, "OnHide", function() closeLevelPop() end, "browse level popover anchor hide")
    end
    LP.esCatcher:Show()
    LP:Show()
end

local function openCategoryMenu(chip)
    if not categoryItems or #categoryItems <= 1 then buildCategories() end
    local current = S.categoryValue or 0
    local items = {}
    for i, it in ipairs(categoryItems) do
        items[i] = { value = it.value, label = it.label, tooltip = it.tooltip, checked = (it.value == current) }
    end
    UI.OpenPopover(chip, items, function(value)
        S.categoryValue = value
        S.category = (value and value ~= 0) and categoryByValue[value] or nil
        chip:SetLabel(S.category and S.category.label or "All categories")
        chip:SetOn(S.category ~= nil)
        researchIfActive()
    end, { width = 200 }) -- rows: as many as fit on screen (the popover's default)
end

---------------------------------------------------------------------------
-- The Lvl column hides when the list is too narrow for it
---------------------------------------------------------------------------

-- Header label width as UI.HeaderRow counts it (text, plus the sort arrow).
local function labelW(col)
    local cell = S.header and S.header.esCells[col.key]
    local tw = cell and cell.esText:GetUnboundedStringWidth() or 0
    if tw <= 0 then return 0 end
    return math.ceil(tw + 2 + (col.sortable and 13 or 0))
end

-- True when Item keeps its minWidth with Lvl shown and every price column
-- shrunk as far as the column system lets it (its minWidth or its label).
local function lvlFits()
    local header = S.header
    local width = header and header:GetWidth() or 0
    if width <= 0 then return S.lvlShown end   -- not laid out yet: keep as is
    local used = (COLUMN_OPTS.padLeft or 10) + (COLUMN_OPTS.padRight or 10) + (header.esExtraRight or 0)
        + (COLUMN_OPTS.gap or 10) * (#COLUMNS - 1)
    local itemMin = 0
    for _, col in ipairs(COLUMNS) do
        local lw = labelW(col)
        if col.width == "fill" then
            itemMin = math.max(col.minWidth or 0, lw)
        else
            local w = math.max(col.width, lw)
            used = used + math.max(math.min(col.minWidth or w, w), lw)
        end
    end
    return width - used >= itemMin
end

-- Shows or hides Lvl (header and rows) through the column tables; a Lvl
-- sort falls back to the sort before it (or the default) when it hides.
function fitLvl()
    if not S.header then return end
    local show = lvlFits() and true or false
    if show == S.lvlShown then return end
    S.lvlShown = show
    local cols = show and COLUMNS or COLUMNS_NO_LVL
    UI.PlaceColumns(S.header, cols, S.header.esCells, COLUMN_OPTS)
    S.header.esCells.lvl:SetShown(show)
    for _, row in ipairs(S.listRows) do
        UI.PlaceColumns(row, cols, row.esCells, COLUMN_OPTS)
        row.esCells.lvl:SetShown(show)
    end
    if not show and S.sortKey == "lvl" then
        local key, asc = S.prevSortKey, S.prevSortAsc
        if key == "lvl" then key, asc = nil, true end
        S.sortKey, S.sortAsc = key, (asc ~= false)
        S.prevSortKey, S.prevSortAsc = nil, true
        S.header:SetSort(S.sortKey, S.sortAsc)
        applyView()
        updateList()
    end
end

local function buildList(card)
    local header = UI.HeaderRow(card, COLUMNS, function(key, asc)
        if key ~= S.sortKey then S.prevSortKey, S.prevSortAsc = S.sortKey, S.sortAsc end
        S.sortKey, S.sortAsc = key, asc
        applyView()
        updateList()
    end, COLUMN_OPTS)
    header:SetPoint("TOPLEFT", card, "TOPLEFT", 1, -1)
    header:SetPoint("TOPRIGHT", card, "TOPRIGHT", -1, -1)

    local footer = CreateFrame("Frame", nil, card)
    footer:SetHeight(28)
    footer:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 1, 1)
    footer:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -1, 1)
    local rule = UI.Divider(footer, false, "line")
    rule:SetPoint("TOPLEFT")
    rule:SetPoint("TOPRIGHT")
    S.countText = UI.Text(footer, "small", "textDim")
    S.countText:SetPoint("LEFT", footer, "LEFT", 10, 0)
    S.moreButton = UI.Button(footer, "More results", function() Browse.MoreResults() end,
        { kind = "ghost", height = 22, tooltip = "More results",
          tooltipBody = "The auction house sends results in pages. This asks for the next page." })
    S.moreButton:SetPoint("RIGHT", footer, "RIGHT", -6, 0)
    -- The count stops short of the button (cut with "..." rather than overlap).
    S.countText:SetPoint("RIGHT", S.moreButton, "LEFT", -10, 0)

    local list = UI.ScrollList(card, {
        rowHeight = ROW_HEIGHT,
        selectable = true,
        keyOf = function(r) return r.ks end,
        createRow = function(row)
            local cell = CreateFrame("Frame", nil, row)
            cell:SetHeight(ROW_HEIGHT)
            row.esIcon = UI.ItemIcon(cell, 24)
            row.esIcon:SetPoint("LEFT", cell, "LEFT", 0, 0)
            row.esName = UI.Text(cell, "body", "text")
            row.esName:SetPoint("TOPLEFT", row.esIcon, "TOPRIGHT", 8, 1)
            row.esName:SetPoint("RIGHT", cell, "RIGHT", 0, 0)
            row.esKind = UI.Text(cell, "label", "textDim")
            row.esKind:SetPoint("BOTTOMLEFT", row.esIcon, "BOTTOMRIGHT", 8, -1)
            row.esKind:SetPoint("RIGHT", cell, "RIGHT", 0, 0)
            row.esCells = {
                name = cell,
                lvl = UI.Text(row, "number", "text2"),
                listed = UI.Text(row, "number", "text2"),
                lowest = UI.Money(row, "number", "text"),
                usual = UI.Money(row, "number", "textDim"),
                pct = UI.Pill(row, "-", "neutral"),
            }
            UI.PlaceColumns(row, S.lvlShown and COLUMNS or COLUMNS_NO_LVL, row.esCells, COLUMN_OPTS)
            row.esCells.lvl:SetShown(S.lvlShown)
            S.listRows[#S.listRows + 1] = row
        end,
        updateRow = function(row, r)
            row.esIcon:SetItem(r.icon, r.quality)
            row.esName:SetText(r.name or "Loading...")
            UI.SetTextStyle(row.esName, nil, qualityColor(r.quality) or "text")
            local kind = r.subType or ""
            if r.loaded then
                kind = (kind ~= "" and (kind .. " · ") or "") .. (r.isCommodity and "stackable" or "single listing")
            end
            row.esKind:SetText(kind)
            -- Narrow item column: show one part rather than a cut-off line.
            local kw = row.esKind:GetWidth() or 0
            if r.loaded and kw > 0 and row.esKind:GetUnboundedStringWidth() > kw then
                local sub = r.subType
                row.esKind:SetText((sub and sub ~= "") and sub or (r.isCommodity and "stackable" or "single listing"))
            end
            -- Unknown (not cached yet) and no requirement (0) both show "-".
            row.esCells.lvl:SetText((r.req and r.req > 0) and tostring(r.req) or "-")
            row.esCells.listed:SetText(count(r.qty))
            row.esCells.lowest:SetMoney(r.min)
            row.esCells.usual:SetMoney(r.usual)
            local p = r.pct
            local kindP = "neutral"
            if p and p <= -10 then kindP = "good" elseif p and p >= 10 then kindP = "warn" end
            row.esCells.pct:SetPill(pctText(p), kindP)
        end,
        onClick = function(r) Browse.Select(r) end,
        onEnter = function(r, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            local k = r.key
            -- GameTooltip:SetItemKey: V-src, Mainline Blizzard_AuctionHouseSharedTemplates.lua:58.
            local ok = pcall(function()
                GameTooltip:SetItemKey(k.itemID, k.itemLevel or 0, k.itemSuffix or 0,
                    C_AuctionHouse.GetItemKeyRequiredLevel(k))
            end)
            if not ok then GameTooltip:SetText(r.name or "?") end
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    list:SetPoint("BOTTOMRIGHT", footer, "TOPRIGHT", 0, 0)
    S.header, S.list = header, list
    -- Lvl shows only while the Item column keeps its minWidth beside it.
    ns.HookScript(header, "OnSizeChanged", function() fitLvl() end, "browse lvl column size")
    -- The bar also comes and goes on a height change, with no updateList;
    -- the header's inset is set just after the bar shows, so wait a frame.
    if list.esBar then
        local function barMoved() ns.After(0, fitLvl, "browse lvl column bar") end
        ns.HookScript(list.esBar, "OnShow", barMoved, "browse lvl column bar")
        ns.HookScript(list.esBar, "OnHide", barMoved, "browse lvl column bar")
    end
    fitLvl()
end

local function buildDetail(pane)
    d.pane = pane
    -- Empty state: the faded emblem and one line (no title), sized to the pane.
    d.empty = UI.Empty(pane, "", "Pick an item to see its prices and buy it.")
    d.empty:SetSize(DETAIL_WIDTH - 40, 110)
    d.empty:SetPoint("CENTER", pane, "CENTER", 0, 0)
    d.empty.esTitle:Hide()
    d.empty.esText:SetWidth(DETAIL_WIDTH - 40)
    d.empty.esText:ClearAllPoints()
    d.empty.esText:SetPoint("TOP", d.empty.esEmblem, "BOTTOM", 0, -12)

    local body = CreateFrame("Frame", nil, pane)
    body:SetAllPoints()
    d.body = body

    d.icon = UI.ItemIcon(body, 36)
    d.icon:SetPoint("TOPLEFT", body, "TOPLEFT", 12, -12)
    d.refresh = UI.Button(body, "Refresh", function() lookupListings(); updateBuy() end,
        { kind = "ghost", height = 22, tooltip = "Refresh", tooltipBody = "Look up this item's listings again." })
    d.close = UI.IconButton(body, "close", "Clear selection", function() Browse.ClearSelection() end,
        { glyph = true, size = 22, iconSize = 10, desc = "Empty this panel. The item stays in the results." })
    d.close:SetPoint("TOPRIGHT", body, "TOPRIGHT", -6, -8)
    d.refresh:SetPoint("RIGHT", d.close, "LEFT", -2, 0)
    d.name = UI.Text(body, "head", "text")
    d.name:SetPoint("TOPLEFT", d.icon, "TOPRIGHT", 10, -1)
    d.name:SetPoint("RIGHT", d.refresh, "LEFT", -4, 0)
    d.kind = UI.Text(body, "small", "textDim")
    d.kind:SetPoint("TOPLEFT", d.name, "BOTTOMLEFT", 0, -3)
    d.kind:SetPoint("RIGHT", body, "RIGHT", -12, 0)

    -- Chart header and legend.
    local legend = CreateFrame("Frame", nil, body)
    legend:SetHeight(14)
    legend:SetPoint("TOPLEFT", d.icon, "BOTTOMLEFT", 0, -12)
    legend:SetPoint("RIGHT", body, "RIGHT", -12, 0)
    local chartLabel = UI.Text(legend, "small", "textDim", { text = "Last 14 days" })
    chartLabel:SetPoint("LEFT")
    local usualText = UI.Text(legend, "small", "textDim", { text = "usual" })
    usualText:SetPoint("RIGHT")
    local usualDot = UI.Dot(legend, 7, "textDim")
    usualDot:SetPoint("RIGHT", usualText, "LEFT", -4, 0)
    local lowText = UI.Text(legend, "small", "textDim", { text = "lowest" })
    lowText:SetPoint("RIGHT", usualDot, "LEFT", -10, 0)
    local lowDot = UI.Dot(legend, 7, "highlight")
    lowDot:SetPoint("RIGHT", lowText, "LEFT", -4, 0)

    d.chart = buildChart(body)
    d.chart:SetPoint("TOPLEFT", legend, "BOTTOMLEFT", 0, -4)
    d.chart:SetPoint("RIGHT", body, "RIGHT", -12, 0)
    UI.Script(d.chart, "OnSizeChanged", function()
        if S.sel then drawChart(d.chart, S.sel.itemID, S.sel.usual) end
    end, "browse chart size")

    -- Four stat tiles.
    d.usual = stat(body, "Usual price")
    d.usual:SetPoint("TOPLEFT", d.chart, "BOTTOMLEFT", 0, -10)
    d.lowest = stat(body, "Lowest now")
    d.lowest:SetPoint("TOPLEFT", d.usual, "TOPRIGHT", 8, 0)
    d.perDay = stat(body, "Sells per day")
    d.perDay:SetPoint("TOPLEFT", d.usual, "BOTTOMLEFT", 0, -8)
    d.own = stat(body, "You own")
    d.own:SetPoint("TOPLEFT", d.perDay, "TOPRIGHT", 8, 0)
    d.own:EnableMouse(true) -- for its tooltip
    UI.AttachTooltip(d.own, "You own", function()
        local r = S.sel
        if not r then return nil end
        local total, parts = call(Inv, "GetOwned", r.itemID)
        if not total or type(parts) ~= "table" then return "No inventory data yet." end
        local alts = 0
        for _, n in pairs(parts.alts or {}) do alts = alts + (tonumber(n) or 0) end
        return string.format("Bags: %s\nBank: %s\nOther characters: %s", count(parts.bags or 0),
            count(parts.bank or 0), count(alts))
    end)

    -- Footer note and status line.
    d.note = UI.Text(body, "label", "textDim", { wrap = true,
        text = "The price is checked again at the moment you buy. Anything above 120% of the usual price asks you twice." })
    d.note:SetPoint("BOTTOMLEFT", body, "BOTTOMLEFT", 12, 10)
    d.note:SetPoint("BOTTOMRIGHT", body, "BOTTOMRIGHT", -12, 10)
    d.status = UI.Text(body, "small", "warn", { wrap = true })
    d.status:SetPoint("BOTTOMLEFT", d.note, "TOPLEFT", 0, 6)
    d.status:SetPoint("BOTTOMRIGHT", d.note, "TOPRIGHT", 0, 6)

    -- Commodity section: quantity, average each, vs usual, Buy N for X.
    local cs = CreateFrame("Frame", nil, body)
    cs:SetHeight(124)
    cs:SetPoint("BOTTOMLEFT", d.status, "TOPLEFT", 0, 8)
    cs:SetPoint("BOTTOMRIGHT", d.status, "TOPRIGHT", 0, 8)
    local csRule = UI.Divider(cs, false, "line")
    csRule:SetPoint("TOPLEFT")
    csRule:SetPoint("TOPRIGHT")
    local qtyLabel = UI.Label(cs, "Quantity")
    qtyLabel:SetPoint("TOPLEFT", cs, "TOPLEFT", 0, -18)
    d.stepper = UI.Stepper(cs, { min = 1, max = 1, value = 1, onChange = function(v)
        S.qty = v
        if B.stage == "quoted" then resetBuy() end -- a new quantity needs a new quote
        cancelTimer(B.askTimer)
        B.askTimer, B.askFor, B.askID, B.askEach = nil, nil, nil, nil
        updateBuy()
    end })
    d.stepper:SetPoint("TOPRIGHT", cs, "TOPRIGHT", 0, -10)
    local eachLabel = UI.Text(cs, "body", "textDim", { text = "Average each" })
    eachLabel:SetPoint("TOPLEFT", cs, "TOPLEFT", 0, -50)
    d.each = UI.Money(cs, "body", "text")
    d.each:SetPoint("TOPRIGHT", cs, "TOPRIGHT", 0, -50)
    local vsLabel = UI.Text(cs, "body", "textDim", { text = "Compared with usual" })
    vsLabel:SetPoint("TOPLEFT", cs, "TOPLEFT", 0, -72)
    d.vs = UI.Pill(cs, "-", "neutral")
    d.vs:SetPoint("TOPRIGHT", cs, "TOPRIGHT", 0, -71)
    d.buyCommodity = UI.Button(cs, "Buy", function() onBuyCommodity() end, { kind = "primary", height = 32, width = 100 })
    d.buyCommodity:SetPoint("BOTTOMLEFT", cs, "BOTTOMLEFT", 0, 0)
    d.buyCommodity:SetPoint("BOTTOMRIGHT", cs, "BOTTOMRIGHT", 0, 0)
    d.commodity = cs

    -- Item section: listing line, Bid and Buy now.
    local is = CreateFrame("Frame", nil, body)
    is:SetHeight(80)
    is:SetPoint("BOTTOMLEFT", d.status, "TOPLEFT", 0, 8)
    is:SetPoint("BOTTOMRIGHT", d.status, "TOPRIGHT", 0, 8)
    local isRule = UI.Divider(is, false, "line")
    isRule:SetPoint("TOPLEFT")
    isRule:SetPoint("TOPRIGHT")
    d.listing = UI.Text(is, "small", "text2", { wrap = true, justifyV = "TOP" })
    d.listing:SetPoint("TOPLEFT", is, "TOPLEFT", 0, -10)
    d.listing:SetPoint("TOPRIGHT", is, "TOPRIGHT", 0, -10)
    d.bid = UI.Button(is, "Bid", function() onBid() end, { kind = "normal", height = 32, width = 100,
        tooltip = "Bid", tooltipBody = "Places the lowest bid this listing takes. One press, one bid." })
    d.bid:SetPoint("BOTTOMLEFT", is, "BOTTOMLEFT", 0, 0)
    d.buyItem = UI.Button(is, "Buy now", function() onBuyItem() end, { kind = "primary", height = 32, width = 100,
        tooltip = "Buy now", tooltipBody = "Buys the cheapest listing. Press again for the next one." })
    d.buyItem:SetPoint("BOTTOMRIGHT", is, "BOTTOMRIGHT", 0, 0)
    d.item = is

    -- Tile and half-button widths follow the pane's width.
    local function size()
        local w = pane:GetWidth() - 24
        if w <= 0 then return end
        local half = math.floor((w - 8) / 2)
        for _, t in ipairs({ d.usual, d.lowest, d.perDay, d.own }) do t:SetWidth(half) end
        d.bid:SetWidth(half)
        d.buyItem:SetWidth(half)
    end
    UI.Script(pane, "OnSizeChanged", size, "browse detail size")
    size()
end

local function build(parent, page)
    S.page = page

    -- Search bar and filters (chips from the right).
    local category = UI.Chip(parent, "All categories", function(self)
        self:SetOn(S.category ~= nil)
        openCategoryMenu(self)
    end, { tooltip = "Category", tooltipBody = "Search one part of the auction house." })
    category:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, -1)
    local level = UI.Chip(parent, levelLabel(), function(self)
        self:SetOn(levelActive())
        toggleLevelPop(self)
    end, { tooltip = "Level range", tooltipBody = "Only items you can use at these levels. Pick a range or type your own." })
    level:SetPoint("RIGHT", category, "LEFT", -6, 0)
    S.levelChip = level
    restoreLevel()
    syncLevel()
    local usable = UI.Chip(parent, "Usable by me", function(_, on)
        S.usable = on
        researchIfActive()
    end, { tooltip = "Usable by me", tooltipBody = "Only items this character can use." })
    usable:SetPoint("RIGHT", level, "LEFT", -6, 0)
    local deals = UI.Chip(parent, "Deals only", function(_, on)
        S.deals = on
        applyView()
        updateList()
    end, { tooltip = "Deals only", tooltipBody = "Only items listed at least 5% under their usual price." })
    deals:SetPoint("RIGHT", usable, "LEFT", -6, 0)
    -- The shopping list (AH/Shopping.lua): swaps the results card for its panel.
    local shop = UI.Chip(parent, "Shopping list", function(_, on)
        Browse.ShowShopping(on)
    end, { tooltip = "Shopping list", tooltipBody = "What your craft queue is missing, and what you added by hand. Search them all, then buy them one press at a time." })
    shop:SetPoint("RIGHT", deals, "LEFT", -6, 0)
    S.shopChip = shop
    local search = UI.Input(parent, {
        search = true,
        placeholder = "Search items, or shift-click any item link",
        onEnter = function(text) Browse.Search(text) end,
        onChange = function(text, userInput)
            -- The clear button empties the box: forget the text and the
            -- selected item too.
            if userInput and text == "" then
                S.text = ""
                Browse.ClearSelection()
            end
        end,
    })
    search:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    search:SetPoint("RIGHT", shop, "LEFT", -8, 0)
    S.search = search

    -- Detail pane on the right, results table on the left.
    local pane = UI.Panel(parent, { bg = "panel", border = "line" })
    pane:SetWidth(DETAIL_WIDTH)
    pane:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, -38)
    pane:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -38)
    card:SetPoint("BOTTOMRIGHT", pane, "BOTTOMLEFT", -12, 0)

    buildList(card)
    buildDetail(pane)
    S.card = card

    -- The shopping panel takes the results card's place while it shows.
    local Shopping = ns.Shopping
    if Shopping and type(Shopping.BuildPanel) == "function" then
        local sp = Shopping.BuildPanel(parent)
        if sp then
            sp:SetPoint("TOPLEFT", card, "TOPLEFT", 0, 0)
            sp:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", 0, 0)
            S.shopPanel = sp
        end
    end
    Browse.ShowShopping(S.shopping)
    updateList()
    updateDetail()
end

-- Shows the shopping panel (true) or the search results (false). Works
-- before the page is built: the choice applies when it builds.
function Browse.ShowShopping(on)
    on = (on and S.shopPanel ~= nil or (on and not S.card)) and true or false
    S.shopping = on
    if S.card then S.card:SetShown(not (on and S.shopPanel)) end
    if S.shopPanel then S.shopPanel:SetShown(on) end
    if S.shopChip then S.shopChip:SetOn(on) end
    if on then UI.ClosePopover() end
end

function Browse.IsShoppingShown()
    return S.shopping and S.shopPanel ~= nil and S.shopPanel:IsVisible() or false
end

-- The next browse results within `seconds` are not this page's (the
-- shopping list's one-query key search, T26).
function Browse.QuietResults(seconds)
    S.quietUntil = GetTime() + (tonumber(seconds) or 0)
end

---------------------------------------------------------------------------
-- Shopping list steps (AH/Shopping.lua's Buy next). One press, one step.
---------------------------------------------------------------------------

-- Selects an item by itemID (its base item key) in the detail pane and looks
-- up its listings. A no-op if it is already selected.
function Browse.SelectItem(itemID)
    itemID = tonumber(itemID)
    if not itemID then return end
    if S.sel and S.sel.itemID == itemID then
        if not S.listings and not S.lookup then lookupListings() end
        if updateDetail then updateDetail() end
        return
    end
    local key = C_AuctionHouse.MakeItemKey(itemID)
    if type(key) ~= "table" then return end
    local low = call(Prices, "GetLowest", itemID)
    local listed = call(Prices, "GetListed", itemID)
    local r = { key = key, ks = keyString(key), itemID = itemID, qty = listed, min = low }
    fillRow(r)
    Browse.Select(r)
end

-- What one Buy next press would do for itemID (need = how many to buy):
-- returns kind, text. Kinds: "closed", "select", "lookup", "busy", "none",
-- "quote" (commodity: get the price), "confirm" (commodity: buy at the
-- quote), "buy" (item: buy the cheapest listing), "ask" (the 120% press).
function Browse.ShopState(itemID, need, name)
    name = name or "it"
    need = math.max(1, tonumber(need) or 1)
    if not isOpen() then return "closed", "Visit an auctioneer to buy them." end
    local r = S.sel
    if not r or r.itemID ~= itemID then
        return "select", string.format("Next: %d \195\151 %s. Press Buy next to look it up.", need, name)
    end
    if B.stage == "quoting" then return "busy", "Getting the price..." end
    if B.stage == "buying" then return "busy", "Buying..." end
    if not S.listings then
        if S.lookup then return "lookup", "Looking up " .. name .. "..." end
        if S.lookupTimedOut == itemID then
            return "none", "No answer for " .. name .. ". Skipping it for now."
        end
        return "select", string.format("Next: %d \195\151 %s. Press Buy next to look it up.", need, name)
    end
    if r.isCommodity then
        if B.stage == "quoted" then
            if B.needAsk and not askGiven("commodity", B.itemID, B.quoteUnit) then
                return "ask", "The quote is above the usual price. Press Buy next to go on."
            end
            return "confirm", string.format("Press Buy next to confirm %d for %s.", B.qty or 0, money(B.quoteTotal))
        end
        local avail = availableUnits()
        if avail < 1 then return "none", "Nothing listed for " .. name .. " right now." end
        local n = math.min(need, avail)
        local total = commodityCost(n)
        if B.askFor == "commodity" then return "ask", "Above the usual price. Press Buy next again to buy " .. n .. "." end
        return "quote", string.format("Press Buy next to get the price for %d \195\151 %s (about %s).", n, name, money(total))
    end
    local t = S.target
    if not t or not t.buyout or t.buyout <= 0 then
        return "none", "No buyout listed for " .. name .. " right now."
    end
    if B.askFor == "buy" then return "ask", "Above the usual price. Press Buy next again to buy it." end
    local qty = (t.qty and t.qty > 1) and (t.qty .. " \195\151 ") or ""
    return "buy", string.format("Press Buy next to buy %s%s for %s.", qty, name, money(t.buyout))
end

-- One press of Buy next for itemID. Call ONLY directly inside a button's
-- click: at most one restricted call (PlaceBid, StartCommoditiesPurchase or
-- ConfirmCommoditiesPurchase) happens here, through this page's buy path.
function Browse.ShopStep(itemID, need)
    itemID = tonumber(itemID)
    if not itemID or not isOpen() then return "closed" end
    need = math.max(1, tonumber(need) or 1)
    local r = S.sel
    if not r or r.itemID ~= itemID then
        Browse.SelectItem(itemID)
        return "select"
    end
    if B.stage == "quoting" or B.stage == "buying" then return "busy" end
    if not S.listings then
        if not S.lookup then
            lookupListings()
            updateBuy()
        end
        return "lookup"
    end
    if r.isCommodity then
        if B.stage == "idle" then
            local avail = availableUnits()
            if avail < 1 then return "none" end
            local n = math.min(need, avail)
            if n ~= S.qty then
                S.qty = n
                -- A new quantity needs its own extra press above 120%.
                if B.askFor == "commodity" then
                    cancelTimer(B.askTimer)
                    B.askTimer, B.askFor, B.askID, B.askEach = nil, nil, nil, nil
                end
            end
        end
        onBuyCommodity()
        return "buy"
    end
    if not S.target or not S.target.buyout or S.target.buyout <= 0 then return "none" end
    onBuyItem()
    return "buy"
end

---------------------------------------------------------------------------
-- Painting state into the widgets
---------------------------------------------------------------------------

updateList = function()
    if not S.list then return end
    local list = S.list
    if not isOpen() and #S.rows == 0 then
        list:SetEmpty("Visit an auctioneer", "Browse and buy work while the Auction House is open.")
    elseif S.awaiting and #S.rows == 0 then
        list:SetEmpty("Searching...", "")
    elseif S.failed then
        list:SetEmpty("The search failed", "Try again in a moment.")
    elseif not S.searched then
        list:SetEmpty("Search the auction house", "Type a name and press Enter. Enter with nothing typed lists everything.")
    elseif S.deals and #S.rows > 0 then
        list:SetEmpty("No deals in this search right now.", "Turn off Deals only to see everything.")
    else
        list:SetEmpty("No results", "Try a shorter name, or clear the filters.")
    end
    list:SetItems(S.shown)
    list:SetSelected(S.sel)
    -- The scroll bar may have come or gone, moving the header's columns
    -- (esExtraRight) without resizing it: check Lvl still fits.
    fitLvl()

    local full = true
    if isOpen() and S.sent then full = C_AuctionHouse.HasFullBrowseResults() end
    if S.awaiting and #S.rows > 0 then
        S.countText:SetText(string.format("%s items · loading more...", count(#S.rows)))
    elseif #S.rows > 0 then
        local text = string.format("%s items", count(#S.rows))
        if #S.shown ~= #S.rows then text = string.format("%s of %s items", count(#S.shown), count(#S.rows)) end
        if not full then text = text .. " · more on the auction house" end
        S.countText:SetText(text)
    else
        S.countText:SetText("")
    end
    S.moreButton:SetShown(isOpen() and S.sent and not full and #S.rows > 0)
    S.moreButton:SetEnabled(not S.awaiting)
end

-- Labels, enables and texts of the buy section.
local function paintBuy()
    if not d.body then return end
    local r = S.sel
    d.status:SetText(S.status or "")
    if not r then return end
    local open = isOpen()
    d.refresh:SetEnabled(open and not S.lookup)
    -- A buy or quote request in flight still needs the selection.
    d.close:SetEnabled(B.stage ~= "buying" and B.stage ~= "quoting")

    if r.isCommodity then
        local maxQty = math.max(1, availableUnits())
        d.stepper:SetRange(1, maxQty)
        d.stepper:SetValue(S.qty)
        S.qty = d.stepper:GetValue()
        local total, each = commodityCost(S.qty)
        d.each:SetMoney(each and math.floor(each + 0.5) or nil)
        local p = pctOf(each, r.usual)
        local kindP = "neutral"
        if p and p <= -5 then kindP = "good" elseif p and p >= 10 then kindP = "warn" end
        d.vs:SetPill(pctText(p), kindP)

        local b = d.buyCommodity
        if not open then
            b:SetLabel("Visit an auctioneer to buy")
            b:Disable()
        elseif S.lookup and not S.listings then
            b:SetLabel("Looking up listings...")
            b:Disable()
        elseif B.stage == "quoting" then
            b:SetLabel("Getting the price...")
            b:Disable()
        elseif B.stage == "buying" then
            b:SetLabel("Buying...")
            b:Disable()
        elseif B.stage == "quoted" then
            if B.needAsk and not askGiven("commodity", B.itemID, B.quoteUnit) then
                b:SetLabel("Above usual: press to go on")
            else
                b:SetLabel("Confirm: " .. B.qty .. " for " .. money(B.quoteTotal))
            end
            b:Enable()
        elseif not S.listings then
            b:SetLabel("Press Refresh to look up listings")
            b:Disable()
        elseif not total then
            b:SetLabel(#S.listings == 0 and "Nothing listed" or "Not enough listed")
            b:Disable()
        elseif B.askFor == "commodity" then
            b:SetLabel("Press again to buy " .. S.qty)
            b:Enable()
        else
            b:SetLabel("Buy " .. S.qty .. " for " .. money(total))
            b:Enable()
        end
        return
    end

    -- Items.
    local t = S.target
    if not open then
        d.listing:SetText("Visit an auctioneer to buy.")
    elseif S.lookup and not S.listings then
        d.listing:SetText("Looking up listings...")
    elseif not S.listings then
        d.listing:SetText("")
    elseif not t then
        d.listing:SetText(#S.listings > 0 and "Only your own listings are up." or "Nothing listed right now.")
    else
        local parts = {}
        parts[#parts + 1] = (#S.listings == 1) and "1 listing" or (count(#S.listings) .. " listings")
        if t.qty and t.qty > 1 then parts[#parts + 1] = "cheapest is " .. t.qty .. " for " .. money(t.buyout) end
        if t.seconds and not ns.IsSecret(t.seconds) then
            local h = math.floor(t.seconds / 3600)
            parts[#parts + 1] = (h >= 1) and (h .. " hours left") or "under an hour left"
        end
        if not S.listingsFull then parts[#parts + 1] = "more on the auction house" end
        d.listing:SetText(table.concat(parts, " · "))
    end

    local busy = B.stage ~= "idle"
    local canBuy = open and t and t.buyout and t.buyout > 0 and not busy
    local canBid = open and t and t.minBid and t.minBid > 0 and not busy
    local leading = false
    if t and t.bidder and not ns.IsSecret(t.bidder) and t.bidder == UnitGUID("player") then
        leading = true
        canBid = false
    end
    if B.stage == "buying" and B.kind == "item" then
        d.buyItem:SetLabel("Buying...")
    elseif B.askFor == "buy" and canBuy then
        d.buyItem:SetLabel("Press again")
    else
        d.buyItem:SetLabel("Buy now")
    end
    d.buyItem:SetEnabled(canBuy and true or false)
    if B.stage == "buying" and B.kind == "bid" then
        d.bid:SetLabel("Bidding...")
    elseif leading then
        d.bid:SetLabel("Your bid leads")
    elseif B.askFor == "bid" and canBid then
        d.bid:SetLabel("Press again")
    elseif t and t.minBid and t.minBid > 0 then
        d.bid:SetLabel("Bid " .. money(t.minBid))
    else
        d.bid:SetLabel("Bid")
    end
    d.bid:SetEnabled(canBid and true or false)
end

-- The shopping panel's Buy next follows the same state.
updateBuy = function()
    paintBuy()
    ns.Fire("BrowseBuyUpdated")
end

updateDetail = function()
    if not d.body then return end
    local r = S.sel
    if not r then
        d.body:Hide()
        d.empty:Show()
        return
    end
    d.empty:Hide()
    d.body:Show()
    d.icon:SetItem(r.icon, r.quality)
    d.name:SetText(r.name or "Loading...")
    UI.SetTextStyle(d.name, nil, qualityColor(r.quality) or "text")
    local kind = r.subType or ""
    if r.loaded then
        kind = (kind ~= "" and (kind .. " · ") or "") .. (r.isCommodity and "stackable" or "single listing")
    end
    d.kind:SetText(kind)

    r.usual = call(Prices, "GetUsual", r.itemID)
    drawChart(d.chart, r.itemID, r.usual)

    d.usual.esValue:SetMoney(r.usual)
    local lowest
    if r.isCommodity and S.listings and S.listings[1] then
        lowest = S.listings[1].unit
    elseif not r.isCommodity and S.target and S.target.each then
        lowest = math.floor(S.target.each + 0.5)
    elseif r.unitOK then
        lowest = r.min
    end
    d.lowest.esValue:SetMoney(lowest)
    local perDay = call(Prices, "GetPerDay", r.itemID)
    if perDay == nil then
        d.perDay.esValue:SetText("-")
    elseif perDay < 1 then
        d.perDay.esValue:SetText("Rarely")
    else
        d.perDay.esValue:SetText("~" .. count(math.floor(perDay + 0.5)))
    end
    local owned = call(Inv, "GetOwned", r.itemID)
    d.own.esValue:SetText(owned and count(owned) or "-")

    d.commodity:SetShown(r.isCommodity and true or false)
    d.item:SetShown(not r.isCommodity)
    updateBuy()
end

---------------------------------------------------------------------------
-- Page and signals
---------------------------------------------------------------------------

if Window.RegisterPage then
    Window.RegisterPage("browse", {
        title = "Browse",
        navGroup = "ah",
        order = 10,
        build = build,
        onShow = function()
            updateList()
            updateDetail()
        end,
        onHide = function()
            -- A quote is only good while you look at it.
            if B.stage == "quoting" or B.stage == "quoted" then resetBuy() end
            UI.ClosePopover()
            closeLevelPop()
        end,
    })
end

ns.Listen("AHOpened", function()
    S.sent, S.awaiting, S.failed, S.searched = false, false, false, false
    S.status = nil
    updateList()
    updateDetail()
    if S.sel then lookupListings() end -- opening the AH is a player action
end, "browse ah opened")

ns.Listen("AHClosed", function()
    -- The AH session is gone: any quote or buy in flight is void.
    cancelHandle(S.searchHandle)
    cancelHandle(S.lookupHandle)
    S.searchHandle, S.lookupHandle = nil, nil
    B.stage = "idle" -- CancelCommoditiesPurchase is not needed once closed
    resetBuy()
    S.sent, S.awaiting, S.lookup = false, false, false
    S.listings, S.target = nil, nil
    updateList()
    updateDetail()
end, "browse ah closed")

-- Header labels change width with the font: the Lvl column re-checks its room.
ns.Listen("ThemeChanged", function() ns.After(0, fitLvl, "browse lvl column theme") end, "browse lvl column theme")

ns.Listen("PricesUpdated", function()
    if not S.list or #S.rows == 0 then return end
    ns.Debounce("browse prices", 0.5, function()
        for _, r in ipairs(S.rows) do
            r.usual = call(Prices, "GetUsual", r.itemID)
            r.pct = r.unitOK and pctOf(r.min, r.usual) or nil
        end
        applyView()
        updateList()
        updateDetail()
    end, "browse prices")
end, "browse prices updated")

ns.Listen("InventoryChanged", function()
    if S.sel and d.body and d.body:IsVisible() then updateDetail() end
end, "browse inventory")

-- Shift-clicking an item link while our search box has focus searches it.
-- ChatFrameUtil.InsertLink: V-src, Blizzard_ChatFrameBase/Mainline/ChatFrameUtilOverrides.lua:14.
ns.Listen("PlayerReady", function()
    if Browse.linkHooked then return end
    if type(ChatFrameUtil) == "table" and type(ChatFrameUtil.InsertLink) == "function" then
        Browse.linkHooked = true
        ns.HookSecure(ChatFrameUtil, "InsertLink", function(text)
            if not S.search or not S.search:HasFocus() or type(text) ~= "string" then return end
            if ns.IsSecret(text) or not text:find("item:", 1, true) then return end
            local name = C_Item.GetItemInfo(text)
            if name then
                S.search:SetText(name)
                S.search:ClearFocus()
                Browse.Search(name)
            end
        end, "browse link")
    end
end, "browse link hook")

---------------------------------------------------------------------------
-- Probe (read-only): T4 commodities, T8 browse paging.
---------------------------------------------------------------------------

ns.Probe.Register("browse", function(add)
    local commodities, items = 0, 0
    for _, r in ipairs(S.rows) do
        if r.isCommodity then commodities = commodities + 1 elseif r.loaded then items = items + 1 end
    end
    add("last search: %d rows (%d commodities, %d items) (T4)", #S.rows, commodities, items)
    if isOpen() and S.sent then
        add("HasFullBrowseResults: %s (T8: how many rows per page?)", tostring(C_AuctionHouse.HasFullBrowseResults()))
    end
    add("selected: %s, listings: %s, buy stage: %s", tostring(S.sel and S.sel.name),
        tostring(S.listings and #S.listings), B.stage)
    add("AuctionCategories: %s, shift-click hook: %s",
        type(AuctionCategories) == "table" and tostring(#AuctionCategories) or "not loaded",
        Browse.linkHooked and "on" or "off")
    add("search queue: %s", Scan.Enqueue and "Scan.Enqueue" or "direct (Scan not loaded)")
    add("shopping panel: built %s, shown %s", tostring(S.shopPanel ~= nil), tostring(Browse.IsShoppingShown()))
end)
