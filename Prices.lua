-- EmberSoul Coffers: the price database (GPL-3.0, see Core.lua).
--
-- Stores what the auction house showed us, per market
-- (markets[marketKey].items[itemID], plan section 5):
--   cur = { min, qty, seenAt }       lowest unit buyout now, listed qty, time()
--   d   = { [day] = { min, qty } }   one point per day: the day's lowest min, latest qty
--   w   = { [week] = { min, qty } }  made by Data.PruneMarket from days older than 90
-- Folding and expiry (90 days daily, 104 weeks weekly, 180 days unseen) are
-- done by Data.PruneMarket at login; this file keeps one point per day.
--
-- Capture: every browse page, item search, commodity search (whoever sent
-- it: our pages or the game's own AH window) and every full scan (Scan.lua)
-- is recorded here. No queries are sent from this file.
--
-- Derived numbers:
--   usual   = median of the daily mins over the last 14 days (>= 3 points),
--             else the last seen min.
--   ~per day = listed quantity that disappeared from one daily point to the
--             next, averaged over the days covered (needs >= 4 points over
--             >= 3 days, else nil). Always shown with "~".
-- Cost basis (costBasis[itemID] = { qty, copper }) from our own AH buys and,
-- since chunk 2, from crafted output.
--
-- Public (contract 8.1): Record, BeginBatch, EndBatch, GetUsual, GetLowest,
-- GetPerDay, GetHistory, AddCost, GetCost, ScanAge; chunk 2: AddCraftedCost.
-- Extras: GetListed, MarkGone, CaptureBrowseResults, CaptureItemSearch,
-- CaptureCommoditySearch, ExpectPurchase.
-- Signal: PricesUpdated(marketKey, itemIDs set or nil for many).

local ADDON, ns = ...
local Prices = ns.Prices
local Data = ns.Data

local USUAL_DAYS = 14       -- window for the usual price
local USUAL_MIN_POINTS = 3  -- fewer points: fall back to the last seen min
local PERDAY_DAYS = 14      -- window for ~sells per day
local PERDAY_MIN_POINTS = 4
local PERDAY_MIN_SPAN = 3   -- days covered by the points used
local PERDAY_MAX_GAP = 3    -- daily points further apart are not compared
local MANY = 200            -- more changed items than this: PricesUpdated(key, nil)

local floor = math.floor

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- A usable money / count value: a plain non-negative number, not secret.
local function num(v)
    if ns.IsSecret(v) or type(v) ~= "number" then return nil end
    if v ~= v or v < 0 then return nil end -- NaN or negative
    return v
end

local function items(create)
    local m = Data.Market(create)
    if not m then return nil end
    if type(m.items) ~= "table" then
        if not create then return nil end
        m.items = {}
    end
    return m.items
end

local function row(itemID)
    local list = items(false)
    local r = list and list[itemID]
    if type(r) ~= "table" then return nil end
    return r
end

---------------------------------------------------------------------------
-- Caches for derived numbers. Cleared per item on Record, and fully when
-- the day or the market changes.
---------------------------------------------------------------------------

local usualCache, perDayCache = {}, {}
local cacheDay = nil

local function checkCacheDay()
    local today = Data.Day()
    if cacheDay ~= today then
        usualCache, perDayCache = {}, {}
        cacheDay = today
    end
end

local function forget(itemID)
    usualCache[itemID] = nil
    perDayCache[itemID] = nil
end

ns.Listen("MarketChanged", function()
    usualCache, perDayCache = {}, {}
end, "prices market")

---------------------------------------------------------------------------
-- Batching and the PricesUpdated signal
---------------------------------------------------------------------------

local batchDepth = 0
local pending = nil      -- set of itemIDs changed in this batch
local pendingCount = 0

local function fireChanged(set, count)
    local key = Data.MarketKey()
    if count > MANY then set = nil end
    ns.Fire("PricesUpdated", key, set)
end

local function noteChanged(itemID)
    if batchDepth > 0 then
        pending = pending or {}
        if not pending[itemID] then
            pending[itemID] = true
            pendingCount = pendingCount + 1
        end
    else
        fireChanged({ [itemID] = true }, 1)
    end
end

-- Many records, one PricesUpdated. Calls nest.
function Prices.BeginBatch()
    batchDepth = batchDepth + 1
end

function Prices.EndBatch()
    if batchDepth == 0 then return end
    batchDepth = batchDepth - 1
    if batchDepth > 0 then return end
    local set, count = pending, pendingCount
    pending, pendingCount = nil, 0
    if set and count > 0 then fireChanged(set, count) end
end

---------------------------------------------------------------------------
-- Recording
---------------------------------------------------------------------------

-- Stores one observation: the lowest unit buyout (copper) and the listed
-- quantity of an item, seen at seenAt (time(), default now).
-- No-op unless Data.CanWrite(); secret or bad values are dropped.
-- partial (optional, internal): the observation covers only one variant of
-- the item (an item-level / suffix key from an item search). It may lower
-- the min, but never replaces the listed quantity of the whole item.
function Prices.Record(itemID, minUnitCopper, qty, seenAt, partial)
    if not Data.CanWrite() then return false end
    itemID = num(itemID)
    local minc = num(minUnitCopper)
    qty = num(qty) or 0
    if not itemID or not minc or minc <= 0 then return false end
    itemID = floor(itemID)
    minc = floor(minc)
    qty = floor(qty)
    seenAt = num(seenAt) or time()

    local list = items(true)
    if not list then return false end
    local r = list[itemID]
    if type(r) ~= "table" then
        r = {}
        list[itemID] = r
    end

    -- Latest observation (an older one never replaces a newer one).
    local day = Data.Day(seenAt)
    local cur = r.cur
    if type(cur) ~= "table" or not cur[3] then
        r.cur = { minc, qty, seenAt }
    elseif not partial then
        if seenAt >= cur[3] then r.cur = { minc, qty, seenAt } end
    elseif Data.Day(cur[3]) == day then
        -- One variant, same day: only a lower min counts; qty stays.
        if not cur[1] or minc < cur[1] then cur[1] = minc end
    elseif seenAt > cur[3] then
        -- One variant, newer day: fresh min, keep the last whole-item qty.
        r.cur = { minc, cur[2], seenAt }
    end

    -- Today's daily point: lowest min of the day, latest qty (a partial
    -- observation leaves the qty alone; a new point then has none).
    if type(r.d) ~= "table" then r.d = {} end
    local p = r.d[day]
    if type(p) ~= "table" then
        r.d[day] = { minc, (not partial) and qty or nil }
    else
        if not p[1] or minc < p[1] then p[1] = minc end
        if not partial then p[2] = qty end
    end

    -- How many observations we have (the tooltip's "seen N").
    r.n = (num(r.n) or 0) + 1

    forget(itemID)
    noteChanged(itemID)
    return true
end

-- An item a full scan did not find: nobody is selling it now. Keeps the last
-- price, sets the listed quantity to 0 (and today's point, if there is one).
function Prices.MarkGone(itemID, at)
    if not Data.CanWrite() then return false end
    local r = row(itemID)
    if not r or type(r.cur) ~= "table" then return false end
    if (r.cur[2] or 0) == 0 then return false end
    r.cur[2] = 0
    local p = type(r.d) == "table" and r.d[Data.Day(at)]
    if type(p) == "table" then p[2] = 0 end
    forget(itemID)
    noteChanged(itemID)
    return true
end

---------------------------------------------------------------------------
-- Reading
---------------------------------------------------------------------------

-- Lowest unit buyout last seen, and when (time()). nil if never seen.
function Prices.GetLowest(itemID)
    local r = row(tonumber(itemID))
    local cur = r and r.cur
    if type(cur) ~= "table" or not cur[1] then return nil end
    return cur[1], cur[3]
end

-- How many times the item has been seen on the AH (0 if never).
function Prices.GetSeen(itemID)
    local r = row(tonumber(itemID))
    return r and floor(num(r.n) or 0) or 0
end

-- Listed quantity last seen (0 = nobody was selling), and when.
function Prices.GetListed(itemID)
    local r = row(tonumber(itemID))
    local cur = r and r.cur
    if type(cur) ~= "table" then return nil end
    return cur[2] or 0, cur[3]
end

local function median(list)
    table.sort(list)
    local n = #list
    if n == 0 then return nil end
    if n % 2 == 1 then return list[(n + 1) / 2] end
    return floor((list[n / 2] + list[n / 2 + 1]) / 2 + 0.5)
end

-- Usual price: median of the daily mins over the last 14 days when there are
-- at least 3, else the last seen min. nil if never seen.
function Prices.GetUsual(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    checkCacheDay()
    local cached = usualCache[itemID]
    if cached ~= nil then return cached or nil end
    local r = row(itemID)
    local value = nil
    if r then
        local today = Data.Day()
        local mins = {}
        if type(r.d) == "table" then
            for day, p in pairs(r.d) do
                if today - day < USUAL_DAYS and type(p) == "table" and p[1] then
                    mins[#mins + 1] = p[1]
                end
            end
        end
        if #mins >= USUAL_MIN_POINTS then
            value = median(mins)
        elseif type(r.cur) == "table" then
            value = r.cur[1]
        end
    end
    usualCache[itemID] = value or false
    return value
end

-- ~Sells per day, or nil when the data is thin. Counts listed quantity that
-- disappeared between neighbouring daily points (sold, expired or
-- cancelled: an estimate, always shown with "~").
function Prices.GetPerDay(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    checkCacheDay()
    local cached = perDayCache[itemID]
    if cached ~= nil then return cached or nil end
    local value = nil
    local r = row(itemID)
    if r and type(r.d) == "table" then
        local today = Data.Day()
        local days = {}
        for day, p in pairs(r.d) do
            if today - day < PERDAY_DAYS and type(p) == "table" and p[2] then
                days[#days + 1] = day
            end
        end
        if #days >= PERDAY_MIN_POINTS then
            table.sort(days)
            local gone, span = 0, 0
            for i = 2, #days do
                local gap = days[i] - days[i - 1]
                if gap <= PERDAY_MAX_GAP then
                    local drop = r.d[days[i - 1]][2] - r.d[days[i]][2]
                    if drop > 0 then gone = gone + drop end
                    span = span + gap
                end
            end
            if span >= PERDAY_MIN_SPAN then
                value = gone / span
                if value >= 10 then value = floor(value + 0.5) else value = floor(value * 10 + 0.5) / 10 end
            end
        end
    end
    perDayCache[itemID] = value or false
    return value
end

-- Price history for charts: { { day, min, qty }, ... } ascending, covering
-- the last `days` days. Daily points first; weekly points (placed mid-week)
-- fill the range before the oldest daily point.
function Prices.GetHistory(itemID, days)
    local out = {}
    local r = row(tonumber(itemID))
    if not r then return out end
    days = tonumber(days) or 14
    local today = Data.Day()
    local first = today - days + 1
    local oldestDaily = nil
    if type(r.d) == "table" then
        for day, p in pairs(r.d) do
            if day >= first and day <= today and type(p) == "table" then
                out[#out + 1] = { day, p[1], p[2] }
                if not oldestDaily or day < oldestDaily then oldestDaily = day end
            end
        end
    end
    if type(r.w) == "table" then
        for week, p in pairs(r.w) do
            local day = week * 7 + 3
            if day >= first and (not oldestDaily or day < oldestDaily) and type(p) == "table" then
                out[#out + 1] = { day, p[1], p[2] }
            end
        end
    end
    table.sort(out, function(a, b) return a[1] < b[1] end)
    return out
end

-- Seconds since the last full scan of this market, or nil if none yet.
function Prices.ScanAge()
    local m = Data.Market(false)
    local t = m and tonumber(m.lastFullScan)
    if not t or t <= 0 then return nil end
    return math.max(0, time() - t)
end

---------------------------------------------------------------------------
-- Cost basis: what we paid on the AH (account-wide; items move by mail).
---------------------------------------------------------------------------

-- GetTime() of the last buy our own pages reported (AddCost or
-- ExpectPurchase). The commodity last-quote fallback below skips buys made
-- soon after it, so one purchase is never counted twice.
local ownBuyAt = nil
local OWN_BUY_WINDOW = 120

-- Adds a purchase: qty items for copper in total (internal; no own-buy mark).
local function addCost(itemID, qty, copper)
    if not Data.CanWrite() then return false end
    itemID, qty, copper = num(itemID), num(qty), num(copper)
    if not itemID or not qty or not copper or qty <= 0 then return false end
    local db = Data.db
    if type(db.costBasis) ~= "table" then db.costBasis = {} end
    local c = db.costBasis[itemID]
    if type(c) ~= "table" then
        c = { 0, 0 }
        db.costBasis[itemID] = c
    end
    c[1] = (c[1] or 0) + floor(qty)
    c[2] = (c[2] or 0) + floor(copper)
    return true
end

-- Public: a purchase made from our own pages.
function Prices.AddCost(itemID, qty, copper)
    ownBuyAt = GetTime()
    return addCost(itemID, qty, copper)
end

-- Crafted output (chunk 2): qty items made for copper in total (what the
-- craft that made them cost). It joins the same cost basis as AH buys but
-- never sets the own-buy mark, so the commodity last-quote fallback below is
-- not affected. Craft/Recipes.lua books it on TRADE_SKILL_ITEM_CRAFTED_RESULT.
function Prices.AddCraftedCost(itemID, qty, copper)
    return addCost(itemID, qty, copper)
end

-- Average copper paid each, or nil.
function Prices.GetCost(itemID)
    local db = Data.db
    local c = db and type(db.costBasis) == "table" and db.costBasis[tonumber(itemID)]
    if type(c) ~= "table" or not c[1] or c[1] <= 0 or not c[2] then return nil end
    return floor(c[2] / c[1] + 0.5)
end

-- Purchases waiting for the game to confirm them. Our Browse page may call
-- Prices.ExpectPurchase right after PlaceBid / ConfirmCommoditiesPurchase
-- instead of calling AddCost itself; the cost is then added only once the
-- purchase succeeds. info = { auctionID = n } for an item buyout, or
-- { commodity = true } for a commodity, plus itemID, qty, copper (total).
local expected = {}   -- array of { info, at }
local EXPECT_TTL = 120

function Prices.ExpectPurchase(info)
    if type(info) ~= "table" or not num(info.itemID) or not num(info.qty) or not num(info.copper) then return end
    ownBuyAt = GetTime()
    expected[#expected + 1] = { info = info, at = ownBuyAt }
end

local function takeExpected(match)
    local now = GetTime()
    for i = #expected, 1, -1 do
        local e = expected[i]
        if now - e.at > EXPECT_TTL then
            table.remove(expected, i)
        elseif match(e.info) then
            table.remove(expected, i)
            return e.info
        end
    end
end

-- Item buyouts (AUCTION_HOUSE_PURCHASE_COMPLETED, AuctionHouseDocumentation.lua:1219).
ns.On("AUCTION_HOUSE_PURCHASE_COMPLETED", function(_, auctionID)
    if ns.IsSecret(auctionID) then return end
    local info = takeExpected(function(i) return i.auctionID == auctionID end)
    if info then addCost(info.itemID, info.qty, info.copper) end
end, "prices purchase")

-- Commodities. The quote (COMMODITY_PRICE_UPDATED, :1363) gives the total;
-- COMMODITY_PURCHASED (:1386) says it went through. Buys made in another
-- window (the game's own, or DaylightUI's) are costed from the last quote;
-- buys from our pages call ExpectPurchase or AddCost, which mark ownBuyAt,
-- so the fallback skips them and they are not counted twice.
local lastQuote = nil -- { unit, total, at }

ns.On("COMMODITY_PRICE_UPDATED", function(_, unitPrice, totalPrice)
    unitPrice, totalPrice = num(unitPrice), num(totalPrice)
    if unitPrice and totalPrice then
        lastQuote = { unit = unitPrice, total = totalPrice, at = GetTime() }
    end
end, "prices quote")

ns.On("COMMODITY_PURCHASED", function(_, itemID, quantity)
    itemID, quantity = num(itemID), num(quantity)
    if not itemID or not quantity then return end
    local info = takeExpected(function(i) return i.commodity and i.itemID == itemID end)
    if info then
        addCost(itemID, info.qty, info.copper)
    elseif lastQuote and GetTime() - lastQuote.at < 120
        and not (ownBuyAt and GetTime() - ownBuyAt < OWN_BUY_WINDOW)
        and not (ns.AH.Owner and ns.AH.Owner() == "coffers" and ns.AH.IsParked and ns.AH.IsParked()) then
        addCost(itemID, quantity, lastQuote.unit * quantity)
    end
    lastQuote = nil
end, "prices commodity bought")

---------------------------------------------------------------------------
-- Capture from AH results (read-only; no queries sent here).
---------------------------------------------------------------------------

-- Battle pets share one cage itemID; skip them.
local function plainItemKey(itemKey)
    if type(itemKey) ~= "table" then return nil end
    local id, pet = itemKey.itemID, itemKey.battlePetSpeciesID
    if ns.AnySecret(id, pet) or type(id) ~= "number" then return nil end
    if pet and pet ~= 0 then return nil end
    return id
end

-- Browse rows: { itemKey, totalQuantity, minPrice, ... } (BrowseResultInfo,
-- AuctionHouseDocumentation.lua:1608). Several keys of one itemID (item
-- levels) are merged: lowest min, summed quantity.
function Prices.CaptureBrowseResults(results)
    if type(results) ~= "table" or not Data.CanWrite() then return end
    local merged = {}
    for _, res in ipairs(results) do
        local id = type(res) == "table" and plainItemKey(res.itemKey)
        local price, qty = id and num(res.minPrice), id and num(res.totalQuantity)
        if id and price and price > 0 then
            local m = merged[id]
            if m then
                if price < m[1] then m[1] = price end
                m[2] = m[2] + (qty or 0)
            else
                merged[id] = { price, qty or 0 }
            end
        end
    end
    local now = time()
    Prices.BeginBatch()
    for id, m in pairs(merged) do Prices.Record(id, m[1], m[2], now) end
    Prices.EndBatch()
end

-- One item's listings after an item search (ItemSearchResultInfo :1665).
-- buyoutAmount is the price of the whole auction; per unit = / quantity.
-- UNVERIFIED (T4/T7): Mainline item auctions hold one unit, so this is the
-- same number there; the division only matters if Forever has stacks.
function Prices.CaptureItemSearch(itemKey)
    if not Data.CanWrite() then return end
    local id = plainItemKey(itemKey)
    if not id then return end
    local n = num(C_AuctionHouse.GetNumItemSearchResults(itemKey)) or 0
    local best = nil
    for i = 1, n do
        local res = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if type(res) == "table" then
            local buyout, qty = num(res.buyoutAmount), num(res.quantity)
            if buyout and buyout > 0 then
                local unit = buyout / math.max(qty or 1, 1)
                if not best or unit < best then best = unit end
            end
        end
    end
    if best then
        local total = num(C_AuctionHouse.GetItemSearchResultsQuantity(itemKey)) or 0
        -- A key with an item level or suffix (ItemKey, :1637-1646) is one
        -- variant of the item; browse rows merge all of them. Record it as
        -- partial so it can lower the min but never replace the item's qty.
        local level, suffix = itemKey.itemLevel, itemKey.itemSuffix
        if ns.AnySecret(level, suffix) then level, suffix = 1, 1 end
        local partial = (tonumber(level) or 0) ~= 0 or (tonumber(suffix) or 0) ~= 0
        Prices.Record(id, best, total, nil, partial)
    end
end

-- One commodity's listings (CommoditySearchResultInfo :1620, unitPrice).
function Prices.CaptureCommoditySearch(itemID)
    if not Data.CanWrite() then return end
    itemID = num(itemID)
    if not itemID then return end
    local n = num(C_AuctionHouse.GetNumCommoditySearchResults(itemID)) or 0
    local best = nil
    for i = 1, n do
        local res = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
        local unit = type(res) == "table" and num(res.unitPrice)
        if unit and unit > 0 and (not best or unit < best) then best = unit end
    end
    if best then
        local total = num(C_AuctionHouse.GetCommoditySearchResultsQuantity(itemID)) or 0
        Prices.Record(itemID, best, total)
    end
end

-- Event wiring (AuctionHouseDocumentation.lua:1141-1155, 1397-1415, 1453-1472).
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", function()
    Prices.CaptureBrowseResults(C_AuctionHouse.GetBrowseResults())
end, "prices browse")

ns.On("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", function(_, added)
    Prices.CaptureBrowseResults(added)
end, "prices browse more")

local function onItemSearch(_, itemKey) Prices.CaptureItemSearch(itemKey) end
ns.On("ITEM_SEARCH_RESULTS_UPDATED", onItemSearch, "prices item search")
ns.On("ITEM_SEARCH_RESULTS_ADDED", onItemSearch, "prices item search more")

local function onCommoditySearch(_, itemID) Prices.CaptureCommoditySearch(itemID) end
ns.On("COMMODITY_SEARCH_RESULTS_UPDATED", onCommoditySearch, "prices commodity search")
ns.On("COMMODITY_SEARCH_RESULTS_ADDED", onCommoditySearch, "prices commodity search more")

---------------------------------------------------------------------------
-- Probe
---------------------------------------------------------------------------

ns.Probe.Register("prices", function(add)
    local list = items(false)
    local count, withUsual, sampleID = 0, 0, nil
    if list then
        for id, r in pairs(list) do
            count = count + 1
            if type(r) == "table" and type(r.d) == "table" then
                local n = 0
                for _ in pairs(r.d) do n = n + 1 end
                if n >= USUAL_MIN_POINTS then withUsual = withUsual + 1 end
                if not sampleID and n > 0 then sampleID = id end
            end
        end
    end
    add("market %s: %d items, %d with 3+ daily points, can write: %s",
        tostring(Data.MarketKey()), count, withUsual, tostring(Data.CanWrite()))
    local age = Prices.ScanAge()
    add("last full scan: %s", age and (floor(age / 60) .. " min ago") or "never")
    if sampleID then
        local low, at = Prices.GetLowest(sampleID)
        add("sample item %d: lowest %s (%s s ago), usual %s, ~per day %s, history points %d",
            sampleID, tostring(low), tostring(at and (time() - at)), tostring(Prices.GetUsual(sampleID)),
            tostring(Prices.GetPerDay(sampleID)), #Prices.GetHistory(sampleID, 90))
    end
    local costs = 0
    local db = Data.db
    if db and type(db.costBasis) == "table" then for _ in pairs(db.costBasis) do costs = costs + 1 end end
    add("cost basis items: %d, batch depth: %d, purchases awaiting confirmation: %d", costs, batchDepth, #expected)
end)
