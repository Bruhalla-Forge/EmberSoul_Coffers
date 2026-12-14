-- EmberSoul Coffers: the Insights page (GPL-3.0, see Core.lua).
--
-- Gold > Insights (nav group "gold", after the Ledger). Two columns:
--   * Left, the item picker: a name search, and Recent (items you looked
--     at this session, then items from your ledger), Owned (every item a
--     character on this account holds) and Shopping (your shopping list).
--     The search looks through those and through every item of this
--     market whose name the game already has (no server lookups), spread
--     over frames.
--   * Right, for the picked item: price history (lowest and usual over
--     14D / 30D / 90D, with the listed quantity under it; hover either to
--     read a day), "At a glance" (usual, week trend, 30-day range and how
--     much it swings, in plain words), the "You:" line (how many you own,
--     sold in 30 days from the ledger, average paid), and the day-of-week
--     pattern. Always: your best earners over 30 days (AH sales from the
--     ledger; a click opens that item) and an estimate of how much saved
--     data the addon keeps, counted over frames ("~", plan T13).
-- Read-only: nothing here writes saved data. Other modules are looked up
-- at call time: ns.Prices, ns.Inv, ns.Shopping, ns.Ledger, ns.AH.
-- Public: Insights.ShowItem(itemID).

local ADDON, ns = ...
ns.Insights = ns.Insights or {}
local Insights = ns.Insights
local UI, Theme, Data, Charts = ns.UI, ns.Theme, ns.Data, ns.Charts

local floor, max, min, abs = math.floor, math.max, math.min, math.abs

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local DAY = 86400
local GAP = 12
local PAD = 14
local HEAD_H = 30              -- card heading band
local PICK_W = 236             -- the picker column at its narrowest
local PICK_ROW_H = 34
local ITEM_HEAD_H = 50         -- icon, name and sub line above the cards
local LINE_H = 150             -- price chart
local QTY_H = 58               -- listed-quantity bars under it
local STAT_H = 60
local PATTERN_H = 104          -- day-of-week bars with their labels
local RECENT_MAX = 40
local SEARCH_MAX = 60
local SEARCH_PER_FRAME = 400
local SALES_DAYS = 30
local PATTERN_DAYS = 84        -- 12 whole weeks, inside the daily window
local PATTERN_MIN_POINTS = 14
local STORE_PER_FRAME = 4000   -- saved keys counted per frame (estimate)
local BUDGET = 5 * 1024 * 1024 -- the plan's "under about 5 MB"
local MIDDOT = " \194\183 "
local ENDASH = " \226\128\147 "
local RANGES = {
    { value = 14, label = "14D", tooltip = "Last 14 days" },
    { value = 30, label = "30D", tooltip = "Last 30 days" },
    { value = 90, label = "90D", tooltip = "Last 90 days" },
}
local SOURCES = {
    { value = "recent", label = "Recent", tooltip = "Items you looked at, then items from your ledger." },
    { value = "owned", label = "Owned", tooltip = "Everything your characters hold, in bags and banks." },
    { value = "list", label = "Shopping", tooltip = "Your shopping list." },
}
local EMPTY = {
    recent = { "Nothing yet", "Items you look at, buy or sell show here." },
    owned = { "Nothing owned yet", "Your bags are read as you play; the bank when you visit it." },
    list = { "Your shopping list is empty", "Add items from Browse or What to make." },
}
-- Day numbers are UTC days; day 0 (1 Jan 1970) was a Thursday, so
-- (day + 4) % 7 is 0 for Sunday. Shown Monday first.
local WEEK_ORDER = { 1, 2, 3, 4, 5, 6, 0 }
local DAY_SHORT = { [0] = "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local DAY_LONG = { [0] = "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }

---------------------------------------------------------------------------
-- State (session only)
---------------------------------------------------------------------------

