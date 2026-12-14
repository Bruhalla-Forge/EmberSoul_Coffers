-- EmberSoul Coffers: the Ledger page (GPL-3.0, see Core.lua).
--
-- Gold > Ledger (nav group "gold", order 40; this page is first in it).
--   * Everything / Earned / Spent, a source filter (from a click on a
--     total here or on the Overview), and character chips (session only).
--   * "Gold in and out": daily bars (in above the line, out below) for
--     7D / 14D / 30D / All (settings.ledger.range, default 14 days).
--   * Totals for the same range: Earned from and Spent on, per source.
--     Travel and Training are always listed, so you can see they count.
--   * The entry table (When, Character, Source, Detail, Amount), newest
--     first, virtualised rows. A row with an item opens it in Insights.
--   * Footer: entry count, a "Balanced" check of the ledger against your
--     real gold, and Copy as text (a selected text box to copy from).
-- Data comes only from ns.Ledger's public functions (Recent, Totals,
-- DayPoints, Series, Balance, CopyText, SOURCES, SourceLabel), looked up
-- at call time; without it the page shows empty states. The only saved
-- value written here is settings.ledger.range (through Data.Set).
-- Public: LedgerPage.Show(opts). Slash: /coffers ledger.

local ADDON, ns = ...
ns.LedgerPage = ns.LedgerPage or {}
local LedgerPage = ns.LedgerPage
local UI, Theme, Data, Charts = ns.UI, ns.Theme, ns.Data, ns.Charts

local floor, max, min = math.floor, math.max, math.min

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local DAY = 86400
local GAP = 12                 -- between cards
local PAD = 14                 -- inside a card
local HEAD_H = 30              -- card heading band
local FOOT_H = 40
local ROW_HEIGHT = 30
local MAX_ENTRIES = 1000       -- Ledger.Recent's limit
local ALL_DAYS_CAP = 366       -- bars drawn for "All" at most
local MIDDOT = " \194\183 "
local RANGES = {
    { value = 7, label = "7D", tooltip = "Last 7 days" },
    { value = 14, label = "14D", tooltip = "Last 14 days" },
    { value = 30, label = "30D", tooltip = "Last 30 days" },
    { value = 0, label = "All", tooltip = "Everything", tooltipBody = "Since the addon started counting." },
}
local VIEWS = {
    { value = "all", label = "Everything" },
    { value = "in", label = "Earned" },
    { value = "out", label = "Spent" },
}
-- Always listed under "Spent on", even at zero (plan: Travel and Training).
local ALWAYS_OUT = { travel = true, training = true }

local COLS = {
    { key = "when", label = "When", width = 104, minWidth = 78 },
    { key = "char", label = "Character", width = 100, minWidth = 70 },
    { key = "source", label = "Source", width = 128, minWidth = 92 },
    { key = "detail", label = "Detail", width = "fill", minWidth = 90 },
    { key = "amount", label = "Amount", width = 112, minWidth = 86, justify = "RIGHT" },
}
local COL_OPTS = { padLeft = 12, padRight = 12, gap = 10 }

---------------------------------------------------------------------------
-- State (session only, apart from the range)
---------------------------------------------------------------------------

