-- EmberSoul Coffers: the Overview page (GPL-3.0, see Core.lua).
--
-- The home page (nav order 10). Top to bottom:
--   * the page title and the character chips ("All" plus every character
--     on this market; session only),
--   * four tiles: gold on hand, today's net, the last 30 days' net and the
--     gold you have on the market (at buyout),
--   * "Gold over time" (7D / 14D / 30D / All, saved in
--     settings.overview.range) beside "Best moves": a profitable craft, a
--     buy deal, undercut auctions and mail waiting, each with a button that
--     opens the right page (or "Nothing right now"),
--   * "Where it came from" and "Spent on" bars for the same range (a click
--     opens the Ledger filtered to that source),
--   * the latest ledger entries.
-- The page scrolls when the window is too short for it and re-lays itself
-- out for any window width.
--
-- Other modules are looked up at call time, never cached at load, and a
-- missing one shows an empty state: ns.Ledger (TotalMoney, Totals, Series,
-- OnMarket, Recent, SourceLabel, SOURCES, IsTracking), ns.Mail
-- (TotalWaiting, Waiting, Open), ns.AH (IsOpen, Auctions.GetCounts,
-- Browse.SelectItem), ns.Craft (Recipes.Professions / List, Cost.Warm /
-- Recipe, SetView), ns.LedgerPage.Show and ns.Insights.ShowItem.
-- The buy-deal scan walks the market's items over frames (200 per frame)
-- and is kept until prices change. The only saved value written here is
-- settings.overview.range (through Data.Set).

local ADDON, ns = ...
ns.Overview = ns.Overview or {}
local Overview = ns.Overview
local UI, Theme, Data, Charts = ns.UI, ns.Theme, ns.Data, ns.Charts

local floor, max, min = math.floor, math.max, math.min

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local DAY = 86400
local DEAL_RATIO = 0.70        -- a deal: fresh lowest at or under 70% of usual
local DEAL_FRESH = 24 * 3600   -- the lowest price must be this recent
local DEAL_MIN_PER_DAY = 1     -- and it must sell at least ~1 a day
local DEAL_PER_FRAME = 200     -- items checked per frame
local DEAL_GAP = 10            -- seconds between two deal scans at least
local RECENT_ROWS = 6
local GAP = 12                 -- between cards
local PAD = 14                 -- inside a card
local HEAD_H = 30              -- card heading band
local TILE_H = 82
local MOVE_H = 50
local RECENT_H = 28
local CHART_H = 250            -- the gold chart card at its smallest
local RANGES = {
    { value = 7, label = "7D", tooltip = "Last 7 days" },
    { value = 14, label = "14D", tooltip = "Last 14 days" },
    { value = 30, label = "30D", tooltip = "Last 30 days" },
    { value = 0, label = "All", tooltip = "Everything", tooltipBody = "Since the addon started counting." },
}
local TILE_ORDER = { "gold", "today", "month", "market" }
local MOVE_ORDER = { "craft", "deal", "undercut", "mail" }
local ICON_UNDERCUT = "Interface\\Icons\\INV_Misc_Coin_01"
local ICON_MAIL = "Interface\\Icons\\INV_Letter_15"
local ICON_CRAFT = "Interface\\Icons\\INV_Misc_Gear_01"
local MIDDOT = " \194\183 "

---------------------------------------------------------------------------
-- State (session only)
---------------------------------------------------------------------------