local S = {
    built = false,
    shown = false,
    ui = nil,
    itemID = nil,          -- the picked item
    days = 30,             -- price history range
    source = "recent",     -- picker list
    search = "",
    searchResults = nil,   -- array while a search is active
    searchHandle = nil,
    searching = false,
    viewed = {},           -- itemIDs picked this session, newest first
    sales = nil,           -- itemID -> { qty, copper } over SALES_DAYS (cache)
    earners = nil,         -- HBars items (cache)
    storage = { total = nil, parts = nil, at = nil, running = false, tables = 0 },
    lastPoints = 0,        -- daily points behind the chart (probe)
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function num(v)
    if ns.IsSecret(v) or type(v) ~= "number" then return nil end
    if v ~= v then return nil end
    return v
end

local function ledger()
    local L = ns.Ledger
    if type(L) == "table" and type(L.Recent) == "function" then return L end
    return nil
end

local function prices()
    local P = ns.Prices
    if type(P) == "table" and type(P.GetUsual) == "function" then return P end
    return nil
end

local function ahOpen()
    return ns.AH and type(ns.AH.IsOpen) == "function" and ns.AH.IsOpen() and true or false
end

local function money(c, opts)
    return UI.FormatMoney(c, opts)
end

local function ago(t)
    t = num(t)
    if not t then return nil end
    local d = time() - t
    if d < 60 then return "just now" end
    if d < 3600 then return floor(d / 60) .. " min ago" end
    if d < DAY then return floor(d / 3600) .. " h ago" end
    return floor(d / DAY) .. " d ago"
end

local function bigNumber(n)
    if BreakUpLargeNumbers then return BreakUpLargeNumbers(n) end
    return tostring(n)
end

local function sizeText(bytes)
    if bytes >= 1024 * 1024 then return string.format("%.1f MB", bytes / (1024 * 1024)) end
    return string.format("%d KB", max(1, floor(bytes / 1024 + 0.5)))
end

-- name, icon, quality from the item cache (asks the game when missing).
local function itemInfo(itemID)
    local name, quality, icon
    local ok = pcall(function()
        local _
        name, _, quality, _, _, _, _, _, _, icon = C_Item.GetItemInfo(itemID)
    end)
    if not ok or ns.AnySecret(name, quality, icon) then name, quality, icon = nil, nil, nil end
    if not name and C_Item.RequestLoadItemDataByID then
        pcall(C_Item.RequestLoadItemDataByID, itemID)
    end
    if not icon then
        local ok2, _, _, _, _, ic = pcall(C_Item.GetItemInfoInstant, itemID)
        if ok2 and not ns.IsSecret(ic) then icon = ic end
    end
    return name, icon, quality
end

local function qualityColor(q)
    if num(q) and C_Item.GetItemQualityColor then
        local ok, r, g, b = pcall(C_Item.GetItemQualityColor, q)
        if ok and num(r) and num(g) and num(b) then return { r = r, g = g, b = b, a = 1 } end
    end
    return "text"
end

-- A picker entry for an itemID (names filled from the cache).
local function entry(itemID)
    local name, icon, quality = itemInfo(itemID)
    return { itemID = itemID, name = name, icon = icon, quality = quality }
end

local function byName(a, b)
    local na, nb = a.name, b.name
    if (na ~= nil) ~= (nb ~= nil) then return na ~= nil end
    if na and nb and na ~= nb then return na < nb end
    return a.itemID < b.itemID
end

-- Picks the largest text role that fits the font string in `width`.
local function fitRole(fs, width, roles)
    for i, role in ipairs(roles) do
        UI.SetTextStyle(fs, role)
        if i == #roles or (fs:GetUnboundedStringWidth() or 0) <= width then return end
    end
end

---------------------------------------------------------------------------
-- Data: AH sales from the ledger (best earners and the You line)
---------------------------------------------------------------------------

local function salesByItem()
    if S.sales then return S.sales end
    local out = {}
    local L = ledger()
    if L then
        local since = time() - SALES_DAYS * DAY
        for _, e in ipairs(L.Recent(nil, 1000, "ahSale") or {}) do
            local id, c, t = num(e.itemID), num(e.copper), num(e.t)
            if id and c and t and t >= since then
                local s = out[id]
                if not s then
                    s = { qty = 0, copper = 0 }
                    out[id] = s
                end
                s.qty = s.qty + (num(e.qty) or 1)
                s.copper = s.copper + c
            end
        end
    end
    S.sales = out
    return out
end

local function earnerItems()
    if S.earners then return S.earners end
    local list = {}
    for id, s in pairs(salesByItem()) do
        if s.copper > 0 then
            local name = itemInfo(id)
            list[#list + 1] = { key = id, itemID = id, label = name or ("item " .. id), value = s.copper,
                                tip = "Sold " .. bigNumber(s.qty) .. " in the last " .. SALES_DAYS .. " days, after the cut." }
        end
    end
    table.sort(list, function(a, b)
        if a.value ~= b.value then return a.value > b.value end
        return a.itemID < b.itemID
    end)
    S.earners = list
    return list
end

---------------------------------------------------------------------------
-- Data: the picker lists
---------------------------------------------------------------------------

local function recentPool()
    local out, seen = {}, {}
    for _, id in ipairs(S.viewed) do
        if not seen[id] then
            seen[id] = true
            out[#out + 1] = entry(id)
        end
    end
    local L = ledger()
    if L then
        for _, e in ipairs(L.Recent(nil, 300) or {}) do
            local id = num(e.itemID)
            if id and not seen[id] and #out < RECENT_MAX then
                seen[id] = true
                out[#out + 1] = entry(id)
            end
        end
    end
    return out
end

local function ownedPool()
    local out = {}
    local Inv = ns.Inv
    local set = Inv and type(Inv.GetOwnedSet) == "function" and Inv.GetOwnedSet() or {}
    for id in pairs(set) do
        if num(id) then out[#out + 1] = entry(id) end
    end
    table.sort(out, byName)
    return out
end

local function listPool()
    local out, seen = {}, {}
    local Shopping = ns.Shopping
    local rows = Shopping and type(Shopping.GetList) == "function" and Shopping.GetList() or {}
    for _, r in ipairs(rows) do
        local id = num(r.itemID)
        if id and not seen[id] then
            seen[id] = true
            local e = entry(id)
            e.name = e.name or r.name
            e.icon = e.icon or r.icon
            e.quality = e.quality or r.quality
            out[#out + 1] = e
        end
    end
    return out
end

local function pool(source)
    if source == "owned" then return ownedPool() end
    if source == "list" then return listPool() end
    return recentPool()
end

---------------------------------------------------------------------------
-- Search
---------------------------------------------------------------------------

local renderPicker, render   -- defined below

local function stopSearch()
    if S.searchHandle then S.searchHandle:Cancel() end
    S.searchHandle = nil
    S.searching = false
end

-- Sorts matches: names starting with the text first, then by name.
local function sortMatches(list, text)
    table.sort(list, function(a, b)
        local pa = a.lname and a.lname:sub(1, #text) == text
        local pb = b.lname and b.lname:sub(1, #text) == text
        if pa ~= pb then return pa end
        return byName(a, b)
    end)
end

local function startSearch(text)
    stopSearch()
    text = string.lower((text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
    if text == "" then
        S.searchResults = nil
        renderPicker()
        return
    end
    -- An item link or a number: that item.
    local id = tonumber(text:match("item:(%d+)") or text:match("^#?(%d+)$") or "")
    if id then
        S.searchResults = { entry(id) }
        renderPicker()
        return
    end
    local results, seen = {}, {}
    local function try(itemID, name)
        if seen[itemID] or #results >= SEARCH_MAX or type(name) ~= "string" then return end
        local lname = string.lower(name)
        if lname:find(text, 1, true) then
            seen[itemID] = true
            local e = entry(itemID)
            e.name = e.name or name
            e.lname = lname
            results[#results + 1] = e
        end
    end
    -- The picker's own lists first (cheap, and named).
    for _, source in ipairs({ "recent", "list", "owned" }) do
        for _, e in ipairs(pool(source)) do
            if e.name then try(e.itemID, e.name) end
        end
    end
    sortMatches(results, text)
    S.searchResults = results
    renderPicker()
    -- Then every priced item of this market the game already knows by name.
    local m = Data.Market(false)
    local items = m and type(m.items) == "table" and m.items or nil
    if not items or #results >= SEARCH_MAX or not C_Item.IsItemDataCachedByID then return end
    S.searching = true
    renderPicker()
    S.searchHandle = ns.SpreadPairs(items, SEARCH_PER_FRAME, function(itemID)
        if #results >= SEARCH_MAX or seen[itemID] or not num(itemID) then return end
        local okC, cached = pcall(C_Item.IsItemDataCachedByID, itemID)
        if not okC or not cached or ns.IsSecret(cached) then return end
        local okN, name = pcall(C_Item.GetItemNameByID, itemID)
        if okN and not ns.IsSecret(name) then try(itemID, name) end
    end, function()
        S.searchHandle = nil
        S.searching = false
        sortMatches(results, text)
        S.searchResults = results
        renderPicker()
    end, "insights search")
end

---------------------------------------------------------------------------
-- Data: price history, at a glance, pattern
---------------------------------------------------------------------------

-- Line points (lowest, usual) and bar points (listed) for the same days.
local function historyPoints(itemID, days)
    local P = prices()
    if not P then return {}, {} end
    local line = Charts.PricePoints(itemID, days)
    local qty = {}
    local count = 0
    for _, h in ipairs(P.GetHistory(itemID, days) or {}) do
        local day, q = h.day or h[1], h.qty or h[3]
        if num(day) then
            count = count + 1
            if num(q) then qty[day] = q end
        end
    end
    S.lastPoints = count
    local bars = {}
    for i, p in ipairs(line) do bars[i] = { x = p.x, up = qty[p.x] } end
    return line, bars
end

-- Daily lows over the last `days` days: array of { day, low }.
local function lows(itemID, days)
    local P = prices()
    local out = {}
    if not P then return out end
    for _, h in ipairs(P.GetHistory(itemID, days) or {}) do
        local day, low = h.day or h[1], h.min or h[2]
        if num(day) and num(low) and low > 0 then out[#out + 1] = { day = day, low = low } end
    end
    return out
end

local function glance(itemID)
    local P = prices()
    local g = {}
    if not P then return g end
    g.usual = num(P.GetUsual(itemID))
    g.perDay = num(P.GetPerDay(itemID))
    local low, seenAt = P.GetLowest(itemID)
    g.lowest, g.seenAt = num(low), num(seenAt)

    -- Week trend: today's usual against the usual a week ago.
    local pts = Charts.PricePoints(itemID, 14)
    local now, before = pts[#pts], pts[#pts - 7]
    local u1, u0 = now and num(now.usual), before and num(before.usual)
    if u1 and u0 and u0 > 0 then g.trend = (u1 - u0) * 100 / u0 end

    -- 30-day range and swings (spread of the daily lows).
    local list = lows(itemID, 30)
    if #list > 0 then
        local lo, hi, sum = math.huge, 0, 0
        for _, p in ipairs(list) do
            lo, hi, sum = min(lo, p.low), max(hi, p.low), sum + p.low
        end
        g.lo, g.hi = lo, hi
        if #list >= 5 then
            local mean = sum / #list
            local var = 0
            for _, p in ipairs(list) do var = var + (p.low - mean) ^ 2 end
            g.cv = math.sqrt(var / #list) / mean
        end
    end
    g.points = #list
    return g
end

local function swingWords(cv)
    if not cv then return nil end
    if cv < 0.05 then return "Steady" end
    if cv < 0.15 then return "Small swings" end
    if cv < 0.30 then return "Big swings" end
    return "Wild swings"
end

-- Day-of-week: each day's low against its week's average, averaged per
-- weekday (so a price that rises over the weeks does not tilt it).
-- Returns bar points (Monday first) and a sentence, or nil and a reason.
local function pattern(itemID)
    local list = lows(itemID, PATTERN_DAYS)
    if #list < PATTERN_MIN_POINTS then
        return nil, "Needs about two weeks of prices to show a pattern."
    end
    local weeks = {}
    for _, p in ipairs(list) do
        local w = floor(p.day / 7)
        local wk = weeks[w]
        if not wk then
            wk = { sum = 0, n = 0 }
            weeks[w] = wk
        end
        wk.sum, wk.n = wk.sum + p.low, wk.n + 1
    end
    local sum, n = {}, {}
    for _, p in ipairs(list) do
        local wk = weeks[floor(p.day / 7)]
        if wk.n >= 3 then
            local wd = (p.day + 4) % 7
            sum[wd] = (sum[wd] or 0) + p.low / (wk.sum / wk.n)
            n[wd] = (n[wd] or 0) + 1
        end
    end
    local points, have = {}, 0
    local cheap, dear
    for i, wd in ipairs(WEEK_ORDER) do
        local pct
        if n[wd] and n[wd] > 0 then
            pct = (sum[wd] / n[wd] - 1) * 100
            have = have + 1
            if not cheap or pct < cheap.pct then cheap = { wd = wd, pct = pct } end
            if not dear or pct > dear.pct then dear = { wd = wd, pct = pct } end
        end
        points[i] = { x = i, label = DAY_SHORT[wd], pct = pct,
                      up = (pct and pct > 0) and pct or nil, down = (pct and pct < 0) and -pct or nil }
    end
    if have < 5 or not cheap or not dear then
        return nil, "Needs prices on more days of the week to show a pattern."
    end
    local spread = dear.pct - cheap.pct
    local text
    if spread < 3 then
        text = "No clear weekly pattern: the price is about the same every day."
    else
        text = string.format("Usually cheapest on %s and dearest on %s, about %d%% apart.",
            DAY_LONG[cheap.wd], DAY_LONG[dear.wd], floor(spread + 0.5))
    end
    return points, text
end

-- "You: own 24 (20 in bags, 4 in the bank) · sold 60 for 12g in 30 days · paid 1g 2s each on average"
local function youLine(itemID)
    local parts = {}
    local Inv = ns.Inv
    if Inv and type(Inv.GetOwned) == "function" then
        local total, where = Inv.GetOwned(itemID)
        total = num(total) or 0
        if total > 0 then
            local bits = {}
            if where then
                if (num(where.bags) or 0) > 0 then bits[#bits + 1] = bigNumber(where.bags) .. " in bags" end
                if (num(where.bank) or 0) > 0 then bits[#bits + 1] = bigNumber(where.bank) .. " in the bank" end
                local alts = 0
                for _, c in pairs(type(where.alts) == "table" and where.alts or {}) do alts = alts + (num(c) or 0) end
                if alts > 0 then bits[#bits + 1] = bigNumber(alts) .. " on other characters" end
            end
            parts[#parts + 1] = "own " .. bigNumber(total) .. (#bits > 0 and (" (" .. table.concat(bits, ", ") .. ")") or "")
        else
            parts[#parts + 1] = "own none"
        end
    end
    local s = salesByItem()[itemID]
    if s and s.qty > 0 then
        parts[#parts + 1] = "sold " .. bigNumber(s.qty) .. " for " .. money(s.copper, { style = "plain" })
            .. " in " .. SALES_DAYS .. " days"
    elseif ledger() then
        parts[#parts + 1] = "sold none in " .. SALES_DAYS .. " days"
    end
    local P = prices()
    local cost = P and type(P.GetCost) == "function" and num(P.GetCost(itemID)) or nil
    if cost then parts[#parts + 1] = "paid " .. money(cost, { style = "plain" }) .. " each on average" end
    if #parts == 0 then return "You: nothing known yet." end
    return "You: " .. table.concat(parts, MIDDOT)
end

---------------------------------------------------------------------------
-- Storage estimate: walks the saved table over frames and adds up the
-- size each entry takes in the SavedVariables file (indent, key, value,
-- punctuation; list entries carry their " -- [n]" comment). An estimate.
---------------------------------------------------------------------------

local function keySize(k)
    if type(k) == "number" then return #tostring(k) + 2 end
    return #tostring(k) + 4
end

local function valueSize(v)
    local t = type(v)
    if t == "number" then return #tostring(v) end
    if t == "string" then return #v + 2 end
    if t == "boolean" then return v and 4 or 5 end
    return 4
end

-- One table's own entries; child tables are pushed onto the stack.
-- Returns bytes, keys counted.
local function tableSize(tbl, depth, part, stack)
    local bytes, keys = 0, 0
    local n = #tbl
    for k, v in pairs(tbl) do
        keys = keys + 1
        local isList = type(k) == "number" and k >= 1 and k <= n and k % 1 == 0
        local head = isList and (depth + 10 + #tostring(k)) or (depth + keySize(k) + 3 + 2)
        if type(v) == "table" then
            bytes = bytes + head + 2 + depth + 1     -- "{", newline, closing indent and "}"
            stack[#stack + 1] = { v, depth + 1, part }
        else
            bytes = bytes + head + valueSize(v)
        end
    end
    return bytes, keys
end

local function startStorage()
    local st = S.storage
    if st.running or not Data.db then return end
    st.running = true
    local parts = { prices = 0, ledger = 0, recipes = 0, other = 0 }
    local stack = {}
    local db = Data.db
    -- Top level: markets are prices; inside each character, ledger and
    -- prof (recipes) are their own parts; the rest is "other".
    for k, v in pairs(db) do
        local head = 1 + keySize(k) + 5
        if k == "chars" and type(v) == "table" then
            parts.other = parts.other + head + 4
            for ck, c in pairs(v) do
                parts.other = parts.other + 2 + keySize(ck) + 9
                if type(c) == "table" then
                    for f, fv in pairs(c) do
                        local part = (f == "ledger" and "ledger") or (f == "prof" and "recipes") or "other"
                        if type(fv) == "table" then
                            parts[part] = parts[part] + 3 + keySize(f) + 9
                            stack[#stack + 1] = { fv, 4, part }
                        else
                            parts[part] = parts[part] + 3 + keySize(f) + 5 + valueSize(fv)
                        end
                    end
                end
            end
        elseif type(v) == "table" then
            local part = (k == "markets") and "prices" or "other"
            parts[part] = parts[part] + head + 4
            stack[#stack + 1] = { v, 2, part }
        else
            parts.other = parts.other + head + valueSize(v)
        end
    end
    local tables = 0
    local step
    step = ns.Guard(function()
        if not st.running then return end
        local budget = STORE_PER_FRAME
        while budget > 0 and #stack > 0 do
            local job = stack[#stack]
            stack[#stack] = nil
            local bytes, keys = tableSize(job[1], job[2], job[3], stack)
            parts[job[3]] = parts[job[3]] + bytes
            budget = budget - max(1, keys)
            tables = tables + 1
        end
        if #stack > 0 then
            C_Timer.After(0, step)
            return
        end
        st.parts = parts
        st.total = parts.prices + parts.ledger + parts.recipes + parts.other + 32
        st.at = time()
        st.tables = tables
        st.running = false
        if S.built and S.shown then render() end
    end, "insights storage")
    C_Timer.After(0, step)
end

---------------------------------------------------------------------------
-- Building the page
---------------------------------------------------------------------------

local function selectItem(itemID)
    itemID = num(tonumber(itemID))
    if not itemID then return end
    S.itemID = itemID
    for i = #S.viewed, 1, -1 do
        if S.viewed[i] == itemID then table.remove(S.viewed, i) end
    end
    table.insert(S.viewed, 1, itemID)
    while #S.viewed > RECENT_MAX do table.remove(S.viewed) end
end

local function cardTitle(card, text)
    local fs = UI.Text(card, "head", "text", { text = text })
    fs:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -PAD + 1)
    return fs
end

local function cardNote(card)
    local fs = UI.Text(card, "small", "textDim", { justify = "RIGHT" })
    fs:SetPoint("TOPRIGHT", card, "TOPRIGHT", -PAD, -PAD - 3)
    return fs
end

local function makeStat(parent, label, tip)
    local f = CreateFrame("Frame", nil, parent)
    f:EnableMouse(true)
    f.esLabel = UI.Label(f, label)
    f.esLabel:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
    f.esLabel:SetPoint("RIGHT", f, "RIGHT", 0, 0)
    f.esValue = UI.Text(f, "head", "text")
    f.esValue:SetPoint("TOPLEFT", f.esLabel, "BOTTOMLEFT", 0, -6)
    f.esValue:SetPoint("RIGHT", f, "RIGHT", 0, 0)
    f.esSub = UI.Text(f, "small", "textDim")
    f.esSub:SetPoint("TOPLEFT", f.esValue, "BOTTOMLEFT", 0, -4)
    f.esSub:SetPoint("RIGHT", f, "RIGHT", 0, 0)
    UI.AttachTooltip(f, label, tip)
    UI.TruncTooltip(f.esSub, f)
    return f
end

local function setStat(f, value, sub, color)
    f.esValue:SetText(value or "-")
    UI.SetTextStyle(f.esValue, nil, color or "text")
    f.esSub:SetText(sub or "")
end

-- Two lines (name and sub) need more room at large font sizes.
local function pickRowHeight()
    return max(PICK_ROW_H, math.ceil((Theme.Get().fontSize * 2 - 1) * 1.2) + 6)
end

local function createPickRow(row)
    row.esIcon = UI.ItemIcon(row, 24)
    row.esIcon:SetPoint("LEFT", row, "LEFT", 12, 0)
    row.esName = UI.Text(row, "body", "text")
    row.esName:SetPoint("BOTTOMLEFT", row.esIcon, "RIGHT", 8, 0)
    row.esName:SetPoint("RIGHT", row, "RIGHT", -8, 0)
    row.esSub = UI.Text(row, "small", "textDim")
    row.esSub:SetPoint("TOPLEFT", row.esIcon, "RIGHT", 8, -2)
    row.esSub:SetPoint("RIGHT", row, "RIGHT", -8, 0)
end

local function updatePickRow(row, e)
    if not e.name or not e.icon then
        local name, icon, quality = itemInfo(e.itemID)
        e.name, e.icon, e.quality = e.name or name, e.icon or icon, e.quality or quality
    end
    row.esIcon:SetItem(e.icon, e.quality)
    row.esName:SetText(e.name or ("Item " .. e.itemID))
    UI.SetTextStyle(row.esName, nil, qualityColor(e.quality))
    local P = prices()
    local usual = P and num(P.GetUsual(e.itemID)) or nil
    row.esSub:SetText(usual and ("usual " .. money(usual)) or "no price yet")
end

local layoutRight   -- defined below

local function build(parent, page)
    local ui = {}
    S.ui = ui
    ui.parent = parent

    -- Picker column.
    local pick = UI.Panel(parent, { bg = "panel", border = "line" })
    pick:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    pick:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 0)
    pick:SetWidth(PICK_W)
    ui.pick = pick
    ui.search = UI.Input(pick, { search = true, placeholder = "Search items",
        onChange = function(text)
            S.search = text or ""
            ns.Debounce("insights search", 0.25, function() startSearch(S.search) end, "insights search")
        end,
        onEnter = function(text) startSearch(text) end })
    ui.search:SetPoint("TOPLEFT", pick, "TOPLEFT", 10, -10)
    ui.search:SetPoint("TOPRIGHT", pick, "TOPRIGHT", -10, -10)
    UI.AttachTooltip(ui.search, "Search items", "Part of a name, or an item number. Finds items the game has already seen.")
    ui.source = UI.Segmented(pick, SOURCES, function(value)
        S.source = value
        if S.search ~= "" then
            ui.search:SetText("")
            S.search = ""
            stopSearch()
            S.searchResults = nil
        end
        renderPicker()
        ui.pickList:ScrollToIndex(1)
    end, { value = S.source, equal = true })
    ui.source:SetPoint("TOP", ui.search, "BOTTOM", 0, -8)
    ui.pickList = UI.ScrollList(pick, {
        rowHeight = pickRowHeight(),
        selectable = true,
        keyOf = function(e) return e.itemID end,
        createRow = createPickRow,
        updateRow = updatePickRow,
        onClick = function(e)
            selectItem(e.itemID)
            render()
        end,
        onEnter = function(e, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(e.itemID)
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    ui.pickList:SetPoint("TOPLEFT", pick, "TOPLEFT", 1, -(10 + Theme.Get().controlHeight + 2 + 8 + Theme.Get().controlHeight + 8))
    ui.pickList:SetPoint("BOTTOMRIGHT", pick, "BOTTOMRIGHT", -1, 4)

    -- Right side: one scroll area.
    ui.area = Charts.ScrollArea(parent, function(width) return layoutRight(width) end)
    ui.area:SetPoint("TOPLEFT", pick, "TOPRIGHT", GAP, 0)
    ui.area:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    local child = ui.area.esChild
    ui.child = child

    -- No item picked.
    ui.noItem = UI.Empty(child, "Pick an item",
        "Search by name, or pick one from your recent items, what you own or your shopping list.")

    -- Item head: icon, name, sub line, Find at the AH.
    local head = CreateFrame("Frame", nil, child)
    head:SetHeight(ITEM_HEAD_H)
    head:EnableMouse(true)
    ui.head = head
    ui.icon = UI.ItemIcon(head, 40)
    ui.icon:SetPoint("LEFT", head, "LEFT", 0, 0)
    ui.icon:EnableMouse(true)
    UI.Script(ui.icon, "OnEnter", function(self)
        if not S.itemID then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetItemByID(S.itemID)
        GameTooltip:Show()
    end, "insights icon enter")
    UI.Script(ui.icon, "OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "insights icon leave")
    ui.find = UI.Button(head, "Find at the AH", function()
        local Browse = ns.AH and ns.AH.Browse
        if not (S.itemID and ahOpen() and Browse and type(Browse.SelectItem) == "function") then return end
        ns.OpenPage("browse")
        Browse.SelectItem(S.itemID)
    end, { height = 26, tooltip = "Find at the AH",
           tooltipBody = "Opens it on Browse with its listings. Works while you are at an auctioneer." })
    ui.find:SetPoint("RIGHT", head, "RIGHT", 0, 0)
    ui.name = UI.Text(head, "head", "text")
    ui.name:SetPoint("BOTTOMLEFT", ui.icon, "RIGHT", 12, 2)
    ui.name:SetPoint("RIGHT", ui.find, "LEFT", -12, 0)
    ui.headSub = UI.Text(head, "small", "textDim")
    ui.headSub:SetPoint("TOPLEFT", ui.icon, "RIGHT", 12, -3)
    ui.headSub:SetPoint("RIGHT", ui.find, "LEFT", -12, 0)
    UI.TruncTooltip(ui.name, head)
    UI.TruncTooltip(ui.headSub, head)

    -- Price history.
    local chartCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.chartCard = chartCard
    ui.chartTitle = cardTitle(chartCard, "Price history")
    ui.range = Charts.RangeChips(chartCard, RANGES, function(value)
        S.days = value
        render()
    end, { value = S.days })
    ui.range:SetPoint("TOPRIGHT", chartCard, "TOPRIGHT", -PAD, -PAD + 4)
    local syncing = false
    local function sync(other)
        return function(_, i)
            if syncing then return end
            syncing = true
            if other() then other():esHover(i) end
            syncing = false
        end
    end
    ui.line = Charts.Line(chartCard, {
        height = LINE_H, legend = true,
        series = Charts.PriceSeries(),
        emptyText = "No prices seen in this range yet.",
        onHover = sync(function() return ui.qty end),
    })
    ui.line:SetPoint("TOPLEFT", chartCard, "TOPLEFT", PAD, -(PAD + HEAD_H))
    ui.line:SetPoint("TOPRIGHT", chartCard, "TOPRIGHT", -PAD, -(PAD + HEAD_H))
    ui.qty = Charts.Bars(chartCard, {
        height = QTY_H, xLabels = true,
        up = { label = "listed", color = "highlight2", color2 = "highlight2" },
        formatValue = function(v) return bigNumber(floor(v + 0.5)) end,
        emptyText = "No listed counts yet.",
        onHover = sync(function() return ui.line end),
    })
    ui.qty:SetPoint("TOPLEFT", ui.line, "BOTTOMLEFT", 0, -8)
    ui.qty:SetPoint("TOPRIGHT", ui.line, "BOTTOMRIGHT", 0, -8)

    -- At a glance and the You line.
    local glanceCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.glanceCard = glanceCard
    cardTitle(glanceCard, "At a glance")
    ui.stats = {
        usual = makeStat(glanceCard, "Usual", "The middle of the daily lowest prices over the last 14 days."),
        trend = makeStat(glanceCard, "Week trend", "How the usual price moved over the last 7 days."),
        range = makeStat(glanceCard, "30-day range", "The lowest and highest daily lowest price in 30 days."),
        swings = makeStat(glanceCard, "Swings", "How much the daily lowest price moves around its average."),
    }
    ui.statOrder = { "usual", "trend", "range", "swings" }
    ui.youLine = UI.Divider(glanceCard, false, "line")
    ui.you = UI.Text(glanceCard, "body", "text2", { wrap = true, justifyV = "TOP" })

    -- Day of the week.
    local patternCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.patternCard = patternCard
    ui.patternTitle = cardTitle(patternCard, "Day of the week")
    ui.patternNote = cardNote(patternCard)
    ui.patternNote:SetText("last 12 weeks")
    ui.pattern = Charts.Bars(patternCard, {
        height = PATTERN_H, xLabels = true, downShare = 0.5,
        up = { label = "dearer", color = "warn", color2 = "warn" },
        down = { label = "cheaper", color = "good" },
        formatValue = function(_, _, point)
            return point.pct and string.format("%+.1f%%", point.pct) or "-"
        end,
        formatX = function(point) return DAY_LONG[(point.x and WEEK_ORDER[point.x]) or 0] or "" end,
        emptyText = "",
    })
    ui.pattern:SetPoint("TOPLEFT", patternCard, "TOPLEFT", PAD, -(PAD + HEAD_H))
    ui.pattern:SetPoint("TOPRIGHT", patternCard, "TOPRIGHT", -PAD, -(PAD + HEAD_H))
    ui.patternText = UI.Text(patternCard, "small", "textDim", { wrap = true, justifyV = "TOP" })

    -- Best earners.
    local earnCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.earnCard = earnCard
    ui.earnTitle = cardTitle(earnCard, "Best earners")
    ui.earnNote = cardNote(earnCard)
    ui.earnNote:SetText("last " .. SALES_DAYS .. " days")
    ui.earners = Charts.HBars(earnCard, { color = "highlight", maxRows = 8, noShare = false,
        onClick = function(item)
            selectItem(item.itemID)
            render()
        end, clickHint = "Click to see its prices.",
        emptyText = "Sell something on the auction house and your best sellers show here." })
    ui.earners:SetPoint("TOPLEFT", earnCard, "TOPLEFT", PAD - 4, -(PAD + HEAD_H))
    ui.earners:SetPoint("TOPRIGHT", earnCard, "TOPRIGHT", -PAD + 4, -(PAD + HEAD_H))

    -- Saved data estimate.
    local store = UI.Panel(child, { bg = "panel", border = "line" })
    ui.storeCard = store
    ui.storeTitle = cardTitle(store, "Saved data")
    ui.recount = UI.Button(store, "Count again", function() startStorage(); render() end,
        { kind = "ghost", height = 24, role = "small", tooltip = "Count again",
          tooltipBody = "Counts the addon's saved data again. It takes a moment and nothing is changed." })
    ui.recount:SetPoint("TOPRIGHT", store, "TOPRIGHT", -PAD + 6, -PAD + 4)
    ui.storeValue = UI.Text(store, "body", "text")
    ui.storeValue:SetPoint("TOPLEFT", store, "TOPLEFT", PAD, -(PAD + HEAD_H))
    ui.storeBar = UI.ProgressBar(store, { height = 8 })
    ui.storeBar:SetPoint("TOPLEFT", ui.storeValue, "BOTTOMLEFT", 0, -8)
    ui.storeBar:SetPoint("RIGHT", store, "RIGHT", -PAD, 0)
    ui.storeParts = UI.Text(store, "small", "textDim", { wrap = true, justifyV = "TOP" })
    UI.AttachTooltip(ui.storeCard, "Saved data", "An estimate of the addon's saved file. Above about 5 MB, logging in can slow down: old prices are trimmed on their own.")
    ui.storeCard:EnableMouse(true)

    UI.Script(parent, "OnSizeChanged", function(self)
        -- The picker widens for wide segment labels (big fonts).
        local want = max(PICK_W, ui.source:GetWidth() + 20)
        ui.pick:SetWidth(min(want, floor((self:GetWidth() or 0) * 0.4)))
    end, "insights size")

    S.built = true
end

---------------------------------------------------------------------------
-- Layout of the right side (any width; the scroll area handles height)
---------------------------------------------------------------------------

local function place(frame, x, y, w, h)
    frame:ClearAllPoints()
    frame:SetPoint("TOPLEFT", S.ui.child, "TOPLEFT", x, -y)
    frame:SetSize(max(1, w), max(1, h))
    frame:Show()
end

local function patternHeight(width)
    local ui = S.ui
    local textH = UI.FitTextHeight(ui.patternText, width - PAD * 2)
    ui.patternText:ClearAllPoints()
    if ui.pattern:IsShown() then
        ui.patternText:SetPoint("TOPLEFT", ui.pattern, "BOTTOMLEFT", 0, -8)
    else
        ui.patternText:SetPoint("TOPLEFT", ui.patternCard, "TOPLEFT", PAD, -(PAD + HEAD_H))
    end
    return PAD + HEAD_H + (ui.pattern:IsShown() and (PATTERN_H + 8) or 0) + textH + PAD
end

local function earnersHeight()
    return PAD + HEAD_H + S.ui.earners:GetNeededHeight() + PAD - 4
end

layoutRight = function(width)
    local ui = S.ui
    if not ui or not S.built then return 0 end
    local y = 0
    if S.itemID then
        ui.noItem:Hide()
        place(ui.head, 0, y, width, ITEM_HEAD_H)
        y = y + ITEM_HEAD_H + GAP

        local chartH = PAD + HEAD_H + LINE_H + 8 + QTY_H + PAD - 2
        place(ui.chartCard, 0, y, width, chartH)
        local room = width - PAD * 2 - ui.range:GetWidth() - 12
        ui.chartTitle:SetShown((ui.chartTitle:GetUnboundedStringWidth() or 0) <= room)
        y = y + chartH + GAP

        -- Stats: four across, or two by two.
        local inner = width - PAD * 2
        local cols = (inner >= 560) and 4 or 2
        local sw = floor((inner - GAP * (cols - 1)) / cols)
        -- Widths first (the value shrinks to fit), then the height the texts need.
        for _, key in ipairs(ui.statOrder) do
            local f = ui.stats[key]
            f:SetWidth(sw)
            fitRole(f.esValue, sw, { "head", "body", "small" })
        end
        local statH = STAT_H
        for _, key in ipairs(ui.statOrder) do
            local f = ui.stats[key]
            statH = max(statH, math.ceil(f.esLabel:GetStringHeight() or 0) + 6
                + math.ceil(f.esValue:GetStringHeight() or 0) + 4
                + math.ceil(f.esSub:GetStringHeight() or 0))
        end
        for i, key in ipairs(ui.statOrder) do
            local f = ui.stats[key]
            local col, row = (i - 1) % cols, floor((i - 1) / cols)
            f:ClearAllPoints()
            f:SetPoint("TOPLEFT", ui.glanceCard, "TOPLEFT", PAD + col * (sw + GAP), -(PAD + HEAD_H + row * (statH + 8)))
            f:SetSize(sw, statH)
        end
        local rows = floor((#ui.statOrder + cols - 1) / cols)
        local statsBottom = PAD + HEAD_H + rows * statH + (rows - 1) * 8
        ui.youLine:ClearAllPoints()
        ui.youLine:SetPoint("TOPLEFT", ui.glanceCard, "TOPLEFT", PAD, -(statsBottom + 6))
        ui.youLine:SetPoint("TOPRIGHT", ui.glanceCard, "TOPRIGHT", -PAD, -(statsBottom + 6))
        ui.you:ClearAllPoints()
        ui.you:SetPoint("TOPLEFT", ui.glanceCard, "TOPLEFT", PAD, -(statsBottom + 16))
        local youH = UI.FitTextHeight(ui.you, inner)
        local glanceH = statsBottom + 16 + youH + PAD
        place(ui.glanceCard, 0, y, width, glanceH)
        y = y + glanceH + GAP

        -- Day of the week beside Best earners (stacked when narrow).
        if width >= 600 then
            local w1 = floor((width - GAP) / 2)
            local w2 = width - w1 - GAP
            local h = max(patternHeight(w1), earnersHeight())
            place(ui.patternCard, 0, y, w1, h)
            place(ui.earnCard, w1 + GAP, y, w2, h)
            y = y + h + GAP
        else
            local h1 = patternHeight(width)
            place(ui.patternCard, 0, y, width, h1)
            y = y + h1 + GAP
            local h2 = earnersHeight()
            place(ui.earnCard, 0, y, width, h2)
            y = y + h2 + GAP
        end
    else
        ui.head:Hide()
        ui.chartCard:Hide()
        ui.glanceCard:Hide()
        ui.patternCard:Hide()
        ui.noItem:ClearAllPoints()
        ui.noItem:SetPoint("TOP", ui.child, "TOPLEFT", floor(width / 2), -24)
        ui.noItem:Show()
        y = 24 + 150 + GAP
        local h = earnersHeight()
        place(ui.earnCard, 0, y, width, h)
        y = y + h + GAP
    end
    -- Notes beside card titles only when they fit.
    for _, pair in ipairs({ { ui.earnCard, ui.earnNote, ui.earnTitle }, { ui.patternCard, ui.patternNote, ui.patternTitle } }) do
        local cw = pair[1]:GetWidth() or 0
        local noteW = pair[2]:GetUnboundedStringWidth() or 0
        local titleW = pair[3]:GetUnboundedStringWidth() or 0
        pair[2]:SetShown(noteW + titleW + PAD * 2 + 12 <= cw)
    end

    -- Saved data.
    ui.storeParts:ClearAllPoints()
    ui.storeParts:SetPoint("TOPLEFT", ui.storeBar, "BOTTOMLEFT", 0, -8)
    local partsH = UI.FitTextHeight(ui.storeParts, width - PAD * 2)
    local valueH = max(14, math.ceil(ui.storeValue:GetStringHeight() or 14))
    local storeH = PAD + HEAD_H + valueH + 8 + 8 + 8 + partsH + PAD
    place(ui.storeCard, 0, y, width, storeH)
    y = y + storeH
    return y
end

---------------------------------------------------------------------------
-- Filling the page
---------------------------------------------------------------------------

renderPicker = function()
    if not S.built then return end
    local ui = S.ui
    local items
    if S.searchResults then
        items = S.searchResults
        if S.searching then
            ui.pickList:SetEmpty("Searching", "Looking through the items this market has seen.")
        else
            ui.pickList:SetEmpty("No matches", "Only items the game has already seen show here. Try part of the name.")
        end
    else
        items = pool(S.source)
        local e = EMPTY[S.source] or EMPTY.recent
        ui.pickList:SetEmpty(e[1], e[2])
    end
    ui.pickList:SetItems(items)
    ui.pickList:SetSelected(S.itemID and { itemID = S.itemID } or nil)
end

local function renderItem()
    local ui = S.ui
    local id = S.itemID
    local P = prices()
    local name, icon, quality = itemInfo(id)
    ui.icon:SetItem(icon, quality)
    ui.name:SetText(name or ("Item " .. id))
    UI.SetTextStyle(ui.name, nil, qualityColor(quality))

    local g = glance(id)
    local bits = {}
    if g.lowest then bits[#bits + 1] = "lowest " .. money(g.lowest) end
    if g.perDay then bits[#bits + 1] = "~" .. tostring(g.perDay) .. " sold a day" end
    if g.seenAt then bits[#bits + 1] = "seen " .. ago(g.seenAt) end
    ui.headSub:SetText(#bits > 0 and table.concat(bits, MIDDOT) or "Not seen on the auction house yet")
    ui.find:SetEnabled(ahOpen())

    local line, bars = historyPoints(id, S.days)
    ui.line:SetPoints(line)
    ui.qty:SetPoints(bars)
    ui.range:SetValue(S.days)

    setStat(ui.stats.usual, g.usual and money(g.usual) or "-", g.usual and "middle of 14 days" or "no price yet")
    if g.trend then
        local pct = floor(g.trend + (g.trend >= 0 and 0.5 or -0.5))
        local text = (abs(g.trend) < 1) and "Flat" or string.format("%+d%%", pct)
        setStat(ui.stats.trend, text, "usual vs a week ago")
    else
        setStat(ui.stats.trend, "-", "needs a week of prices")
    end
    if g.lo and g.hi then
        local text = (g.lo == g.hi) and money(g.lo) or (money(g.lo) .. ENDASH .. money(g.hi))
        setStat(ui.stats.range, text, g.points == 1 and "1 day seen" or (g.points .. " days seen"))
    else
        setStat(ui.stats.range, "-", "no prices in 30 days")
    end
    local words = swingWords(g.cv)
    if words then
        setStat(ui.stats.swings, words, string.format("moves about %d%% around its average", floor(g.cv * 100 + 0.5)))
    else
        setStat(ui.stats.swings, "-", "needs 5 days of prices")
    end
    ui.you:SetText(youLine(id))

    local points, text = pattern(id)
    ui.pattern:SetPoints(points or {})
    ui.pattern:SetShown(points ~= nil)
    ui.patternText:SetText(text or "")
    if not P then ui.patternText:SetText("Prices are not loaded.") end
end

local function renderStorage()
    local ui = S.ui
    local st = S.storage
    if st.running and not st.total then
        ui.storeValue:SetText("Counting...")
        ui.storeBar:SetProgress(0)
        ui.storeParts:SetText("")
    elseif st.total then
        ui.storeValue:SetText("~" .. sizeText(st.total) .. " of about " .. sizeText(BUDGET)
            .. (st.running and MIDDOT .. "counting again" or ""))
        ui.storeBar:SetProgress(st.total / BUDGET)
        local p = st.parts
        ui.storeParts:SetText("Prices ~" .. sizeText(p.prices) .. MIDDOT .. "ledger ~" .. sizeText(p.ledger)
            .. MIDDOT .. "recipes ~" .. sizeText(p.recipes) .. MIDDOT .. "other ~" .. sizeText(p.other)
            .. MIDDOT .. "counted " .. (ago(st.at) or "now"))
    else
        ui.storeValue:SetText("Not counted yet")
        ui.storeBar:SetProgress(0)
        ui.storeParts:SetText("")
    end
    ui.recount:SetEnabled(not st.running)
end

render = function()
    if not S.built or ns.dead then return end
    local ui = S.ui
    renderPicker()
    if S.itemID then renderItem() end
    ui.earners:SetItems(earnerItems())
    renderStorage()
    ui.area:Relayout()
end

local function renderSoon(delay)
    if not S.built or not S.shown then return end
    ns.Debounce("insights render", delay or 0.3, render, "insights render")
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- Selects the item and opens Insights on it.
function Insights.ShowItem(itemID)
    itemID = num(tonumber(itemID))
    if not itemID then return end
    selectItem(itemID)
    if S.built then
        S.ui.search:SetText("")
        S.search = ""
        stopSearch()
        S.searchResults = nil
    end
    ns.OpenPage("insights")
    if S.built and S.shown then
        render()
        S.ui.area:ScrollTo(0)
    end
end

---------------------------------------------------------------------------
-- Page and signals
---------------------------------------------------------------------------

local function onItemInfo()
    S.earners = nil
    renderSoon(0.5)
end

if ns.Window.RegisterPage then
    ns.Window.RegisterPage("insights", {
        title = "Insights",
        navGroup = "gold",
        order = 20,
        build = build,
        onShow = function()
            S.shown = true
            ns.On("GET_ITEM_INFO_RECEIVED", onItemInfo, "insights item info")
            if not S.storage.total and not S.storage.running then startStorage() end
            render()
        end,
        onHide = function()
            S.shown = false
            ns.Off("GET_ITEM_INFO_RECEIVED", onItemInfo)
            stopSearch()
        end,
    })
end

ns.Listen("LedgerChanged", function()
    S.sales, S.earners = nil, nil
    renderSoon()
end, "insights ledger")
ns.Listen("PricesUpdated", function() renderSoon(2) end, "insights prices")
ns.Listen("InventoryChanged", function() renderSoon() end, "insights inventory")
ns.Listen("ShoppingChanged", function()
    if S.source == "list" then renderSoon() end
end, "insights shopping")
ns.Listen("AHOpened", function() renderSoon(0) end, "insights ah open")
ns.Listen("AHClosed", function() renderSoon(0) end, "insights ah closed")
ns.Listen("MarketChanged", function()
    stopSearch()
    S.searchResults = nil
    S.sales, S.earners = nil, nil
    S.storage.total = nil
    renderSoon(0)
end, "insights market")
-- Font changes move every width: lay out again after the repaint.
ns.Listen("ThemeChanged", function()
    if not S.built then return end
    local list = S.ui.pickList
    local h = pickRowHeight()
    if list and list.esRowHeight ~= h then
        list.esRowHeight = h
        for _, row in ipairs(list.esRows) do row:SetHeight(h) end
        list:SetItems(list:GetItems())
    end
    S.ui.area:Relayout()
end, "insights theme")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("insights", function(add)
    add("built: %s, shown: %s, source: %s, search: '%s' (%s results%s)", tostring(S.built), tostring(S.shown),
        tostring(S.source), tostring(S.search), tostring(S.searchResults and #S.searchResults or "no"),
        S.searching and ", running" or "")
    if S.itemID then
        local name = itemInfo(S.itemID)
        add("item: %d %s, range %d days, history points in range: %d", S.itemID, tostring(name or "?"),
            S.days, S.lastPoints or 0)
        local g = glance(S.itemID)
        add("usual %s, trend %s, range %s-%s, swing %s", money(g.usual, { style = "plain" }),
            g.trend and string.format("%.1f%%", g.trend) or "-", money(g.lo, { style = "plain" }),
            money(g.hi, { style = "plain" }), g.cv and string.format("%.3f", g.cv) or "-")
    else
        add("item: none picked")
    end
    local st = S.storage
    if st.total then
        add("storage estimate (T13): ~%s total; prices %s, ledger %s, recipes %s, other %s; %d tables, counted %s",
            sizeText(st.total), sizeText(st.parts.prices), sizeText(st.parts.ledger), sizeText(st.parts.recipes),
            sizeText(st.parts.other), st.tables or 0, date("%H:%M:%S", st.at))
    else
        add("storage estimate: %s", st.running and "counting" or "not counted yet")
    end
    local n = 0
    for _ in pairs(salesByItem()) do n = n + 1 end
    add("AH sales in %d days: %d items", SALES_DAYS, n)
end)