local S = {
    built = false,
    shown = false,
    ui = nil,
    char = nil,        -- character filter: nil = all
    view = "all",      -- "all" | "in" | "out"
    filter = nil,      -- a source key, or nil
    pending = nil,     -- options from LedgerPage.Show, applied on show
    chars = {},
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

local function range()
    local r = tonumber(Data.Get("ledger.range"))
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

local function money(c, opts)
    return UI.FormatMoney(c, opts)
end

local function netColor(c)
    c = num(c)
    if not c or c == 0 then return "text" end
    return c > 0 and "good" or "bad"
end

-- Characters on this market, me first (Data.CharsOnMarket, contract 3.3;
-- the same rule is applied here until it exists).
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

local function charEntry(key)
    for _, ch in ipairs(S.chars) do
        if ch.charKey == key then return ch end
    end
    return nil
end

local function charName(key)
    local ch = charEntry(key)
    if ch then return ch.name or key end
    return key and (tostring(key):match("^[^%-]+") or key) or ""
end

local function sourceLabel(L, key)
    if L and type(L.SourceLabel) == "function" then return L.SourceLabel(key) end
    return tostring(key or "")
end

-- "Today 14:32", "Yesterday 09:10", "Mon 18:05" (this week), else "03 Dec".
local function whenText(t)
    t = num(t)
    if not t then return "-" end
    local now = time()
    local day = date("%Y%m%d", t)
    if day == date("%Y%m%d", now) then return "Today " .. date("%H:%M", t) end
    if day == date("%Y%m%d", now - DAY) then return "Yesterday " .. date("%H:%M", t) end
    if now - t < 6 * DAY then return date("%a %H:%M", t) end
    return date("%d %b", t)
end

-- What Ledger.Recent / CopyText filter on: a source, a direction, or nil.
local function filterArg()
    if S.filter then return S.filter end
    if S.view == "in" or S.view == "out" then return S.view end
    return nil
end

---------------------------------------------------------------------------
-- Copy as text: a panel over the table with a selected, read-only text box
---------------------------------------------------------------------------

local function buildCopy(ui, page)
    local o = UI.Panel(page, { bg = "panel", border = "line" })
    o:SetPoint("TOPLEFT", ui.tableCard, "TOPLEFT", 0, 0)
    o:SetPoint("BOTTOMRIGHT", ui.tableCard, "BOTTOMRIGHT", 0, 0)
    o:SetFrameLevel(ui.tableCard:GetFrameLevel() + 30)
    o:EnableMouse(true)
    o:Hide()
    o.esTitle = UI.Text(o, "head", "text", { text = "Copy as text" })
    o.esTitle:SetPoint("TOPLEFT", o, "TOPLEFT", PAD, -PAD + 1)
    o.esClose = UI.IconButton(o, "close", "Close", function() o:Hide() end,
        { glyph = true, size = 24, iconSize = 12, desc = "Back to the entries." })
    o.esClose:SetPoint("TOPRIGHT", o, "TOPRIGHT", -8, -8)
    o.esHint = UI.Text(o, "small", "textDim", { justify = "RIGHT",
        text = "Press Ctrl+C to copy. Escape closes it." })
    o.esHint:SetPoint("RIGHT", o.esClose, "LEFT", -10, 0)
    o.esHint:SetPoint("LEFT", o.esTitle, "RIGHT", 16, 0)

    local well = UI.Panel(o, { bg = "sunk", border = "border", role = "control" })
    well:SetPoint("TOPLEFT", o, "TOPLEFT", PAD, -(PAD + HEAD_H))
    well:SetPoint("BOTTOMRIGHT", o, "BOTTOMRIGHT", -PAD, PAD)
    local scroll = CreateFrame("ScrollFrame", nil, well)
    scroll:SetPoint("TOPLEFT", well, "TOPLEFT", 8, -6)
    scroll:SetPoint("BOTTOMRIGHT", well, "BOTTOMRIGHT", -8, 6)
    local edit = CreateFrame("EditBox", nil, scroll)
    edit:SetMultiLine(true)
    edit:SetAutoFocus(false)
    edit:SetWidth(300)
    edit:SetHeight(20)
    scroll:SetScrollChild(edit)
    Theme.Register(edit, function(self)
        Theme.ApplyFont(self, "small")
        Theme.TextColor(self, "text")
    end)
    o.esScroll, o.esEdit = scroll, edit

    local function clampScroll(v)
        local maxV = scroll:GetVerticalScrollRange() or 0
        scroll:SetVerticalScroll(max(0, min(maxV, v)))
    end
    UI.Script(scroll, "OnSizeChanged", function(self, w)
        edit:SetWidth(max(50, w or self:GetWidth() or 300))
        self:UpdateScrollChildRect()
    end, "ledger copy size")
    UI.Script(scroll, "OnMouseWheel", function(self, delta)
        clampScroll((self:GetVerticalScroll() or 0) - delta * 40)
    end, "ledger copy wheel")
    scroll:EnableMouseWheel(true)
    -- Read-only: typing puts the text back (and selects it again).
    UI.Script(edit, "OnTextChanged", function(self, userInput)
        if userInput and o.esText then
            self:SetText(o.esText)
            self:HighlightText()
        end
        scroll:UpdateScrollChildRect()
    end, "ledger copy text")
    -- Keep the cursor in view while moving through the text with the keys.
    UI.Script(edit, "OnCursorChanged", function(_, _, y, _, h)
        y = -(tonumber(y) or 0)
        h = tonumber(h) or 0
        local top = scroll:GetVerticalScroll() or 0
        local view = scroll:GetHeight() or 0
        if y < top then
            clampScroll(y)
        elseif y + h > top + view then
            clampScroll(y + h - view)
        end
    end, "ledger copy cursor")
    UI.Script(edit, "OnEscapePressed", function(self)
        self:ClearFocus()
        o:Hide()
    end, "ledger copy escape")
    UI.Script(o, "OnHide", function()
        edit:ClearFocus()
    end, "ledger copy hide")

    function o:esOpen(text)
        self.esText = text or ""
        edit:SetText(self.esText)
        self:Show()
        scroll:SetVerticalScroll(0)
        edit:SetFocus()
        edit:HighlightText()
    end
    -- Refresh the text while open: keeps the scroll place and the focus.
    function o:esSetText(text)
        text = text or ""
        if text == self.esText then return end
        local v = scroll:GetVerticalScroll() or 0
        self.esText = text
        edit:SetText(text)
        scroll:UpdateScrollChildRect()
        clampScroll(v)
        if edit:HasFocus() then edit:HighlightText() end
    end
    return o
end

---------------------------------------------------------------------------
-- The table rows
---------------------------------------------------------------------------

local function createRow(row)
    local c = {}
    c.when = UI.Text(row, "small", "textDim")
    c.char = UI.Text(row, "small", "text2")
    c.source = UI.Text(row, "body", "text2")
    c.detail = UI.Text(row, "body", "text")
    c.amount = UI.Money(row, "number", "text")
    UI.PlaceColumns(row, COLS, c, COL_OPTS)
    UI.TruncTooltip(c.detail, row)
    UI.TruncTooltip(c.source, row)
    UI.TruncTooltip(c.char, row)
    row.esCells = c
end

local function updateRow(row, e)
    local c = row.esCells
    local L = ledger()
    c.when:SetText(whenText(e.t))
    c.char:SetText(charName(e.charKey))
    local ch = charEntry(e.charKey)
    UI.SetTextStyle(c.char, nil, ch and Charts.ClassColor(ch.class) or "text2")
    c.source:SetText(sourceLabel(L, e.source))
    local detail = e.detail and tostring(e.detail) or ""
    if num(e.qty) and e.qty > 1 then detail = detail .. (detail ~= "" and " x" or "x") .. e.qty end
    c.detail:SetText(detail ~= "" and detail or "-")
    UI.SetTextStyle(c.detail, nil, detail ~= "" and "text" or "textDim")
    local copper = num(e.copper)
    c.amount:SetMoney(copper, { sign = true })
    UI.SetTextStyle(c.amount, nil, netColor(copper))
end

---------------------------------------------------------------------------
-- Building the page
---------------------------------------------------------------------------

local render, layout   -- defined below

local function build(parent, page)
    local ui = {}
    S.ui = ui
    ui.parent = parent

    -- Top bar: view, source filter, character chips.
    local top = CreateFrame("Frame", nil, parent)
    top:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    top:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, 0)
    top:SetHeight(Theme.Get().controlHeight)
    ui.top = top
    ui.view = UI.Segmented(top, VIEWS, function(value)
        S.view = value
        S.filter = nil
        render()
    end, { value = S.view })
    ui.view:SetPoint("TOPLEFT", top, "TOPLEFT", 0, 0)
    ui.filterChip = UI.Chip(top, "", function()
        S.filter = nil
        render()
    end, { on = true, tooltip = "Only this source", tooltipBody = "Click to show every source again." })
    ui.filterChip:SetPoint("LEFT", ui.view, "RIGHT", 8, 0)
    ui.filterChip:Hide()
    ui.chars = Charts.CharChips(top, function(key)
        S.char = key
        render()
    end)

    -- Gold in and out (bars) and the totals.
    local chartCard = UI.Panel(parent, { bg = "panel", border = "line" })
    chartCard:SetPoint("TOPLEFT", top, "BOTTOMLEFT", 0, -GAP)
    ui.chartCard = chartCard
    ui.chartTitle = UI.Text(chartCard, "head", "text", { text = "Gold in and out" })
    ui.chartTitle:SetPoint("TOPLEFT", chartCard, "TOPLEFT", PAD, -PAD + 1)
    ui.range = Charts.RangeChips(chartCard, RANGES, function(value)
        Data.Set("ledger.range", value)
        render()
    end, { value = range() })
    ui.range:SetPoint("TOPRIGHT", chartCard, "TOPRIGHT", -PAD, -PAD + 4)
    ui.bars = Charts.Bars(chartCard, {
        legend = true, xLabels = true,
        up = { label = "in", color = "good", color2 = "good" },
        down = { label = "out", color = "warn" },
        emptyText = "No gold in or out in this range yet.",
    })
    ui.bars:SetPoint("TOPLEFT", chartCard, "TOPLEFT", PAD, -(PAD + HEAD_H))
    ui.bars:SetPoint("BOTTOMRIGHT", chartCard, "BOTTOMRIGHT", -PAD, PAD - 2)

    local totals = UI.Panel(parent, { bg = "panel", border = "line" })
    totals:SetPoint("TOPLEFT", chartCard, "TOPRIGHT", GAP, 0)
    totals:SetPoint("TOPRIGHT", top, "BOTTOMRIGHT", 0, -GAP)
    ui.totals = totals
    ui.totalsTitle = UI.Text(totals, "head", "text", { text = "Totals" })
    ui.totalsTitle:SetPoint("TOPLEFT", totals, "TOPLEFT", PAD, -PAD + 1)
    ui.totalsNote = UI.Text(totals, "small", "textDim", { justify = "RIGHT" })
    ui.totalsNote:SetPoint("TOPRIGHT", totals, "TOPRIGHT", -PAD, -PAD - 3)
    ui.totalsNote:SetPoint("LEFT", ui.totalsTitle, "RIGHT", 12, 0)
    local function pickSource(item)
        S.filter = item.key
        S.view = "all"
        render()
    end
    ui.inBars = Charts.HBars(totals, { height = 100, rowHeight = 18, title = "Earned from", color = "good",
        onClick = pickSource, clickHint = "Click to show only these.", emptyText = "Nothing earned yet." })
    ui.outBars = Charts.HBars(totals, { height = 100, rowHeight = 18, title = "Spent on", color = "warn",
        onClick = pickSource, clickHint = "Click to show only these.", emptyText = "Nothing spent yet." })

    -- The entry table.
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", chartCard, "BOTTOMLEFT", 0, -GAP)
    card:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    ui.tableCard = card
    ui.header = UI.HeaderRow(card, COLS, nil, COL_OPTS)
    ui.header:SetPoint("TOPLEFT", card, "TOPLEFT", 1, -1)
    ui.header:SetPoint("TOPRIGHT", card, "TOPRIGHT", -1, -1)

    local foot = CreateFrame("Frame", nil, card)
    foot:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD, 0)
    foot:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -PAD, 0)
    foot:SetHeight(FOOT_H)
    ui.foot = foot
    local footLine = UI.Divider(card, false, "line")
    footLine:SetPoint("BOTTOMLEFT", foot, "TOPLEFT", -PAD + 1, 0)
    footLine:SetPoint("BOTTOMRIGHT", foot, "TOPRIGHT", PAD - 1, 0)
    ui.copy = UI.Button(foot, "Copy as text", function()
        local L = ledger()
        if not L or type(L.CopyText) ~= "function" then return end
        ui.copyPanel:esOpen(L.CopyText(S.char, rangeDays(), filterArg()))
    end, { height = 26, tooltip = "Copy as text",
           tooltipBody = "Shows these entries as plain text, ready to copy into a note or a spreadsheet." })
    ui.copy:SetPoint("RIGHT", foot, "RIGHT", 0, 0)
    ui.count = UI.Text(foot, "small", "textDim")
    ui.count:SetPoint("LEFT", foot, "LEFT", 0, 0)
    ui.balance = UI.Pill(foot, "", "neutral")
    ui.balance:SetPoint("LEFT", ui.count, "RIGHT", 10, 0)
    ui.balance:EnableMouse(true)
    UI.AttachTooltip(ui.balance, function() return ui.balance.esTipT end, function() return ui.balance.esTipB end)
    ui.count:SetWordWrap(false)

    ui.list = UI.ScrollList(card, {
        rowHeight = ROW_HEIGHT,
        createRow = createRow,
        updateRow = updateRow,
        emptyTitle = "No entries yet",
        emptyText = "Gold you loot, earn or spend shows here from now on.",
        onEnter = function(e, row)
            if not num(e.itemID) then return end
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(e.itemID)
            local r, g, b = Theme.Color("highlightHi")
            GameTooltip:AddLine("Click to see its prices in Insights.", r, g, b, true)
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
        onClick = function(e)
            if num(e.itemID) and ns.Insights and type(ns.Insights.ShowItem) == "function" then
                ns.Insights.ShowItem(e.itemID)
            end
        end,
    })
    ui.list:SetPoint("TOPLEFT", ui.header, "BOTTOMLEFT", 0, 0)
    ui.list:SetPoint("RIGHT", card, "RIGHT", -1, 0)
    ui.list:SetPoint("BOTTOM", foot, "TOP", 0, 2)

    ui.copyPanel = buildCopy(ui, parent)

    UI.Script(parent, "OnSizeChanged", function() layout() end, "ledger size")
    S.built = true