local S = {
    built = false,
    shown = false,
    dirty = true,
    ui = nil,
    page = nil,
    char = nil,          -- character filter: nil = all
    chars = {},          -- last Data.CharsOnMarket() list
    deals = { best = nil, count = 0, found = 0, at = nil, handle = nil, stale = true, scanning = false },
    craft = { best = nil, stale = true, loading = false },
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- A plain number we may compare (never a secret value).
local function num(v)
    if ns.IsSecret(v) or type(v) ~= "number" then return nil end
    if v ~= v then return nil end
    return v
end

local function ledger()
    local L = ns.Ledger
    if type(L) == "table" and type(L.Totals) == "function" then return L end
    return nil
end

local function mailModule()
    local M = ns.Mail
    if type(M) == "table" and type(M.TotalWaiting) == "function" then return M end
    return nil
end

local function ahOpen()
    return ns.AH and type(ns.AH.IsOpen) == "function" and ns.AH.IsOpen() and true or false
end

local function range()
    local r = tonumber(Data.Get("overview.range"))
    if r ~= 7 and r ~= 14 and r ~= 30 and r ~= 0 then r = 14 end
    return r
end

local function rangeDays()
    local r = range()
    return r > 0 and r or nil
end

local function rangeText()
    local r = range()
    if r == 0 then return "all time" end
    return "last " .. r .. " days"
end

-- Characters on this market, me first. Data.CharsOnMarket is the shared
-- list (contract 3.3); until it exists the same rule is applied here.
local function charsOnMarket()
    if type(Data.CharsOnMarket) == "function" then
        local list = Data.CharsOnMarket()
        if type(list) == "table" then return list end
    end
    local out, me = {}, Data.CharKey()
    local db, market = Data.db, Data.MarketKey()
    local haveMe = false
    if db and type(db.chars) == "table" then
        for key, c in pairs(db.chars) do
            if type(c) == "table" and (c.market == nil or c.market == market) then
                out[#out + 1] = { charKey = key, name = c.name or key, class = c.class, isMe = (key == me), c = c }
                if key == me then haveMe = true end
            end
        end
    end
    if me and not haveMe then
        local m = Data.Me()
        out[#out + 1] = { charKey = me, name = m.name or me, class = m.classFile, isMe = true }
    end
    table.sort(out, function(a, b)
        if a.isMe ~= b.isMe then return a.isMe end
        return tostring(a.name) < tostring(b.name)
    end)
    return out
end

local function charName(key)
    for _, ch in ipairs(S.chars) do
        if ch.charKey == key then return ch.name or key end
    end
    return key and (tostring(key):match("^[^%-]+") or key) or nil
end

local function money(c, opts)
    return UI.FormatMoney(c, opts)
end

local function netColor(c)
    c = num(c)
    if not c or c == 0 then return "text" end
    return c > 0 and "good" or "bad"
end

local function ago(t)
    t = num(t)
    if not t then return "" end
    local d = time() - t
    if d < 60 then return "just now" end
    if d < 3600 then return floor(d / 60) .. " min ago" end
    if d < DAY then return floor(d / 3600) .. " h ago" end
    return floor(d / DAY) .. " d ago"
end

-- name, icon, quality from the item cache (asks for it when missing).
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

-- Picks the largest text role that fits the font string in `width`.
local FIT_ROLES = { "big", "title", "head", "body" }
local function fitRole(fs, width, roles)
    roles = roles or FIT_ROLES
    for i, role in ipairs(roles) do
        UI.SetTextStyle(fs, role)
        if i == #roles or (fs:GetUnboundedStringWidth() or 0) <= width then return end
    end
end

---------------------------------------------------------------------------
-- Best moves: data
---------------------------------------------------------------------------

local craftWarmed   -- set below: one stable function for Cost.Warm's waiters

-- The best profitable craft for this character: profit * ~sold a day.
-- Returns best (or nil), loading (true while costs are still filling).
local function computeCraft()
    local Craft = ns.Craft
    local R = Craft and Craft.Recipes
    local Cost = Craft and Craft.Cost
    if not (R and Cost and type(R.Professions) == "function" and type(R.List) == "function"
        and type(Cost.Recipe) == "function") then
        return nil, false
    end
    local me = Data.CharKey()
    if not me then return nil, false end
    local best, loading = nil, false
    for _, p in ipairs(R.Professions(me)) do
        local ready = true
        if type(Cost.Warm) == "function" then ready = Cost.Warm(me, p.skillLineID, craftWarmed) end
        if not ready then
            loading = true
        else
            for _, e in ipairs(R.List(me, p.skillLineID)) do
                local t = Cost.Recipe(me, e.recipeID)
                local profit, perDay = t and num(t.profit), t and num(t.perDay)
                if profit and profit > 0 and perDay and perDay > 0 then
                    local score = profit * perDay
                    if not best or score > best.score then
                        best = { score = score, name = t.name, profit = profit, perDay = perDay,
                                 out = t.out, skillLineID = p.skillLineID, prof = p.name,
                                 profIcon = p.icon, recipeID = e.recipeID }
                    end
                end
            end
        end
    end
    return best, loading
end

local function craftPick()
    local c = S.craft
    if c.stale then
        c.best, c.loading = computeCraft()
        c.stale = c.loading   -- still filling: look again when Warm calls back
    end
    return c.best, c.loading
end

local refreshSoon   -- defined below

craftWarmed = function()
    S.craft.stale = true
    refreshSoon(0.2)
end

-- Walks the market's items over frames for the best buy deal.
local function startDealScan()
    local d = S.deals
    if d.scanning then return end
    local P = ns.Prices
    local m = Data.Market(false)
    local items = m and type(m.items) == "table" and m.items or nil
    if not items or not P or type(P.GetLowest) ~= "function" then
        d.best, d.found, d.count, d.at, d.stale = nil, 0, 0, time(), false
        return
    end
    local now = time()
    local best, found, count = nil, 0, 0
    d.stale = false
    d.scanning = true
    d.handle = ns.SpreadPairs(items, DEAL_PER_FRAME, function(itemID)
        count = count + 1
        local low, seenAt = P.GetLowest(itemID)
        low, seenAt = num(low), num(seenAt)
        if not low or low <= 0 or not seenAt or now - seenAt > DEAL_FRESH then return end
        local usual = num(P.GetUsual(itemID))
        if not usual or usual <= 0 or low > usual * DEAL_RATIO then return end
        local perDay = num(P.GetPerDay(itemID))
        if not perDay or perDay < DEAL_MIN_PER_DAY then return end
        found = found + 1
        local score = (usual - low) * min(perDay, 20)
        if not best or score > best.score then
            best = { itemID = itemID, low = low, usual = usual, perDay = perDay, score = score }
        end
    end, function()
        d.best, d.found, d.count, d.at, d.scanning = best, found, count, time(), false
        d.handle = nil
        refreshSoon(0)
    end, "overview deals")
end

local function stopDealScan()
    local d = S.deals
    if d.handle then d.handle:Cancel() end
    d.handle = nil
    d.scanning = false
    d.stale = true
end

---------------------------------------------------------------------------
-- Building the page
---------------------------------------------------------------------------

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

local function makeTile(parent, label, tip)
    local t = UI.Panel(parent, { bg = "panel", border = "line" })
    t:EnableMouse(true)
    t.esLabel = UI.Label(t, label)
    t.esLabel:SetPoint("TOPLEFT", t, "TOPLEFT", PAD, -12)
    t.esLabel:SetPoint("RIGHT", t, "RIGHT", -PAD, 0)
    t.esNum = UI.Text(t, "big", "text")
    t.esNum:SetPoint("TOPLEFT", t.esLabel, "BOTTOMLEFT", 0, -6)
    t.esNum:SetPoint("RIGHT", t, "RIGHT", -PAD, 0)
    t.esSub = UI.Text(t, "small", "textDim")
    t.esSub:SetPoint("BOTTOMLEFT", t, "BOTTOMLEFT", PAD, 11)
    t.esSub:SetPoint("RIGHT", t, "RIGHT", -PAD, 0)
    UI.AttachTooltip(t, label, tip)
    return t
end

local function setTile(t, text, color, sub)
    t.esNum:SetText(text or "-")
    UI.SetTextStyle(t.esNum, nil, color or "text")
    t.esSub:SetText(sub or "")
    fitRole(t.esNum, (t:GetWidth() or 0) - PAD * 2)
end

local function makeMove(parent, buttonText, tip, onButton)
    local m = CreateFrame("Frame", nil, parent)
    m:SetHeight(MOVE_H)
    m:EnableMouse(true)
    m.esIcon = UI.ItemIcon(m, 30)
    m.esIcon:SetPoint("LEFT", m, "LEFT", 0, 0)
    m.esButton = UI.Button(m, buttonText, function(self) onButton(m, self) end,
        { height = 24, role = "small", tooltip = buttonText, tooltipBody = tip })
    m.esButton:SetPoint("RIGHT", m, "RIGHT", 0, 0)
    m.esTitle = UI.Text(m, "body", "text")
    m.esTitle:SetPoint("BOTTOMLEFT", m.esIcon, "RIGHT", 10, 1)
    m.esTitle:SetPoint("RIGHT", m.esButton, "LEFT", -10, 0)
    m.esSub = UI.Text(m, "small", "textDim")
    m.esSub:SetPoint("TOPLEFT", m.esIcon, "RIGHT", 10, -2)
    m.esSub:SetPoint("RIGHT", m.esButton, "LEFT", -10, 0)
    m.esLine = UI.Divider(m, false, "line")
    m.esLine:SetPoint("BOTTOMLEFT", m, "BOTTOMLEFT", 0, 0)
    m.esLine:SetPoint("BOTTOMRIGHT", m, "BOTTOMRIGHT", 0, 0)
    UI.TruncTooltip(m.esTitle, m)
    UI.TruncTooltip(m.esSub, m)
    return m
end

-- One move: icon, title, sub, button shown or not. An empty move reads
-- "Nothing right now" and hides its button.
local function setMove(m, icon, quality, title, sub, active)
    m.esIcon:SetItem(icon, quality)
    m.esIcon:SetAlpha(active and 1 or 0.5)
    m.esTitle:SetText(title or "")
    UI.SetTextStyle(m.esTitle, nil, active and "text" or "textDim")
    m.esSub:SetText(sub or "")
    m.esButton:SetShown(active and true or false)
end

local function openLedger(opts)
    local LP = ns.LedgerPage
    if LP and type(LP.Show) == "function" then
        LP.Show(opts or {})
    else
        ns.OpenPage("ledger")
    end
end

local function makeRecentRow(parent)
    local r = CreateFrame("Button", nil, parent)
    r:RegisterForClicks("AnyUp")
    r:SetHeight(RECENT_H)
    r.esHi = UI.RoundRect(r, { role = "small", sublevel = 1 })
    r.esHi:Hide()
    r.esDot = UI.Dot(r, 7, "good", "OVERLAY")
    r.esDot:SetPoint("LEFT", r, "LEFT", 4, 0)
    r.esAmount = UI.Money(r, "number", "text", { justify = "RIGHT" })
    r.esAmount:SetPoint("RIGHT", r, "RIGHT", -4, 0)
    r.esWhen = UI.Text(r, "small", "textDim", { justify = "RIGHT" })
    r.esWhen:SetPoint("RIGHT", r.esAmount, "LEFT", -12, 0)
    r.esText = UI.Text(r, "body", "text2")
    r.esText:SetPoint("LEFT", r.esDot, "RIGHT", 8, 0)
    r.esText:SetPoint("RIGHT", r.esWhen, "LEFT", -12, 0)
    UI.TruncTooltip(r.esText, r)
    r.esLine = UI.Divider(r, false, "line")
    r.esLine:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 4, 0)
    r.esLine:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -4, 0)
    UI.Script(r, "OnEnter", function(self)
        self.esHi:Paint("rowHover")
        self.esHi:Show()
    end, "overview recent enter")
    UI.Script(r, "OnLeave", function(self) self.esHi:Hide() end, "overview recent leave")
    UI.Script(r, "OnClick", function() openLedger({ char = S.char }) end, "overview recent click")
    return r
end

local layout   -- defined below

local function build(parent, page)
    local ui = {}
    S.ui = ui

    ui.area = Charts.ScrollArea(parent, function(width) return layout(width) end)
    ui.area:SetAllPoints(parent)
    local child = ui.area.esChild
    ui.child = child

    -- Title and character chips.
    ui.title = UI.Text(child, "title", "text", { text = "Overview" })
    ui.sub = UI.Text(child, "small", "textDim")
    ui.sub:SetPoint("BOTTOMLEFT", ui.title, "BOTTOMRIGHT", 12, 2)
    ui.chars = Charts.CharChips(child, function(key)
        S.char = key
        refreshSoon(0)
    end)

    -- Tiles.
    ui.tiles = {
        gold = makeTile(child, "Gold on hand", "The gold your characters carry, as last seen on each."),
        today = makeTile(child, "Today", "Gold in minus gold out since midnight (server day)."),
        month = makeTile(child, "Last 30 days", "Gold in minus gold out over the last 30 days."),
        market = makeTile(child, "On the market", "What your active auctions would bring at their buyout price, before the cut."),
    }

    -- Gold over time.
    local chart = UI.Panel(child, { bg = "panel", border = "line" })
    ui.chartCard = chart
    ui.chartTitle = cardTitle(chart, "Gold over time")
    ui.range = Charts.RangeChips(chart, RANGES, function(value)
        Data.Set("overview.range", value)
        refreshSoon(0)
    end, { value = range() })
    ui.range:SetPoint("TOPRIGHT", chart, "TOPRIGHT", -PAD, -PAD + 4)
    ui.chart = Charts.Line(chart, {
        xLabels = true,
        series = { { key = "gold", label = "gold", color = "highlight", thickness = 2, area = true } },
        emptyText = "Your gold over time shows here after a day or two of play.",
    })
    ui.chart:SetPoint("TOPLEFT", chart, "TOPLEFT", PAD, -(PAD + HEAD_H))
    ui.chart:SetPoint("BOTTOMRIGHT", chart, "BOTTOMRIGHT", -PAD, PAD)

    -- Best moves.
    local moves = UI.Panel(child, { bg = "panel", border = "line" })
    ui.movesCard = moves
    ui.movesTitle = cardTitle(moves, "Best moves")
    ui.moves = {
        craft = makeMove(moves, "What to make", "Opens What to make on this profession.", function()
            local best = S.craft.best
            if not best then return end
            if ns.Craft and type(ns.Craft.SetView) == "function" then
                ns.Craft.SetView(Data.CharKey(), best.skillLineID)
            end
            ns.OpenPage("make")
        end),
        deal = makeMove(moves, "Look", "At the auction house: finds it on Browse. Elsewhere: opens its price history.",
            function()
                local best = S.deals.best
                if not best then return end
                local Browse = ns.AH and ns.AH.Browse
                if ahOpen() and Browse and type(Browse.SelectItem) == "function" then
                    ns.OpenPage("browse")
                    Browse.SelectItem(best.itemID)
                elseif ns.Insights and type(ns.Insights.ShowItem) == "function" then
                    ns.Insights.ShowItem(best.itemID)
                end
            end),
        undercut = makeMove(moves, "My auctions", "Cancel and repost them there, one press each.", function()
            ns.OpenPage("auctions")
        end),
        mail = makeMove(moves, "Mailbox", "Shows the mailbox helper, or where to collect.", function()
            local M = mailModule()
            if M and type(M.Open) == "function" then M.Open() end
        end),
    }
    for i, key in ipairs(MOVE_ORDER) do
        local m = ui.moves[key]
        local y = -(PAD + HEAD_H + (i - 1) * MOVE_H)
        m:SetPoint("TOPLEFT", moves, "TOPLEFT", PAD, y)
        m:SetPoint("TOPRIGHT", moves, "TOPRIGHT", -PAD, y)
    end
    ui.moves.mail.esLine:Hide()

    -- Where it came from / Spent on.
    local function sourceClick(view)
        return function(item)
            openLedger({ char = S.char, view = view, filter = item.key })
        end
    end
    ui.inCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.inTitle = cardTitle(ui.inCard, "Where it came from")
    ui.inNote = cardNote(ui.inCard)
    ui.inBars = Charts.HBars(ui.inCard, { color = "good", maxRows = 8, onClick = sourceClick("in"),
        clickHint = "Click to see these in the ledger.",
        emptyText = "Nothing earned in this range yet." })
    ui.inBars:SetPoint("TOPLEFT", ui.inCard, "TOPLEFT", PAD - 4, -(PAD + HEAD_H))
    ui.inBars:SetPoint("TOPRIGHT", ui.inCard, "TOPRIGHT", -PAD + 4, -(PAD + HEAD_H))
    ui.outCard = UI.Panel(child, { bg = "panel", border = "line" })
    ui.outTitle = cardTitle(ui.outCard, "Spent on")
    ui.outNote = cardNote(ui.outCard)
    ui.outBars = Charts.HBars(ui.outCard, { color = "warn", maxRows = 8, onClick = sourceClick("out"),
        clickHint = "Click to see these in the ledger.",
        emptyText = "Nothing spent in this range yet." })
    ui.outBars:SetPoint("TOPLEFT", ui.outCard, "TOPLEFT", PAD - 4, -(PAD + HEAD_H))
    ui.outBars:SetPoint("TOPRIGHT", ui.outCard, "TOPRIGHT", -PAD + 4, -(PAD + HEAD_H))

    -- Recent activity.
    local recent = UI.Panel(child, { bg = "panel", border = "line" })
    ui.recentCard = recent
    cardTitle(recent, "Recent activity")
    ui.openLedger = UI.Button(recent, "Open the ledger", function() openLedger({ char = S.char }) end,
        { kind = "ghost", height = 24, role = "small", tooltip = "Open the ledger",
          tooltipBody = "Every entry, with totals and a check against your real gold." })
    ui.openLedger:SetPoint("TOPRIGHT", recent, "TOPRIGHT", -PAD + 6, -PAD + 4)
    ui.recentRows = {}
    for i = 1, RECENT_ROWS do
        local r = makeRecentRow(recent)
        local y = -(PAD + HEAD_H + (i - 1) * RECENT_H)
        r:SetPoint("TOPLEFT", recent, "TOPLEFT", PAD - 4, y)
        r:SetPoint("TOPRIGHT", recent, "TOPRIGHT", -PAD + 4, y)
        ui.recentRows[i] = r
    end
    ui.recentEmpty = UI.Text(recent, "body", "textDim", { wrap = true, justifyV = "TOP" })
    ui.recentEmpty:SetPoint("TOPLEFT", recent, "TOPLEFT", PAD, -(PAD + HEAD_H + 2))

    S.built = true
    S.page = page
end

---------------------------------------------------------------------------
-- Layout (any width; the scroll area handles height)
---------------------------------------------------------------------------

local function place(frame, x, y, w, h)
    frame:ClearAllPoints()
    frame:SetPoint("TOPLEFT", S.ui.child, "TOPLEFT", x, -y)
    frame:SetSize(max(1, w), max(1, h))
end

layout = function(width)
    local ui = S.ui
    if not ui or not S.built then return 0 end
    local child = ui.child
    local y = 0

    -- Head: title + sub, chips on the right when they fit, else below.
    ui.title:ClearAllPoints()
    ui.title:SetPoint("TOPLEFT", child, "TOPLEFT", 0, -2)
    local titleW = (ui.title:GetUnboundedStringWidth() or 0) + 12 + (ui.sub:GetUnboundedStringWidth() or 0)
    local chipsW = ui.chars:NaturalWidth()
    ui.chars:ClearAllPoints()
    local headH = 30
    if titleW + 24 + chipsW <= width then
        local h = ui.chars:Flow(chipsW + 1)
        ui.chars:SetWidth(chipsW)
        ui.chars:SetPoint("TOPRIGHT", child, "TOPRIGHT", 0, -max(0, floor((headH - h) / 2)))
        ui.sub:Show()
    else
        ui.sub:SetShown(titleW <= width)
        local h = ui.chars:Flow(width)
        ui.chars:SetWidth(width)
        ui.chars:SetPoint("TOPLEFT", child, "TOPLEFT", 0, -(headH + 6))
        headH = headH + 6 + h
    end
    y = headH + GAP

    -- Tiles: four across, or two by two when narrow.
    local cols = (width >= 600) and 4 or 2
    local tw = floor((width - GAP * (cols - 1)) / cols)
    -- Widths first (the number shrinks to fit), then the height the texts need.
    for i, key in ipairs(TILE_ORDER) do
        local col = (i - 1) % cols
        local t = ui.tiles[key]
        local w = (col == cols - 1) and (width - col * (tw + GAP)) or tw
        t:SetWidth(w)
        fitRole(t.esNum, w - PAD * 2)
    end
    local tileH = 0
    for _, key in ipairs(TILE_ORDER) do
        local t = ui.tiles[key]
        tileH = max(tileH, 12 + math.ceil(t.esLabel:GetStringHeight() or 0) + 6
            + math.ceil(t.esNum:GetStringHeight() or 0) + 6
            + math.ceil(t.esSub:GetStringHeight() or 0) + 11)
    end
    tileH = max(TILE_H, tileH)
    for i, key in ipairs(TILE_ORDER) do
        local col = (i - 1) % cols
        local row = floor((i - 1) / cols)
        local t = ui.tiles[key]
        place(t, col * (tw + GAP), y + row * (tileH + GAP), (col == cols - 1) and (width - col * (tw + GAP)) or tw, tileH)
    end
    local tileRows = floor((#TILE_ORDER + cols - 1) / cols)
    y = y + tileRows * tileH + (tileRows - 1) * GAP + GAP

    -- Gold over time beside Best moves (stacked when narrow).
    local movesH = PAD + HEAD_H + #MOVE_ORDER * MOVE_H + PAD - 4
    if width >= 660 then
        local mw = max(290, floor(width * 0.42))
        local cw = width - mw - GAP
        local h = max(movesH, CHART_H)
        place(ui.chartCard, 0, y, cw, h)
        place(ui.movesCard, cw + GAP, y, mw, h)
        y = y + h + GAP
    else
        place(ui.chartCard, 0, y, width, CHART_H)
        y = y + CHART_H + GAP
        place(ui.movesCard, 0, y, width, movesH)
        y = y + movesH + GAP
    end
    -- The chart heading gives way to the range chips when the card is narrow.
    local room = (ui.chartCard:GetWidth() or 0) - PAD * 2 - ui.range:GetWidth() - 12
    ui.chartTitle:SetShown((ui.chartTitle:GetUnboundedStringWidth() or 0) <= room)

    -- Where it came from / Spent on.
    local barsTop = PAD + HEAD_H + PAD - 4
    if width >= 520 then
        local w1 = floor((width - GAP) / 2)
        local h = max(ui.inBars:GetNeededHeight(), ui.outBars:GetNeededHeight()) + barsTop
        place(ui.inCard, 0, y, w1, h)
        place(ui.outCard, w1 + GAP, y, width - w1 - GAP, h)
        y = y + h + GAP
    else
        local h1 = ui.inBars:GetNeededHeight() + barsTop
        place(ui.inCard, 0, y, width, h1)
        y = y + h1 + GAP
        local h2 = ui.outBars:GetNeededHeight() + barsTop
        place(ui.outCard, 0, y, width, h2)
        y = y + h2 + GAP
    end
    for _, card in ipairs({ { ui.inCard, ui.inNote, ui.inTitle }, { ui.outCard, ui.outNote, ui.outTitle } }) do
        local cw = card[1]:GetWidth() or 0
        local noteW = card[2]:GetUnboundedStringWidth() or 0
        local titleW = card[3]:GetUnboundedStringWidth() or 0
        card[2]:SetShown(noteW + titleW + PAD * 2 + 12 <= cw)
    end

    -- Recent activity.
    local shown = ui.recentShown or 0
    local recentH
    if shown > 0 then
        recentH = PAD + HEAD_H + shown * RECENT_H + PAD - 6
    else
        local h = UI.FitTextHeight(ui.recentEmpty, width - PAD * 2)
        recentH = PAD + HEAD_H + h + PAD + 2
    end
    place(ui.recentCard, 0, y, width, recentH)
    y = y + recentH
    return y
end

---------------------------------------------------------------------------
-- Filling the page
---------------------------------------------------------------------------

local function renderTiles(L, k)
    local ui = S.ui
    local nChars = #S.chars
    if not L then
        setTile(ui.tiles.gold, "-", "text", "The ledger is not loaded")
        setTile(ui.tiles.today, "-", "text", "")
        setTile(ui.tiles.month, "-", "text", "")
        setTile(ui.tiles.market, "-", "text", "")
        return
    end
    local gold = num(L.TotalMoney(k))
    local who = k and charName(k) or (nChars == 1 and "1 character" or (nChars .. " characters"))
    setTile(ui.tiles.gold, money(gold, { goldOnly = true }), "gold", who)

    local today = L.Totals(k, 1)
    local tNet = today and num(today.net)
    setTile(ui.tiles.today, tNet and money(tNet, { goldOnly = true, sign = true }) or "-", netColor(tNet),
        today and ("in " .. money(today.inn, { goldOnly = true }) .. MIDDOT .. "out " .. money(today.out, { goldOnly = true })) or "")

    local month = L.Totals(k, 30)
    local mNet = month and num(month.net)
    local perDay = mNet and floor(mNet / 30) or nil
    setTile(ui.tiles.month, mNet and money(mNet, { goldOnly = true, sign = true }) or "-", netColor(mNet),
        perDay and ("about " .. money(perDay, { goldOnly = true, sign = true }) .. " a day") or "")

    local onMarket = type(L.OnMarket) == "function" and num(L.OnMarket(k)) or nil
    local sub = "at buyout, before the cut"
    local A = ns.AH and ns.AH.Auctions
    local counts = A and type(A.GetCounts) == "function" and A.GetCounts() or nil
    if counts and k ~= nil and k == Data.CharKey() and num(counts.active) then
        sub = counts.active == 1 and "1 auction listed" or (counts.active .. " auctions listed")
    end
    setTile(ui.tiles.market, money(onMarket or 0, { goldOnly = true }), "text", sub)
end

local function renderChart(L, k)
    local ui = S.ui
    local points = {}
    if L and type(L.Series) == "function" then points = L.Series(k, rangeDays()) or {} end
    ui.chart:SetPoints(points)
end

local function sourceItems(L, totals, dir)
    local out = {}
    if not (L and totals and type(totals.bySource) == "table") then return out end
    for key, t in pairs(totals.bySource) do
        local v = type(t) == "table" and num(dir == "in" and t.inn or t.out) or nil
        if v and v > 0 then
            local label = type(L.SourceLabel) == "function" and L.SourceLabel(key) or tostring(key)
            out[#out + 1] = { key = key, label = label, value = v }
        end
    end
    table.sort(out, function(a, b)
        if a.value ~= b.value then return a.value > b.value end
        return a.label < b.label
    end)
    return out
end

local function renderBars(L, k)
    local ui = S.ui
    local totals = L and L.Totals(k, rangeDays()) or nil
    ui.inBars:SetItems(sourceItems(L, totals, "in"))
    ui.outBars:SetItems(sourceItems(L, totals, "out"))
    local note = rangeText()
    if totals and num(totals.inn) then note = note .. MIDDOT .. money(totals.inn, { goldOnly = true }) end
    ui.inNote:SetText(note)
    note = rangeText()
    if totals and num(totals.out) then note = note .. MIDDOT .. money(totals.out, { goldOnly = true }) end
    ui.outNote:SetText(note)
end

-- Craft and undercut moves are this character's; mail covers every
-- character on the market (letters can wait on any of them).
local function renderMoves()
    local ui = S.ui

    -- A profitable craft.
    local best, loading = craftPick()
    local m = ui.moves.craft
    if best then
        local _, icon, quality = nil, nil, nil
        if best.out then _, icon, quality = itemInfo(best.out) end
        setMove(m, icon or best.profIcon or ICON_CRAFT, quality, "Craft " .. tostring(best.name or "?"),
            money(best.profit) .. " profit each" .. MIDDOT .. "sells ~" .. tostring(best.perDay) .. " a day", true)
        m.esButton.esTipBody = "Opens What to make on " .. tostring(best.prof or "this profession") .. "."
    elseif loading then
        setMove(m, ICON_CRAFT, nil, "Working out craft profits", "One moment", false)
    else
        setMove(m, ICON_CRAFT, nil, "Profitable craft", "Nothing right now", false)
    end

    -- A buy deal.
    local d = S.deals
    m = ui.moves.deal
    if d.best then
        local b = d.best
        local name, icon, quality = itemInfo(b.itemID)
        local pct = floor(b.low * 100 / b.usual + 0.5)
        setMove(m, icon, quality, "Buy " .. tostring(name or ("item " .. b.itemID)) .. " at " .. pct .. "% of usual",
            money(b.low) .. " each" .. MIDDOT .. "usual " .. money(b.usual) .. MIDDOT .. "~" .. tostring(b.perDay) .. " a day", true)
        local label = ahOpen() and "Find it" or "Prices"
        m.esButton:SetLabel(label)
        m.esButton.esTipTitle = label
    elseif d.scanning then
        setMove(m, ICON_UNDERCUT, nil, "Looking for buy deals", "Checking prices", false)
    else
        setMove(m, ICON_UNDERCUT, nil, "Buy deal", "Nothing right now", false)
    end

    -- Undercut auctions (this character's).
    local A = ns.AH and ns.AH.Auctions
    local counts = A and type(A.GetCounts) == "function" and A.GetCounts() or nil
    local under = counts and num(counts.undercut) or 0
    m = ui.moves.undercut
    if under > 0 then
        setMove(m, ICON_UNDERCUT, nil, under == 1 and "1 auction undercut" or (under .. " auctions undercut"),
            "Someone is selling for less than you", true)
    else
        setMove(m, ICON_UNDERCUT, nil, "Undercut auctions", "Nothing right now", false)
    end

    -- Mail waiting.
    local M = mailModule()
    local copper, count, at
    if M then copper, count, at = M.TotalWaiting() end
    copper, count = num(copper) or 0, num(count) or 0
    m = ui.moves.mail
    if copper > 0 or count > 0 then
        local title = copper > 0 and (money(copper, { goldOnly = true }) .. " waiting in the mail")
            or (count == 1 and "1 letter waiting" or (count .. " letters waiting"))
        local sub = (count == 1 and "1 letter" or (count .. " letters"))
        -- On how many characters (Mail.Waiting per character, when known).
        if type(M.Waiting) == "function" then
            local on = 0
            for _, ch in ipairs(S.chars) do
                local c2, n2 = M.Waiting(ch.charKey)
                if (num(c2) or 0) > 0 or (num(n2) or 0) > 0 then on = on + 1 end
            end
            if on > 1 then sub = sub .. " on " .. on .. " characters" end
        end
        if num(at) then sub = sub .. MIDDOT .. "seen " .. ago(at) end
        setMove(m, ICON_MAIL, nil, title, sub, M and type(M.Open) == "function")
    else
        setMove(m, ICON_MAIL, nil, "Mail waiting", M and "Nothing right now" or "The mailbox helper is not loaded", false)
    end
end

local function renderRecent(L, k)
    local ui = S.ui
    local list = {}
    if L and type(L.Recent) == "function" then list = L.Recent(k, RECENT_ROWS) or {} end
    local me = Data.CharKey()
    local shown = 0
    for i, row in ipairs(ui.recentRows) do
        local e = list[i]
        local c = e and num(e.copper)
        if e and c then
            shown = shown + 1
            local label = (type(L.SourceLabel) == "function" and L.SourceLabel(e.source)) or tostring(e.source or "")
            local text = label
            if e.detail and e.detail ~= "" then text = text .. MIDDOT .. tostring(e.detail) end
            if num(e.qty) and e.qty > 1 then text = text .. " x" .. e.qty end
            row.esText:SetText(text)
            local when = ago(e.t)
            if k == nil and e.charKey and e.charKey ~= me then when = tostring(charName(e.charKey)) .. MIDDOT .. when end
            row.esWhen:SetText(when)
            row.esAmount:SetMoney(c, { sign = true })
            UI.SetTextStyle(row.esAmount, nil, netColor(c))
            row.esDot.esColor = c >= 0 and "good" or "bad"
            row.esDot:SetVertexColor(Theme.Color(row.esDot.esColor))
            row:Show()
        else
            row:Hide()
        end
    end
    ui.recentShown = shown
    if shown == 0 then
        if not L then
            ui.recentEmpty:SetText("The ledger is not loaded, so there is nothing to show yet.")
        elseif type(L.IsTracking) == "function" and not L.IsTracking() then
            ui.recentEmpty:SetText("The ledger starts counting from your next login.")
        else
            ui.recentEmpty:SetText("Nothing booked yet. Loot, sell or buy something and it shows here.")
        end
        ui.recentEmpty:Show()
    else
        ui.recentEmpty:Hide()
    end
end

local function refresh()
    if not S.built or ns.dead then return end
    S.dirty = false
    local ui = S.ui
    S.chars = charsOnMarket()
    ui.chars:SetChars(S.chars)
    S.char = ui.chars:GetValue()
    local k = S.char
    local nChars = #S.chars
    ui.sub:SetText(k and ("Showing " .. tostring(charName(k))) or
        (nChars == 1 and "Your gold at a glance" or ("Gold across " .. nChars .. " characters")))
    ui.range:SetValue(range())

    -- The deal scan runs at most every DEAL_GAP seconds (prices can change
    -- many times during a full scan).
    local d = S.deals
    if S.shown and d.stale and not d.scanning then
        local wait = DEAL_GAP - (time() - (d.at or 0))
        if wait <= 0 then startDealScan() else refreshSoon(wait) end
    end

    local L = ledger()
    renderTiles(L, k)
    renderChart(L, k)
    renderBars(L, k)
    renderMoves()
    renderRecent(L, k)
    ui.area:Relayout()
end

refreshSoon = function(delay)
    if not S.built then return end
    if not S.shown then
        S.dirty = true
        return
    end
    ns.Debounce("overview refresh", delay or 0.3, refresh, "overview refresh")
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- Recompute and redraw (if the page has been built).
function Overview.Refresh()
    if S.built then refresh() end
end

---------------------------------------------------------------------------
-- Page and signals
---------------------------------------------------------------------------

local function onItemInfo()
    refreshSoon(0.5)
end

local function onShow()
    S.shown = true
    ns.On("GET_ITEM_INFO_RECEIVED", onItemInfo, "overview item info")
    refresh()
end

local function onHide()
    S.shown = false
    ns.Off("GET_ITEM_INFO_RECEIVED", onItemInfo)
end

if ns.Window.RegisterPage then
    ns.Window.RegisterPage("overview", {
        title = "Overview",
        order = 10,
        build = build,
        onShow = onShow,
        onHide = onHide,
    })
end

ns.Listen("LedgerChanged", function() refreshSoon() end, "overview ledger")
ns.Listen("MailChanged", function() refreshSoon() end, "overview mail")
ns.Listen("AuctionsUpdated", function() refreshSoon() end, "overview auctions")
ns.Listen("AHOpened", function() refreshSoon() end, "overview ah open")
ns.Listen("AHClosed", function() refreshSoon() end, "overview ah closed")
ns.Listen("InventoryChanged", function() refreshSoon() end, "overview inventory")
ns.Listen("PricesUpdated", function()
    S.deals.stale = true
    S.craft.stale = true
    refreshSoon(2)
end, "overview prices")
ns.Listen("CraftCostsChanged", function()
    S.craft.stale = true
    refreshSoon()
end, "overview craft costs")
ns.Listen("RecipesUpdated", function()
    S.craft.stale = true
    refreshSoon()
end, "overview recipes")
ns.Listen("MarketChanged", function()
    stopDealScan()
    S.deals.best = nil
    S.craft.stale = true
    S.char = nil
    if S.built then S.ui.chars:SetValue(nil) end
    refreshSoon(0)
end, "overview market")
-- Font changes move every width: lay out again after the repaint.
ns.Listen("ThemeChanged", function()
    if S.built then S.ui.area:Relayout() end
end, "overview theme")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("overview", function(add)
    add("built: %s, shown: %s, range: %s, character filter: %s", tostring(S.built), tostring(S.shown),
        tostring(range()), tostring(S.char or "all"))
    local L = ledger()
    add("ledger: %s, tracking: %s, mail: %s", L and "loaded" or "missing",
        tostring(L and type(L.IsTracking) == "function" and L.IsTracking()), mailModule() and "loaded" or "missing")
    local c = S.craft
    if c.best then
        add("craft pick: %s (%s), profit %s, ~%s a day, score %d", tostring(c.best.name), tostring(c.best.prof),
            money(c.best.profit, { style = "plain" }), tostring(c.best.perDay), floor(c.best.score))
    else
        add("craft pick: none%s", c.loading and " (costs still loading)" or "")
    end
    local d = S.deals
    if d.best then
        add("deal pick: item %d, lowest %s, usual %s, ~%s a day, score %d", d.best.itemID,
            money(d.best.low, { style = "plain" }), money(d.best.usual, { style = "plain" }),
            tostring(d.best.perDay), floor(d.best.score))
    else
        add("deal pick: none")
    end
    add("deal scan: %d items checked, %d deals, at %s%s%s", d.count or 0, d.found or 0,
        d.at and date("%H:%M:%S", d.at) or "never", d.scanning and ", running" or "", d.stale and ", stale" or "")
    local A = ns.AH and ns.AH.Auctions
    local counts = A and type(A.GetCounts) == "function" and A.GetCounts() or nil
    add("auctions: %s active, %s undercut", tostring(counts and counts.active), tostring(counts and counts.undercut))
    local M = mailModule()
    if M then
        local copper, count = M.TotalWaiting()
        add("mail waiting: %s in %s letters", money(copper, { style = "plain" }), tostring(count))
    end
end)