end

---------------------------------------------------------------------------
-- Layout (any width; heights share what the page has)
---------------------------------------------------------------------------

layout = function()
    local ui = S.ui
    if not ui or not S.built then return end
    local W, H = ui.parent:GetWidth() or 0, ui.parent:GetHeight() or 0
    if W < 50 or H < 50 then return end
    local ch = Theme.Get().controlHeight

    -- Top bar: chips on the right when they fit beside the view, else below.
    local leftW = ui.view:GetWidth() + (ui.filterChip:IsShown() and (8 + ui.filterChip:GetWidth()) or 0)
    local chipsW = ui.chars:NaturalWidth()
    ui.chars:ClearAllPoints()
    local topH = ch
    if leftW + 24 + chipsW <= W then
        ui.chars:Flow(chipsW + 1)
        ui.chars:SetWidth(chipsW)
        ui.chars:SetPoint("TOPRIGHT", ui.top, "TOPRIGHT", 0, 0)
    else
        local h = ui.chars:Flow(W)
        ui.chars:SetWidth(W)
        ui.chars:SetPoint("TOPLEFT", ui.top, "TOPLEFT", 0, -(ch + 8))
        topH = ch + 8 + h
    end
    ui.top:SetHeight(topH)

    -- Middle: about a third of the page, leaving the table room for rows.
    local free = H - topH - GAP * 2
    local midH = max(140, min(230, floor(H * 0.34)))
    midH = min(midH, max(120, free - 190))
    local chartW = floor((W - GAP) * 0.56)
    ui.chartCard:SetSize(chartW, midH)
    ui.totals:SetHeight(midH)

    -- Totals: two columns of bars inside the card.
    local tw = W - chartW - GAP   -- the card's width by its anchors (may not be resolved yet)
    local colW = floor((tw - PAD * 2 - GAP) / 2)
    local barsH = midH - PAD - HEAD_H - PAD + 6
    ui.inBars:ClearAllPoints()
    ui.inBars:SetPoint("TOPLEFT", ui.totals, "TOPLEFT", PAD - 4, -(PAD + HEAD_H - 4))
    ui.inBars:SetSize(max(1, colW), max(1, barsH))
    ui.outBars:ClearAllPoints()
    ui.outBars:SetPoint("TOPLEFT", ui.inBars, "TOPRIGHT", GAP, 0)
    ui.outBars:SetSize(max(1, tw - PAD * 2 - GAP - colW + 8), max(1, barsH))
    ui.totalsNote:SetShown((ui.totalsNote:GetUnboundedStringWidth() or 0) + (ui.totalsTitle:GetUnboundedStringWidth() or 0) + 12 <= tw - PAD * 2)

    -- The chart heading gives way to the range chips when the card is narrow.
    local room = chartW - PAD * 2 - ui.range:GetWidth() - 12
    ui.chartTitle:SetShown((ui.chartTitle:GetUnboundedStringWidth() or 0) <= room)

    -- Footer: the count gives way to the pill and the button.
    ui.count:ClearAllPoints()
    ui.count:SetPoint("LEFT", ui.foot, "LEFT", 0, 0)
    local pillW = ui.balance:IsShown() and (ui.balance:GetWidth() + 10) or 0
    local countW = max(40, (W - PAD * 2) - ui.copy:GetWidth() - 16 - pillW)
    ui.count:SetWidth(countW)
    local textW = min(countW, (ui.count:GetUnboundedStringWidth() or 0) + 2)
    ui.balance:ClearAllPoints()
    ui.balance:SetPoint("LEFT", ui.foot, "LEFT", textW + 10, 0)
end

---------------------------------------------------------------------------
-- Filling the page
---------------------------------------------------------------------------

local function totalsItems(L, totals, dir)
    local out = {}
    local by = totals and type(totals.bySource) == "table" and totals.bySource or {}
    local seen = {}
    local sources = (L and type(L.SOURCES) == "table") and L.SOURCES or {}
    for _, src in ipairs(sources) do
        local key = src.key
        if key and (src.dir == dir or src.dir == "both") then
            seen[key] = true
            local t = by[key]
            local v = type(t) == "table" and num(dir == "in" and t.inn or t.out) or nil
            if v and v > 0 then
                out[#out + 1] = { key = key, label = src.label or sourceLabel(L, key), value = v }
            elseif dir == "out" and ALWAYS_OUT[key] then
                out[#out + 1] = { key = key, label = src.label or sourceLabel(L, key), value = 0,
                                  text = "none yet", valueColor = "textDim" }
            end
        end
    end
    -- Sources the list does not name (an older or newer ledger).
    for key, t in pairs(by) do
        if not seen[key] and type(t) == "table" then
            local v = num(dir == "in" and t.inn or t.out)
            if v and v > 0 then out[#out + 1] = { key = key, label = sourceLabel(L, key), value = v } end
        end
    end
    table.sort(out, function(a, b)
        if a.value ~= b.value then return a.value > b.value end
        return tostring(a.label) < tostring(b.label)
    end)
    return out
end

-- Days the "All" range covers: since the earliest start of the filtered
-- characters (Ledger.Series with no day count runs from there).
local function allDays(L, k)
    if type(L.Series) ~= "function" then return 30 end
    local s = L.Series(k, nil)
    local n = type(s) == "table" and #s or 0
    return max(1, min(ALL_DAYS_CAP, n))
end

local function renderBars(L, k)
    local ui = S.ui
    local points = {}
    if L and type(L.DayPoints) == "function" then
        local days = rangeDays() or allDays(L, k)
        for _, p in ipairs(L.DayPoints(k, days) or {}) do
            points[#points + 1] = {
                x = p.x,
                up = (S.view ~= "out") and num(p.inn) or nil,
                down = (S.view ~= "in") and num(p.out) or nil,
            }
        end
    end
    ui.bars:SetPoints(points)
end

local function renderBalance(L, k)
    local ui = S.ui
    local pill = ui.balance
    if not L or type(L.Balance) ~= "function" then
        pill:Hide()
        return
    end
    local keys = {}
    if k then
        keys[1] = k
    else
        for _, ch in ipairs(S.chars) do keys[#keys + 1] = ch.charKey end
    end
    local checked, off = 0, {}
    for _, key in ipairs(keys) do
        local b = L.Balance(key)
        if type(b) == "table" then
            checked = checked + 1
            if not b.ok then off[#off + 1] = { key = key, diff = num(b.diff) } end
        end
    end
    if checked == 0 then
        pill:Hide()
        return
    end
    pill:Show()
    if #off == 0 then
        pill:SetPill("Balanced", "good")
        pill.esTipT = "Balanced"
        pill.esTipB = "Your real gold matches the ledger: the gold you started with plus everything booked since."
    else
        if k then
            pill:SetPill("Off by " .. money(math.abs(off[1].diff or 0), { style = "plain" }), "warn")
        else
            pill:SetPill(#off == 1 and "1 character off" or (#off .. " characters off"), "warn")
        end
        local lines = {}
        for _, o in ipairs(off) do
            local d = o.diff or 0
            lines[#lines + 1] = charName(o.key) .. ": " .. (d > 0 and "more gold than booked, " or "less gold than booked, ")
                .. money(math.abs(d), { style = "plain" })
        end
        pill.esTipT = "Not balanced"
        pill.esTipB = table.concat(lines, "\n") ..
            "\nGold that moved while the addon was off is booked as Not seen at the next login."
    end
end

render = function()
    if not S.built or ns.dead then return end
    local ui = S.ui
    local L = ledger()

    S.chars = charsOnMarket()
    ui.chars:SetChars(S.chars)
    ui.chars:SetValue(S.char)
    S.char = ui.chars:GetValue()
    local k = S.char
    ui.view:SetValue(S.view)
    ui.range:SetValue(range())
    if S.filter then
        ui.filterChip:SetLabel("Only: " .. sourceLabel(L, S.filter))
        ui.filterChip:SetOn(true)
        ui.filterChip:Show()
    else
        ui.filterChip:Hide()
    end

    -- Bars and totals.
    renderBars(L, k)
    local totals = (L and type(L.Totals) == "function") and L.Totals(k, rangeDays()) or nil
    ui.inBars:SetItems(totalsItems(L, totals, "in"))
    ui.outBars:SetItems(totalsItems(L, totals, "out"))
    local note = rangeText()
    if totals and num(totals.net) then
        note = note .. MIDDOT .. "net " .. money(totals.net, { goldOnly = true, sign = true })
    end
    ui.totalsNote:SetText(note)

    -- Entries.
    local entries = {}
    if L then
        local list = L.Recent(k, MAX_ENTRIES, filterArg()) or {}
        local days = rangeDays()
        local first = days and (Data.Day() - days + 1) or nil
        for _, e in ipairs(list) do
            if type(e) == "table" and num(e.t) and (not first or Data.Day(e.t) >= first) then
                entries[#entries + 1] = e
            end
        end
    end
    if not L then
        ui.list:SetEmpty("The ledger is not loaded", "Try /reload. If it stays empty, paste /coffers probe ledger.")
    elseif S.filter or S.view ~= "all" or range() ~= 0 then
        ui.list:SetEmpty("Nothing here", "No entries match in this range. Try All, or another view.")
    else
        ui.list:SetEmpty("No entries yet", "Gold you loot, earn or spend shows here from now on.")
    end
    ui.list:SetItems(entries)
    local count = #entries == 1 and "1 entry" or (#entries .. " entries")
    if #entries >= MAX_ENTRIES then count = "Latest " .. MAX_ENTRIES .. " entries" end
    ui.count:SetText(count .. MIDDOT .. rangeText())
    ui.copy:SetEnabled(L ~= nil and type(L.CopyText) == "function" and #entries > 0)
    renderBalance(L, k)
    if ui.copyPanel:IsShown() and L and type(L.CopyText) == "function" then
        ui.copyPanel:esSetText(L.CopyText(k, rangeDays(), filterArg()))
    end
    layout()
end

local function renderSoon(delay)
    if not S.built or not S.shown then return end
    ns.Debounce("ledger page", delay or 0.3, render, "ledger page")
end

-- Options from LedgerPage.Show, checked against what exists now.
local function applyPending()
    local p = S.pending
    if not p then return end
    S.pending = nil
    S.chars = charsOnMarket()
    S.char = (p.char and charEntry(p.char)) and p.char or nil
    S.view = (p.view == "in" or p.view == "out") and p.view or "all"
    S.filter = (type(p.filter) == "string" and p.filter ~= "") and p.filter or nil
    if S.filter then S.view = "all" end
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- Opens the Ledger. opts = { char = charKey, view = "all"|"in"|"out",
-- filter = sourceKey } (all optional; a source filter shows that source
-- in both directions).
function LedgerPage.Show(opts)
    opts = type(opts) == "table" and opts or {}
    S.pending = { char = opts.char, view = opts.view, filter = opts.filter }
    ns.OpenPage("ledger")
    -- Already on the page: onShow will not run again, so apply here.
    if S.built and S.shown and S.pending then
        applyPending()
        render()
    end
end

---------------------------------------------------------------------------
-- Page, nav group, slash command and signals
---------------------------------------------------------------------------

if ns.Window.RegisterNavGroup then
    ns.Window.RegisterNavGroup("gold", { title = "Gold", order = 40 })
end

if ns.Window.RegisterPage then
    ns.Window.RegisterPage("ledger", {
        title = "Ledger",
        navGroup = "gold",
        order = 10,
        build = build,
        onShow = function()
            S.shown = true
            applyPending()
            render()
        end,
        onHide = function()
            S.shown = false
            if S.ui and S.ui.copyPanel then S.ui.copyPanel:Hide() end
        end,
    })
end

ns.RegisterSlash("ledger", function() ns.OpenPage("ledger") end, "open the gold ledger")

ns.Listen("LedgerChanged", function() renderSoon() end, "ledger page changed")
ns.Listen("MarketChanged", function()
    S.char = nil
    S.filter = nil
    renderSoon(0)
end, "ledger page market")
-- Font changes move every width: lay out again after the repaint.
ns.Listen("ThemeChanged", function() if S.built then layout() end end, "ledger page theme")
