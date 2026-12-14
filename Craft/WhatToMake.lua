-- EmberSoul Coffers: the What to make page (GPL-3.0, see Core.lua).
--
-- Page "make" in the Crafting group (mockup Crafting.dc.html): every saved
-- recipe of the viewed crafter's profession with its cost, usual sale
-- price, profit each, margin and sales a day, from the cost model in
-- Craft/Recipes.lua (ns.Craft.Cost: reagents at the cheapest of the AH,
-- a vendor, or crafting them yourself one level deep).
--   * chips: Profitable only, I can craft now, Sells at least 10 a day
--     (saved in settings.craft.make),
--   * the table sorts by profit x sales a day; enchants and recipes with
--     no price are listed last, with the reason in a tooltip,
--   * the detail card: what it takes (with where each price comes from),
--     sale price, AH cut, profit, the Make stepper, missing reagents with
--     "Add to shopping list" and "Buy missing", or "Craft N",
--   * the "Crafter" sidebar card picks whose recipes are shown.
--
-- "Craft N" calls ns.Craft.Queue.CraftClick directly inside its own
-- OnClick, first thing, one call per press, never in combat. When the
-- profession is not open it is the "Open <Profession>" button (it calls
-- ns.Craft.Takeover.Open in its click; Takeover's secure fallback overlay
-- via AttachOpen); on an alt it is disabled. An empty list offers
-- "Read my professions" (Takeover's quiet read).

local ADDON, ns = ...
local UI, Theme, Data, Window = ns.UI, ns.Theme, ns.Data, ns.Window

ns.Craft.Make = ns.Craft.Make or {}
local Make = ns.Craft.Make
local Craft = ns.Craft

local floor, max, min = math.floor, math.max, math.min
local format = string.format

local PAD = 14
local DETAIL_W, DETAIL_MIN_W = 330, 300
local COL_GAP = 14
local REAG_H = 32
local MAX_REAG = 8
local MAX_MISS = 4
local MAKE_MAX = 9999
local BUSY_PER_DAY = 10
local MIDDOT = " \194\183 "
local TIMES = " \195\151 "
local TRIVIAL = (Enum and Enum.TradeskillRelativeDifficulty and Enum.TradeskillRelativeDifficulty.Trivial) or 3

local SOURCE_PILL = { AH = "accent", Vendor = "neutral", Craft = "good", Yours = "good" }

---------------------------------------------------------------------------
-- Helpers (other modules are looked up at call time)
---------------------------------------------------------------------------

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function Recipes() return Craft.Recipes end
local function Cost() return Craft.Cost end
local function Queue() return Craft.Queue end
local function Takeover() return Craft.Takeover end
local function Shopping() return ns.Shopping end
local function Pages() return Craft.Pages end

local function me() return Data.CharKey() end
local function viewChar() return call(Craft, "ViewChar") or me() end
local function viewProf() return call(Craft, "ViewProf") end

local function isMe(charKey)
    if charKey == nil then return false end
    local r = call(Craft, "IsMe", charKey)
    if r == nil then return charKey == me() end
    return r and true or false
end

local function isLive(charKey, skill)
    if skill == nil or not isMe(charKey) then return false end
    return call(Recipes(), "IsLive", skill) and true or false
end

-- PLAYER_REGEN_DISABLED fires before the lockdown starts, so InCombatLockdown()
-- is still false in its handlers: we track the fight ourselves as well.
local combatFlag = false
local function inCombat() return combatFlag or (InCombatLockdown() and true or false) end
-- The Auction House is open and a profession can't open beside it on this
-- screen: the Open button asks twice and a read waits until it closes
-- (Takeover.NeedsConfirm).
local function ahOpen() return call(Takeover(), "NeedsConfirm") and true or false end

local function num(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return tonumber(v)
end

local function itemName(itemID)
    local fn = Pages() and Pages().ItemName
    if fn then return fn(itemID) end
    local name = itemID and C_Item.GetItemNameByID(itemID)
    if type(name) ~= "string" or ns.IsSecret(name) or name == "" then return "Item " .. tostring(itemID) end
    return name
end

local function charName(charKey)
    local fn = Pages() and Pages().CharName
    if fn then return fn(charKey) end
    return type(charKey) == "string" and (string.match(charKey, "^([^%-]+)") or charKey) or "?"
end

local function profName(charKey, skill)
    local fn = Pages() and Pages().ProfName
    if fn then return fn(charKey, skill) end
    return call(Recipes(), "ProfessionName", skill) or "the profession"
end

local function agoText(t)
    local fn = Pages() and Pages().AgoText
    if fn then return fn(t) end
    return nil
end

local function leftText(sec)
    local fn = Pages() and Pages().LeftText
    if fn then return fn(sec) end
    return floor((num(sec) or 0) / 3600) .. " h"
end

local function diffColor(d)
    local fn = Pages() and Pages().DiffColor
    if fn then return fn(d) end
    return "textDim"
end

local function classColor(classFile)
    local fn = Pages() and Pages().ClassColor
    if fn then return fn(classFile) end
    return "highlight"
end

local function toast(text)
    local fn = Pages() and Pages().Toast
    if fn and Make.root then fn(Make.root, text) end
end

local function moneyText(fs, text)
    fs.esCopper = nil
    fs:SetText(text or "")
end

local function cutPct()
    local p = num(Data.Get("ahCutPct")) or 5
    if p == floor(p) then return tostring(floor(p)) end
    return tostring(p)
end

local function itemQuality(itemID)
    if not itemID then return nil end
    local q = C_Item.GetItemQualityByID(itemID)
    if q == nil or ns.IsSecret(q) then return nil end
    return q
end

local function yieldText(row)
    if row.enchant then return "makes 1 enchant" end
    local a = num(row.qMin) or 1
    local b = num(row.qMax) or a
    if b > a then return "makes " .. a .. "-" .. b end
    return "makes " .. a
end

-- The small note under a recipe's name in the table.
local function recipeNote(row)
    local left = call(Recipes(), "CooldownLeft", row)
    if type(left) == "number" then
        if left > 0 then return "Cooldown in " .. leftText(left) end
        return "Cooldown ready"
    end
    local d = num(row.difficulty)
    if d == nil then return "" end
    if d >= TRIVIAL then return "No skill-up" end
    if d == TRIVIAL - 1 then return "Easy" end
    return "Skill-up chance"
end

-- Why a row has no profit figure (tooltip).
local function unpricedReason(r)
    local info, row = r.info, r.row
    if row.enchant or (info and info.enchant) then
        return "Enchants are sold as a service, so there is no auction price to compare."
    end
    if not info then return "No cost figures yet." end
    if type(info.unpriced) == "table" and #info.unpriced > 0 then
        local names = {}
        for i, id in ipairs(info.unpriced) do
            if i > 4 then
                names[#names + 1] = "and " .. (#info.unpriced - 4) .. " more"
                break
            end
            names[#names + 1] = itemName(id)
        end
        return "No price yet for " .. table.concat(names, ", ") .. ". A scan or a vendor visit fills it in."
    end
    if info.sell == nil then
        return "No auction price seen for " .. itemName(row.out) .. " yet. A scan fills it in."
    end
    return "Not enough price data yet."
end

---------------------------------------------------------------------------
-- Model
---------------------------------------------------------------------------

local M = {
    rows = {},
    selID = nil,
    n = 1,
    sortKey = nil,     -- nil = profit x sales a day
    sortAsc = false,
    viewKey = nil,
    dirty = true,
}
local V -- widgets, made on first show

local function makeFilters()
    local f = Data.Get("craft.make")
    return type(f) == "table" and f or {}
end

local function sortValue(r, key)
    local info = r.info
    if not info then return nil end
    if key == "cost" then return num(info.cost)
    elseif key == "sell" then return num(info.sell)
    elseif key == "profit" then return num(info.profit)
    elseif key == "margin" then return num(info.margin)
    elseif key == "perDay" then return num(info.perDay)
    end
    return r.score
end

local function buildRowsNow(char, skill)
    local list = (char and skill) and call(Recipes(), "List", char, skill) or nil
    if type(list) ~= "table" then list = {} end
    local f = makeFilters()
    local rows = {}
    local expires   -- earliest cooldown end among the rows (GetTime): the built table goes stale then
    for _, e in ipairs(list) do
        local row = e.row
        if type(row) == "table" then
            local info = call(Cost(), "Recipe", char, e.recipeID)
            if type(info) ~= "table" then info = nil end
            local profit = info and num(info.profit)
            local priced = info ~= nil and not (row.enchant or info.enchant) and num(info.cost) ~= nil and profit ~= nil
            local perDay = info and num(info.perDay)
            local left = call(Recipes(), "CooldownLeft", row)
            local onCd = type(left) == "number" and left > 0
            if onCd then expires = min(expires or (GetTime() + left), GetTime() + left) end
            local ok = true
            if f.profit and not (priced and profit > 0) then ok = false end
            if ok and f.now and not (info and (num(info.canMake) or 0) >= 1 and not onCd) then ok = false end
            if ok and f.busy and not (perDay and perDay >= BUSY_PER_DAY) then ok = false end
            if ok then
                rows[#rows + 1] = {
                    id = e.recipeID, row = row, info = info, priced = priced,
                    name = row.name or ("Recipe " .. tostring(e.recipeID)),
                    score = (priced and perDay) and profit * perDay or nil,
                }
            end
        end
    end
    local key, asc = M.sortKey, M.sortAsc
    table.sort(rows, function(a, b)
        -- Enchants and unpriced recipes always come last, by name.
        if a.priced ~= b.priced then return a.priced end
        if not a.priced then return a.name < b.name end
        local va, vb = sortValue(a, key), sortValue(b, key)
        if va == nil and vb == nil then
            if key == nil then
                local pa, pb = num(a.info.profit) or 0, num(b.info.profit) or 0
                if pa ~= pb then return pa > pb end
            end
            return a.name < b.name
        end
        if va == nil then return false end
        if vb == nil then return true end
        if va ~= vb then
            if key == nil or not asc then return va > vb end
            return va < vb
        end
        return a.name < b.name
    end)
    return rows, list, expires
end

-- Built tables per character, profession, filters and sort: reused until
-- recipes, prices or costs change (builtGen, bumped by the signals at the
-- bottom). An outdated entry is still shown while the new one is built, so
-- only the very first build shows the loading state.
local BUILT, builtCount, builtGen = {}, 0, 1
local BUILT_MAX = 16

local function invalidateBuilt() builtGen = builtGen + 1 end

local function warmDone()
    if Make.Refresh then Make.Refresh() end
end

-- rows, list, loading (true while the first build is still running:
-- Cost.Warm spreads a big profession's costs over frames).
local function buildRows()
    local char, skill = viewChar(), viewProf()
    local f = makeFilters()
    local bkey = table.concat({ tostring(char), tostring(skill), f.profit and "p" or "", f.now and "n" or "",
                                f.busy and "b" or "", tostring(M.sortKey or ""), M.sortAsc and "a" or "" }, "|")
    local b = BUILT[bkey]
    local rows, list, loading
    if b and b.gen == builtGen and not (b.expires and GetTime() >= b.expires) then
        rows, list = b.rows, b.list
    else
        local ready = true
        local C = Cost()
        if char and skill and C and type(C.Warm) == "function" then
            ready = C.Warm(char, skill, warmDone) and true or false
        end
        if ready then
            local expires
            rows, list, expires = buildRowsNow(char, skill)
            if not b then
                if builtCount >= BUILT_MAX then
                    wipe(BUILT)
                    builtCount = 0
                end
                builtCount = builtCount + 1
            end
            BUILT[bkey] = { gen = builtGen, rows = rows, list = list, expires = expires }
        elseif b then
            rows, list = b.rows, b.list
        else
            rows, list, loading = {}, {}, true
        end
    end
    M.rows = rows
    M.total = #list
    return rows, list, loading
end

---------------------------------------------------------------------------
-- Table rows
---------------------------------------------------------------------------

local COLS = {
    { key = "name", label = "Recipe", width = "fill", minWidth = 120 },
    { key = "cost", label = "Cost", width = 84, minWidth = 64, justify = "RIGHT", sortable = true },
    { key = "sell", label = "Sells for", width = 84, minWidth = 64, justify = "RIGHT", sortable = true },
    { key = "profit", label = "Profit each", width = 84, minWidth = 70, justify = "RIGHT", sortable = true },
    { key = "margin", label = "Margin", width = 58, minWidth = 50, justify = "RIGHT", sortable = true },
    { key = "perDay", label = "Sold a day", width = 70, minWidth = 56, justify = "RIGHT", sortable = true },
}
local COL_OPTS = { padLeft = 12, padRight = 12, gap = 10 }

local function createRow(row)
    local cell = CreateFrame("Frame", nil, row)
    cell:SetHeight(32)
    row.esIcon = UI.ItemIcon(cell, 28)
    row.esIcon:SetPoint("LEFT", cell, "LEFT", 0, 0)
    row.esName = UI.Text(cell, "body", "text")
    row.esName:SetPoint("BOTTOMLEFT", row.esIcon, "RIGHT", 10, 1)
    row.esName:SetPoint("BOTTOMRIGHT", cell, "RIGHT", 0, 1)
    row.esDot = UI.Dot(cell, 6, "textDim")
    row.esDot:SetPoint("TOPLEFT", row.esIcon, "RIGHT", 10, -5)
    row.esNote = UI.Text(cell, "small", "textDim")
    row.esNote:SetPoint("TOPLEFT", row.esIcon, "RIGHT", 22, -2)
    row.esNote:SetPoint("TOPRIGHT", cell, "RIGHT", 0, -2)
    row.esCost = UI.Money(row, "number", "text2")
    row.esCost:SetJustifyH("RIGHT")
    row.esSell = UI.Money(row, "number", "text2")
    row.esSell:SetJustifyH("RIGHT")
    row.esProfit = UI.Money(row, "number", "good")
    row.esProfit:SetJustifyH("RIGHT")
    row.esMarginCell = CreateFrame("Frame", nil, row)
    row.esMarginCell:SetHeight(20)
    row.esMargin = UI.Pill(row.esMarginCell, "", "neutral")
    row.esMargin:SetPoint("RIGHT", row.esMarginCell, "RIGHT", 0, 0)
    row.esDay = UI.Text(row, "number", "text2", { justify = "RIGHT" })
    UI.PlaceColumns(row, COLS, { name = cell, cost = row.esCost, sell = row.esSell, profit = row.esProfit,
                                 margin = row.esMarginCell, perDay = row.esDay }, COL_OPTS)
end

local function updateRow(row, r)
    local rec, info = r.row, r.info
    row.esIcon:SetItem(rec.icon, itemQuality(rec.out))
    row.esName:SetText(r.name)
    local c = diffColor(rec.difficulty)
    row.esDot.esColor = c
    row.esDot:SetVertexColor(Theme.Color(c))
    row.esNote:SetText(recipeNote(rec))
    if r.priced then
        row.esCost:SetMoney(info.cost)
        row.esSell:SetMoney(info.sell)
        local profit = num(info.profit) or 0
        row.esProfit:SetMoney(profit, { sign = true })
        UI.SetTextStyle(row.esProfit, nil, profit > 0 and "good" or (profit < 0 and "bad" or "text2"))
        local m = num(info.margin)
        if m then
            local pct = floor(m * 100 + (m >= 0 and 0.5 or -0.5))
            row.esMargin:SetPill(pct .. "%", pct >= 20 and "good" or (pct < 0 and "bad" or "neutral"))
            row.esMargin:Show()
        else
            row.esMargin:Hide()
        end
    else
        row.esCost:SetMoney(info and info.cost)
        moneyText(row.esSell, "-")
        moneyText(row.esProfit, "-")
        UI.SetTextStyle(row.esProfit, nil, "textDim")
        row.esMargin:Hide()
    end
    local perDay = info and num(info.perDay)
    row.esDay:SetText(perDay and ("~" .. floor(perDay + 0.5)) or "-")
end

---------------------------------------------------------------------------
-- Detail
---------------------------------------------------------------------------

-- UNVERIFIED (T16): the button opens the profession itself (Takeover.Open in
-- craftClick); this wish only matters in Takeover's secure fallback overlay.
-- It is kept whether the button shows right now or not (Takeover places the
-- overlay when it shows), so a refresh while hidden no longer drops it.
local function setOpenOverlay(skill)
    local b = V.craftBtn
    if inCombat() then return end
    if skill then
        -- AttachOpen replaces any earlier wish for this placeholder.
        if b.esOpenFor ~= skill then
            call(Takeover(), "AttachOpen", b, skill)
            b.esOpenFor = skill
        end
    else
        -- Always drop Takeover's wish, whatever esOpenFor says: Takeover
        -- re-places a kept wish by itself when the placeholder shows again.
        call(Takeover(), "DetachOpen", b)
        b.esOpenFor = nil
    end
end

local function makeReagRow(parent)
    local r = CreateFrame("Frame", nil, parent)
    r:SetHeight(REAG_H)
    r:EnableMouse(true)
    r.esName = UI.Text(r, "body", "text")
    r.esSrc = CreateFrame("Frame", nil, r)
    r.esSrc:SetHeight(18)
    r.esPill = UI.Pill(r.esSrc, "", "neutral")
    r.esPill:SetPoint("LEFT", r.esSrc, "LEFT", 0, 0)
    r.esCost = UI.Money(r, "number", "text")
    r.esCost:SetJustifyH("RIGHT")
    UI.PlaceColumns(r, {
        { key = "name", width = "fill", minWidth = 80 },
        { key = "src", width = 58 },
        { key = "cost", width = 76, minWidth = 60, justify = "RIGHT" },
    }, { name = r.esName, src = r.esSrc, cost = r.esCost }, { padLeft = 0, padRight = 0, gap = 8 })
    r.esLine = UI.Divider(r, false, "line")
    r.esLine:SetPoint("BOTTOMLEFT")
    r.esLine:SetPoint("BOTTOMRIGHT")
    r.esMore = UI.Text(r, "small", "textDim")
    r.esMore:SetPoint("LEFT", r, "LEFT", 0, 0)
    r.esMore:Hide()
    UI.Script(r, "OnEnter", function(self)
        if not self.esItemID then return end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetItemByID(self.esItemID)
        GameTooltip:Show()
    end, "make reagent tooltip")
    UI.Script(r, "OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "make reagent tooltip")
    return r
end

local function line(parent, label, strong)
    local f = CreateFrame("Frame", nil, parent)
    f:SetHeight(18)
    f.esLabel = UI.Text(f, "body", strong and "text" or "textDim", { text = label })
    f.esLabel:SetPoint("LEFT")
    f.esMoney = UI.Money(f, "number", "text")
    f.esMoney:SetPoint("RIGHT")
    f.esLabel:SetPoint("RIGHT", f.esMoney, "LEFT", -8, 0)
    return f
end

-- "Craft N": the craft call comes first; the checks before it only read.
local function craftClick()
    local st = M.st
    if not st or inCombat() then return end
    if not st.live then
        -- "Open <Profession>": opens it here, inside this click (Takeover.Open).
        -- In Takeover's secure fallback an overlay on top takes the click instead.
        if not (st.mine and st.skill) then return end
        -- While the Auction House is open the first press only asks (Takeover's
        -- two-press confirm, keyed on this button); its line comes back as msg.
        local ok, msg = call(Takeover(), "Open", st.skill, function(text) toast(text) end, V.craftBtn)
        if not ok and type(msg) == "string" and msg ~= "" then toast(msg) end
        return
    end
    if st.running or st.onCd then return end
    local n = st.enchant and 1 or st.n
    if (st.canMake or 0) < n then
        toast("Missing reagents for " .. n .. ".")
        return
    end
    local ok, reason = call(Queue(), "CraftClick", st.id, n)
    if ok == false and type(reason) == "string" and reason ~= "" then toast(reason) end
end

local function layoutBox(maxMiss)
    local box, st = V.box, M.st
    local y = 10
    V.makeLabel:ClearAllPoints()
    V.makeLabel:SetPoint("LEFT", box, "TOPLEFT", 12, -(y + 14))
    V.stepper:ClearAllPoints()
    V.stepper:SetPoint("RIGHT", box, "TOPRIGHT", -12, -(y + 14))
    y = y + 28 + 8
    if st.short then
        V.missHead:ClearAllPoints()
        V.missHead:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        V.missHead:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 16 + 4
        local shown = min(#st.miss, maxMiss)
        for i, mr in ipairs(V.missRows) do
            if i <= shown then
                mr:ClearAllPoints()
                mr:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
                mr:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
                mr:Show()
                y = y + 18 + 2
            else
                mr:Hide()
            end
        end
        local more = #st.miss - shown
        if more > 0 then
            V.missMore:SetText("+" .. more .. " more")
            V.missMore:ClearAllPoints()
            V.missMore:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
            V.missMore:Show()
            y = y + 16
        else
            V.missMore:Hide()
        end
        y = y + 6
        local w = box:GetWidth() or 0
        local half = floor((max(60, w - 24) - 8) / 2)
        V.addShop:ClearAllPoints()
        V.addShop:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        V.addShop:SetWidth(half)
        V.buyBtn:ClearAllPoints()
        V.buyBtn:SetPoint("TOPLEFT", V.addShop, "TOPRIGHT", 8, 0)
        V.buyBtn:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 32
    else
        for _, mr in ipairs(V.missRows) do mr:Hide() end
        V.missMore:Hide()
        V.ready:ClearAllPoints()
        V.ready:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        V.ready:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + floor((V.ready:GetStringHeight() or 14) + 0.5) + 8
        V.craftBtn:ClearAllPoints()
        V.craftBtn:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        V.craftBtn:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 38
    end
    V.missHead:SetShown(st.short)
    V.addShop:SetShown(st.short)
    V.buyBtn:SetShown(st.short)
    V.ready:SetShown(not st.short)
    V.craftBtn:SetShown(not st.short)
    y = y + 10
    box:SetHeight(y)
    return y
end

local function layoutDetail()
    local c, st = V.body, M.st
    if not st then return end
    local H, W = c:GetHeight() or 0, c:GetWidth() or 0
    if H <= 0 or W <= 0 then return end
    local y = PAD + 40 + 12
    V.reagLabel:ClearAllPoints()
    V.reagLabel:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
    y = y + 14 + 4
    local nReag = #st.reag
    local totalsH = 3 * 18 + 2 * 5
    local boxH, fit
    for _, maxMiss in ipairs({ MAX_MISS, 1 }) do
        boxH = layoutBox(maxMiss)
        fit = max(0, floor((H - y - (PAD + boxH + 10) - totalsH - 10) / REAG_H))
        if fit >= min(nReag, 3) then break end
    end
    V.box:ClearAllPoints()
    V.box:SetPoint("BOTTOMLEFT", c, "BOTTOMLEFT", PAD, PAD)
    V.box:SetPoint("BOTTOMRIGHT", c, "BOTTOMRIGHT", -PAD, PAD)

    local shown = min(nReag, MAX_REAG, fit)
    local moreSlot = shown < nReag and shown > 0
    for i, rr in ipairs(V.reagRows) do
        if i <= shown then
            rr:ClearAllPoints()
            rr:SetPoint("TOPLEFT", V.reagBox, "TOPLEFT", 0, -(i - 1) * REAG_H)
            rr:SetPoint("TOPRIGHT", V.reagBox, "TOPRIGHT", 0, -(i - 1) * REAG_H)
            local isMore = moreSlot and i == shown
            rr.esName:SetShown(not isMore)
            rr.esSrc:SetShown(not isMore)
            rr.esCost:SetShown(not isMore)
            rr.esMore:SetShown(isMore)
            if isMore then
                rr.esItemID = nil
                rr.esMore:SetText("+" .. (nReag - shown + 1) .. " more reagents")
            else
                local g = st.reag[i]
                rr.esItemID = g.itemID
                rr.esName:SetText((g.qty or "?") .. TIMES .. itemName(g.itemID))
                if g.src then
                    rr.esPill:SetPill(g.src, SOURCE_PILL[g.src] or "neutral")
                    rr.esPill:Show()
                elseif g.unpriced then
                    rr.esPill:SetPill("No price", "bad")
                    rr.esPill:Show()
                else
                    rr.esPill:Hide()
                end
                rr.esCost:SetMoney(g.cost)
            end
            rr:Show()
        else
            rr.esItemID = nil
            rr:Hide()
        end
    end
    V.reagBox:ClearAllPoints()
    V.reagBox:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
    V.reagBox:SetPoint("TOPRIGHT", c, "TOPRIGHT", -PAD, -y)
    V.reagBox:SetHeight(max(1, shown * REAG_H))
    y = y + shown * REAG_H + 10
    V.totals:ClearAllPoints()
    V.totals:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
    V.totals:SetPoint("TOPRIGHT", c, "TOPRIGHT", -PAD, -y)
    V.totals:SetHeight(totalsH)
end

local function refreshDetail()
    if not V then return end
    local char, skill = viewChar(), viewProf()
    local id = M.selID
    local row = id and char and call(Recipes(), "Recipe", char, id) or nil
    if type(row) ~= "table" then
        M.st = nil
        V.body:Hide()
        V.empty:Show()
        setOpenOverlay(nil)
        return
    end
    V.empty:Hide()
    V.body:Show()
    local n = M.n or 1
    local mine = isMe(char)
    local live = isLive(char, skill)
    local combat = inCombat()
    local info = call(Cost(), "Recipe", char, id, n)
    if type(info) ~= "table" then info = nil end
    local pname = profName(char, skill)
    local enchant = (row.enchant or (info and info.enchant)) and true or false
    local cdLeft = call(Recipes(), "CooldownLeft", row)
    if type(cdLeft) ~= "number" then cdLeft = nil end
    local onCd = cdLeft ~= nil and cdLeft > 0
    local running = type(call(Queue(), "CurrentRun")) == "table"
    local st = {
        id = id, char = char, skill = skill, n = n, mine = mine, live = live, enchant = enchant,
        name = row.name or ("Recipe " .. tostring(id)), prof = pname, onCd = onCd, cdLeft = cdLeft,
        canMake = (info and num(info.canMake)) or 0, running = running,
    }
    M.st = st

    V.icon:SetItem(row.icon, itemQuality(row.out))
    V.name:SetText(st.name)
    V.sub:SetText(pname .. MIDDOT .. yieldText(row))

    -- What it takes
    local reag = {}
    if info and type(info.reagents) == "table" then
        for _, g in ipairs(info.reagents) do
            local unit, qty = num(g.unit), num(g.qty)
            local have, need = num(g.have), num(g.need)
            local src
            if g.source then
                src = call(Cost(), "SourceLabel", g.source, (have and need and have >= need) and true or false)
            end
            reag[#reag + 1] = { itemID = g.itemID, qty = qty, src = type(src) == "string" and src or nil,
                                unpriced = unit == nil, cost = (unit and qty) and unit * qty or num(g.total) }
        end
    elseif type(row.reagents) == "table" then
        for _, g in ipairs(row.reagents) do
            reag[#reag + 1] = { itemID = type(g.ids) == "table" and g.ids[1] or nil, qty = num(g.qty), unpriced = true }
        end
    end
    st.reag = reag

    -- Sells for, cut, profit
    if enchant then
        moneyText(V.sellLine.esMoney, "no auction price")
        UI.SetTextStyle(V.sellLine.esMoney, nil, "textDim")
        moneyText(V.cutLine.esMoney, "-")
    else
        local sell, cut = info and num(info.sell), info and num(info.cut)
        if sell then
            V.sellLine.esMoney:SetMoney(sell)
            UI.SetTextStyle(V.sellLine.esMoney, nil, "text")
        else
            moneyText(V.sellLine.esMoney, "no price yet")
            UI.SetTextStyle(V.sellLine.esMoney, nil, "textDim")
        end
        if cut then
            V.cutLine.esMoney:SetMoney(-cut)
        else
            moneyText(V.cutLine.esMoney, "-")
        end
    end
    local measured = Data.Get("ahCutMeasured") and true or false
    V.cutLine.esLabel:SetText(measured and "Auction house cut"
        or ("Auction house cut (" .. cutPct() .. "%, estimated)"))
    local profit = info and num(info.profit)
    if profit then
        V.profitLine.esMoney:SetMoney(profit, { sign = true })
        UI.SetTextStyle(V.profitLine.esMoney, nil, profit > 0 and "good" or (profit < 0 and "bad" or "text"))
    else
        moneyText(V.profitLine.esMoney, enchant and "tips only" or "-")
        UI.SetTextStyle(V.profitLine.esMoney, nil, "textDim")
    end

    -- Make box
    V.stepper:SetValue(n)
    local miss = call(Cost(), "Missing", char, id, n)
    local mrows = (type(miss) == "table" and type(miss.rows) == "table") and miss.rows or {}
    st.short = #mrows > 0
    st.miss = mrows
    if st.short then
        V.missHead:SetText("Missing for " .. n .. ":")
        for i, mr in ipairs(V.missRows) do
            local m = mrows[i]
            if m then
                mr.esName:SetText((num(m.missing) or "?") .. TIMES .. itemName(m.itemID))
                mr.esCost:SetMoney(num(m.cost))
            end
        end
        V.addShop:SetEnabled(Shopping() ~= nil and type(Shopping().AddMissing) == "function")
        V.buyBtn:SetEnabled(Shopping() ~= nil)
    else
        if onCd then
            V.ready:SetText("On cooldown" .. MIDDOT .. "ready in " .. leftText(cdLeft) .. ".")
            UI.SetTextStyle(V.ready, nil, "warn")
        elseif live and st.canMake < ((enchant and 1) or n) then
            -- Cost counts banks and alts; Craft only uses what is in the bags.
            V.ready:SetText("Some are in your bank or on another character. Move them to your bags to craft.")
            UI.SetTextStyle(V.ready, nil, "warn")
        else
            V.ready:SetText("You have everything for " .. n .. ".")
            UI.SetTextStyle(V.ready, nil, "good")
        end
    end

    st.wantOpen = nil
    if live then
        local k = enchant and 1 or n
        V.craftBtn:SetLabel("Craft " .. k)
        V.craftBtn:SetKind((st.canMake >= k and not running and not onCd) and "primary" or "normal")
        V.craftBtn:SetEnabled(not combat and not running and not onCd)
    elseif mine then
        local can = call(Takeover(), "CanOpen", skill) and true or false
        st.canOpen = can
        V.craftBtn:SetLabel("Open " .. pname)
        -- Armed (Auction House open, pressed once): the warning look.
        V.craftBtn:SetKind(call(Takeover(), "IsArmed", V.craftBtn, skill) and "danger" or "primary")
        V.craftBtn:SetEnabled(can and not combat)
        st.wantOpen = (can and not combat) and skill or nil
    else
        V.craftBtn:SetLabel("Log in to craft")
        V.craftBtn:SetKind("normal")
        V.craftBtn:Disable()
    end

    layoutDetail()
    setOpenOverlay(st.wantOpen)
end
Make.RefreshDetail = refreshDetail

local function craftTip()
    local st = M.st
    if not st then return nil end
    if inCombat() then return "After combat" end
    if st.live then
        if st.running then return "Crafting" end
        if st.onCd then return "On cooldown", "Ready in " .. leftText(st.cdLeft or 0) .. "." end
        if st.enchant then return "Craft 1", "The game asks which item to put it on." end
        return "Craft " .. st.n, "One press crafts them. Moving or Escape stops it."
    end
    if not st.mine then
        local alt = charName(st.char)
        return "Log in to craft", format("Craft it on %s. You can still buy the reagents here.", alt)
    end
    if not st.canOpen then return "Open " .. st.prof, "This character can't open it from here." end
    if call(Takeover(), "IsArmed", V.craftBtn, st.skill) then
        return "Open " .. st.prof, call(Takeover(), "ConfirmText", st.skill)
    end
    if ahOpen() then
        return "Open " .. st.prof, "This closes the auction house. Press twice to open " .. st.prof .. "."
    end
    return "Open " .. st.prof, "Counts are estimates until " .. st.prof .. " is open."
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------

local function refreshTop()
    local char, skill = viewChar(), viewProf()
    -- Profession segment: the crafter's crafting professions.
    local items = {}
    local list = call(Recipes(), "Professions", char)
    local cur
    if type(list) == "table" then
        for _, p in ipairs(list) do
            if p.craftUI ~= false then   -- nil (unknown) counts as crafting, as in Recipes.lua
                local sk = num(p.skill)
                items[#items + 1] = { value = p.skillLineID,
                    label = (p.name or "?") .. (sk and ("  " .. Theme.Wrap(tostring(sk), "textDim")) or "") }
                if p.skillLineID == skill then cur = p end
            end
        end
    end
    V.profSeg:SetItems(items)
    V.profSeg:SetValue(skill)
    V.profSeg:SetShown(#items > 0)
    local note
    if skill and isLive(char, skill) then
        note = profName(char, skill) .. " is open"
    elseif cur then
        local ago = agoText(cur.scannedAt)
        note = ago and ("Recipes saved " .. ago) or ((cur.name or "Its") .. " recipes aren't saved yet")
    elseif #items == 0 then
        note = "No crafting professions saved for " .. charName(char) .. " yet"
    end
    V.savedNote:SetText(note or "")
    for key, chip in pairs(V.chips) do chip:SetOn(makeFilters()[key] and true or false) end
end

local refreshTable -- defined below

-- The profession the read button may read again once all are read: the
-- one on show, if it is this character's.
local function readPrefer()
    local char = viewChar()
    if isMe(char) then return viewProf() end
    return nil
end

-- "Read my professions" (Takeover's quiet read, one profession per press)
-- from the empty list. The open runs inside this click.
local function readClick()
    if inCombat() then
        toast("After combat")
        return
    end
    local ok, msg = call(Takeover(), "ReadProfessions", "button", readPrefer())
    if type(msg) == "string" and msg ~= "" then toast(msg) end
    refreshTable()
end

local function readTipBody()
    local body = call(Takeover(), "ReadTipText", readPrefer())
    if type(body) == "string" then return body end
    return "Opens one of your crafting professions out of sight for a moment and saves its recipes."
end

-- The empty list's button, made on first need, under the empty text.
local function readButton()
    if V.readBtn then return V.readBtn end
    local b = UI.Button(V.list, "Read my professions", function() readClick() end,
        { height = 32, kind = "primary", tooltip = "Read my professions", tooltipBody = readTipBody })
    b:SetPoint("TOP", V.list.esEmptyText, "BOTTOM", 0, -14)
    b:SetFrameLevel(V.list:GetFrameLevel() + 20)
    b:Hide()
    V.readBtn = b
    return b
end

-- Title, text, whether the read button shows and whether it is busy.
local function noRecipesState(char)
    if not isMe(char) then
        return "No saved recipes", format("Log in to %s once to save their recipes.", charName(char)), false
    end
    if call(Takeover(), "HasCraftingProfession") == false then
        return "No crafting professions", "This character has no crafting profession yet.", false
    end
    local status = call(Takeover(), "ReadStatusText")
    if type(status) == "string" then return "No saved recipes", status, true, true end
    if ahOpen() then
        return "No saved recipes",
            "On this screen a profession can't open next to the auction house. Close the auction house, then press Read my professions.", true
    end
    return "No saved recipes",
        "Coffers reads one profession out of sight each time you open Crafting. Press Read my professions to read it now.", true
end

function refreshTable()
    local char, skill = viewChar(), viewProf()
    local rows, all, loading = buildRows()
    local showRead, busy = false, false
    if loading then
        V.list:SetEmpty("Loading recipes\226\128\166", "Working out the costs for this profession.")
    elseif #all == 0 then
        local title, text
        title, text, showRead, busy = noRecipesState(char)
        V.list:SetEmpty(title, text)
    else
        V.list:SetEmpty("", "No recipes match these filters.")
    end
    if showRead or V.readBtn then
        local b = readButton()
        local label, enabled, wish = call(Takeover(), "ReadButtonInfo", readPrefer())
        b:SetLabel(type(label) == "string" and label or "Read my professions")
        b:SetShown(showRead and #rows == 0)
        local en = not busy and not inCombat() and enabled ~= false
        b:SetEnabled(en)
        -- Once the game blocks the direct open: a secure "Read <profession>"
        -- overlay (out of combat only; Takeover keeps the wish through combat).
        if not inCombat() then
            local want = (showRead and #rows == 0 and en) and wish or nil
            if want then
                call(Takeover(), "AttachRead", b, want)
            elseif b.esReadWish then
                call(Takeover(), "DetachOpen", b)
                b:SetEnabled(en)   -- DetachOpen may restore a pre-combat state
            end
            b.esReadWish = want
        end
    end
    local key = tostring(char) .. "|" .. tostring(skill)
    local sel = M.selID
    if key ~= M.viewKey then sel = nil end
    if sel then
        local row, rskill = call(Recipes(), "Recipe", char, sel)
        if not row or (rskill ~= nil and rskill ~= skill) then sel = nil end
    end
    if not sel then sel = rows[1] and rows[1].id or (all[1] and all[1].recipeID) or nil end
    if sel ~= M.selID then
        M.n = 1
        V.stepper:SetValue(1)
    end
    M.selID = sel
    V.list:SetItems(rows)
    V.list:SetSelected(sel and { id = sel } or nil)
    if key ~= M.viewKey then
        M.viewKey = key
        V.list:ScrollToIndex(1)
    end
end

function Make.Refresh()
    if not V then return end
    if not V.root:IsVisible() then
        M.dirty = true
        return
    end
    M.dirty = false
    M.refreshedAt = GetTime()
    refreshTop()
    refreshTable()
    refreshDetail()
end

local function refreshSoon()
    ns.Debounce("craft make", 0.05, Make.Refresh, "craft make")
end

---------------------------------------------------------------------------
-- Build
---------------------------------------------------------------------------

local function build(parent, page)
    V = { root = parent }
    Make.root = parent
    local t = Theme.Get()

    -- Row 1: profession segment, saved note.
    V.profSeg = UI.Segmented(parent, {}, function(value)
        call(Craft, "SetView", nil, value)
    end, {})
    V.profSeg:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    V.savedNote = UI.Text(parent, "small", "textDim", { justify = "RIGHT" })
    V.savedNote:SetPoint("RIGHT", parent, "TOPRIGHT", 0, -(t.controlHeight / 2))
    V.savedNote:SetPoint("LEFT", V.profSeg, "RIGHT", 12, 0)

    -- Row 2: chips and the pricing line.
    local CHIPS = {
        { key = "profit", label = "Profitable only", tip = "Only recipes that sell for more than they cost." },
        { key = "now", label = "I can craft now", tip = "Only recipes the crafter has every reagent for." },
        { key = "busy", label = "Sells at least 10 a day", tip = "Only items that sell about 10 or more a day." },
    }
    V.chips = {}
    local prev
    local chipY = -(t.controlHeight + 12)
    for _, def in ipairs(CHIPS) do
        local key = def.key
        local chip = UI.Chip(parent, def.label, function(_, on)
            Data.Set("craft.make." .. key, on and true or false)
        end, { on = makeFilters()[key] and true or false, tooltip = def.label, tooltipBody = def.tip })
        if prev then
            chip:SetPoint("LEFT", prev, "RIGHT", 8, 0)
        else
            chip:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, chipY)
        end
        V.chips[key] = chip
        prev = chip
    end
    V.priceNote = UI.Text(parent, "small", "textDim", { justify = "RIGHT",
        text = "Reagents priced at the cheapest of: auction house, vendor, or crafting it yourself" })
    V.priceNote:SetPoint("LEFT", prev, "RIGHT", 12, 0)
    V.priceNote:SetPoint("RIGHT", parent, "TOPRIGHT", 0, chipY - t.controlHeight / 2)
    local top = t.controlHeight + 12 + t.controlHeight + 14

    -- Detail card (right)
    local d = UI.Panel(parent, { bg = "panel", border = "line" })
    d:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, -top)
    d:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    d:SetWidth(DETAIL_W)
    V.detail = d
    V.empty = UI.Empty(d, "Nothing selected", "Pick a recipe on the left to see what it takes.")
    V.empty:SetPoint("CENTER")
    local c = CreateFrame("Frame", nil, d)
    c:SetAllPoints(d)
    V.body = c
    V.icon = UI.ItemIcon(c, 40)
    V.icon:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -PAD)
    V.name = UI.Text(c, "body", "text")
    V.name:SetPoint("BOTTOMLEFT", V.icon, "RIGHT", 10, 1)
    V.name:SetPoint("BOTTOMRIGHT", c, "TOPRIGHT", -PAD, -(PAD + 20) + 1)
    V.sub = UI.Text(c, "small", "textDim")
    V.sub:SetPoint("TOPLEFT", V.icon, "RIGHT", 10, -2)
    V.sub:SetPoint("TOPRIGHT", c, "TOPRIGHT", -PAD, -(PAD + 20) - 2)
    V.reagLabel = UI.Label(c, "What it takes")
    V.reagBox = CreateFrame("Frame", nil, c)
    V.reagBox:SetClipsChildren(true)
    V.reagRows = {}
    for i = 1, MAX_REAG do V.reagRows[i] = makeReagRow(V.reagBox) end
    V.totals = CreateFrame("Frame", nil, c)
    V.sellLine = line(V.totals, "Sells for (usual price)")
    V.sellLine:SetPoint("TOPLEFT", V.totals, "TOPLEFT", 0, 0)
    V.sellLine:SetPoint("TOPRIGHT", V.totals, "TOPRIGHT", 0, 0)
    V.cutLine = line(V.totals, "Auction house cut")
    V.cutLine:SetPoint("TOPLEFT", V.sellLine, "BOTTOMLEFT", 0, -5)
    V.cutLine:SetPoint("TOPRIGHT", V.sellLine, "BOTTOMRIGHT", 0, -5)
    UI.SetTextStyle(V.cutLine.esMoney, nil, "bad")
    V.profitLine = line(V.totals, "Profit each", true)
    V.profitLine:SetPoint("TOPLEFT", V.cutLine, "BOTTOMLEFT", 0, -5)
    V.profitLine:SetPoint("TOPRIGHT", V.cutLine, "BOTTOMRIGHT", 0, -5)

    local box = UI.Panel(c, { bg = "raised", border = false, role = "card" })
    V.box = box
    V.makeLabel = UI.Text(box, "body", "text", { text = "Make" })
    V.stepper = UI.Stepper(box, { min = 1, max = MAKE_MAX, value = 1, onChange = function(n)
        M.n = n
        refreshDetail()
    end })
    V.missHead = UI.Text(box, "small", "warn")
    V.missRows = {}
    for i = 1, MAX_MISS do
        local mr = CreateFrame("Frame", nil, box)
        mr:SetHeight(18)
        mr.esName = UI.Text(mr, "body", "text")
        mr.esCost = UI.Money(mr, "number", "text")
        mr.esCost:SetPoint("RIGHT")
        mr.esName:SetPoint("LEFT")
        mr.esName:SetPoint("RIGHT", mr.esCost, "LEFT", -8, 0)
        mr:Hide()
        V.missRows[i] = mr
    end
    V.missMore = UI.Text(box, "small", "textDim")
    V.addShop = UI.Button(box, "Add to shopping list", function()
        local st = M.st
        if not st then return end
        local sh = Shopping()
        if not (sh and type(sh.AddMissing) == "function") then return end
        sh.AddMissing(st.char, st.id, st.n)
        toast("Added to the shopping list")
    end, { width = 140, tooltip = "Add to shopping list",
           tooltipBody = "Puts the missing reagents on your shopping list for the auction house." })
    V.buyBtn = UI.Button(box, "Buy missing", function()
        -- Same as the Recipes page: the missing reagents go on the list
        -- (merged), then the list opens.
        local st, sh = M.st, Shopping()
        if not sh then return end
        if st and type(sh.BuyMissing) == "function" then
            sh.BuyMissing(st.char, st.id, st.n)
        else
            call(sh, "ShopAtAH")
        end
    end, { width = 140, kind = "primary", tooltip = "Buy missing",
          tooltipBody = "Puts this recipe's missing reagents on your shopping list and opens it on the auction house. Each buy is one press." })
    V.ready = UI.Text(box, "small", "good", { wrap = true, justifyV = "TOP" })
    V.craftBtn = UI.Button(box, "Craft 1", function() craftClick() end, { height = 38, width = 200, kind = "primary" })
    UI.AttachTooltip(V.craftBtn, function() return (craftTip()) end, function() return select(2, craftTip()) end)
    c:HookScript("OnSizeChanged", ns.Guard(function() layoutDetail() end, "make detail size"))

    -- Table card (left)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -top)
    card:SetPoint("TOPRIGHT", d, "TOPLEFT", -COL_GAP, 0)
    card:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 0)
    V.card = card
    local header = UI.HeaderRow(card, COLS, function(key, asc)
        M.sortKey, M.sortAsc = key, asc
        refreshTable()
    end, COL_OPTS)
    header:SetPoint("TOPLEFT", card, "TOPLEFT", 1, -1)
    header:SetPoint("TOPRIGHT", card, "TOPRIGHT", -1, -1)
    V.header = header
    V.list = UI.ScrollList(card, {
        rowHeight = 44,
        selectable = true,
        keyOf = function(r) return r.id end,
        emptyTitle = "", emptyText = "",
        createRow = createRow,
        updateRow = updateRow,
        onClick = function(r)
            if M.selID ~= r.id then
                M.selID = r.id
                M.n = 1
                V.stepper:SetValue(1)
            end
            refreshDetail()
        end,
        onEnter = function(r, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            if r.priced and r.row.out then
                GameTooltip:SetItemByID(r.row.out)
            elseif not r.priced then
                GameTooltip:SetText(r.name, Theme.Color("text"))
                local cr, cg, cb = Theme.Color("textDim")
                GameTooltip:AddLine(unpricedReason(r), cr, cg, cb, true)
            else
                GameTooltip:Hide()
                return
            end
            GameTooltip:Show()
        end,
        onLeave = function(r, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    V.list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    local list = V.list
    local function placeListBottom()
        local r = UI.GetRadius(card)
        local pad = 1
        if r > 4 then pad = math.ceil(r - math.sqrt(r * r - (r - 4) * (r - 4))) end
        list:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -1, pad)
    end
    placeListBottom()
    ns.Listen("ThemeChanged", placeListBottom, "make list pad")

    -- The detail card is 330 wide and narrows to 300 in a small window.
    local function layoutPanes()
        local pw = parent:GetWidth() or 0
        if pw <= 0 then return end
        local dw = max(DETAIL_MIN_W, min(DETAIL_W, floor(pw * 0.4)))
        if dw ~= V.detailW then
            V.detailW = dw
            d:SetWidth(dw)
        end
    end
    parent:HookScript("OnSizeChanged", ns.Guard(layoutPanes, "make panes size"))
    parent:HookScript("OnShow", ns.Guard(function() if M.dirty then Make.Refresh() end end, "make show"))
    layoutPanes()
end

local function onShow()
    if viewProf() == nil then call(Craft, "SetView", viewChar(), nil) end
    call(Window, "SetStatus", "makeNote", "Profit uses the usual price and a " .. cutPct() .. "% cut", nil, 14)
    if M.refreshedAt ~= GetTime() then Make.Refresh() end
end

local function onHide()
    call(Window, "SetStatus", "makeNote", nil)
end

Make.page = Window.RegisterPage("make", {
    title = "What to make",
    order = 10,
    navGroup = "craft",
    build = build,
    onShow = onShow,
    onHide = onHide,
})

---------------------------------------------------------------------------
-- "Crafter" sidebar card (What to make only; Window's def.pages)
---------------------------------------------------------------------------

local crafter

local function layoutCrafter()
    if not crafter then return end
    local y = 9 + floor((crafter.esLabel:GetStringHeight() or 11) + 0.5) + 8
    crafter.esDrop:ClearAllPoints()
    crafter.esDrop:SetPoint("TOPLEFT", crafter, "TOPLEFT", 8, -y)
    crafter.esDrop:SetPoint("TOPRIGHT", crafter, "TOPRIGHT", -8, -y)
    y = y + crafter.esDrop:GetHeight() + 8
    -- The note wraps: it is measured at the card's own width (the nav's,
    -- less its insets, before the card has one), so the card grows to fit.
    crafter.esNote:ClearAllPoints()
    crafter.esNote:SetPoint("TOPLEFT", crafter, "TOPLEFT", 10, -y)
    local w = crafter:GetWidth() or 0
    if w <= 0 then w = ((crafter:GetParent() and crafter:GetParent():GetWidth()) or 0) - 16 end
    local nh = 30
    if w > 20 then nh = UI.FitTextHeight(crafter.esNote, w - 20) end
    local h = floor(y + nh + 10 + 0.5)
    if math.abs((crafter:GetHeight() or 0) - h) >= 1 then crafter:SetHeight(h) end
end

local function refreshCrafter()
    if not crafter then return end
    local list = call(Recipes(), "Characters")
    if type(list) ~= "table" then list = {} end
    local cur = viewChar()
    local items, curClass = {}, nil
    for _, c in ipairs(list) do
        local you = c.isMe or isMe(c.charKey)
        items[#items + 1] = { value = c.charKey, label = (c.name or c.charKey or "?") .. (you and "  (you)" or "") }
        if c.charKey == cur then curClass = c.class end
    end
    if #items == 0 and cur then
        items[1] = { value = cur, label = charName(cur) }
        local who = Data.Me()
        curClass = who and who.classFile
    end
    crafter.esDrop:SetItems(items)
    crafter.esDrop:SetValue(cur)
    local col = classColor(curClass)
    crafter.esDot.esColor = col
    crafter.esDot:SetVertexColor(Theme.Color(col))
    layoutCrafter()
end

if Window.RegisterSidebar then
    Window.RegisterSidebar("crafter", { order = 40, pages = { make = true }, build = function(parent)
        local card = UI.Panel(parent, { bg = "panel", border = "line" })
        card.esLabel = UI.Label(card, "Crafter")
        card.esLabel:SetPoint("TOPLEFT", card, "TOPLEFT", 10, -9)
        card.esDrop = UI.Dropdown(card, {}, function(value)
            call(Craft, "SetView", value, nil)
        end, { width = 150 })
        -- A class-colour dot before the name.
        card.esDot = UI.Dot(card.esDrop, 7, "highlight", "OVERLAY")
        card.esDot:SetPoint("LEFT", card.esDrop, "LEFT", 10, 0)
        card.esDrop.esText:ClearAllPoints()
        card.esDrop.esText:SetPoint("LEFT", card.esDrop, "LEFT", 23, 0)
        card.esDrop.esText:SetPoint("RIGHT", card.esDrop, "RIGHT", -24, 0)
        card.esNote = UI.Text(card, "small", "textDim", { wrap = true, justifyV = "TOP",
            text = "Counts reagents on all your characters and banks" })
        card:SetHeight(90)
        card:HookScript("OnSizeChanged", ns.Guard(layoutCrafter, "crafter size"))
        card:HookScript("OnShow", ns.Guard(layoutCrafter, "crafter show"))
        crafter = card
        refreshCrafter()
        return card
    end })
end

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

local function everything()
    refreshSoon()
    refreshCrafter()
end

-- Built tables go out of date (listened first, before the refreshes below).
ns.Listen("RecipesUpdated", invalidateBuilt, "make built recipes")
ns.Listen("PricesUpdated", invalidateBuilt, "make built prices")
ns.Listen("CraftCostsChanged", invalidateBuilt, "make built costs")
ns.Listen("ProfessionOpened", invalidateBuilt, "make built prof opened")
ns.Listen("ProfessionClosed", invalidateBuilt, "make built prof closed")

ns.Listen("CraftViewChanged", everything, "make view changed")
ns.Listen("RecipesUpdated", everything, "make recipes updated")
ns.Listen("ProfessionOpened", refreshSoon, "make prof opened")
ns.Listen("ProfessionClosed", refreshSoon, "make prof closed")
ns.Listen("CraftCostsChanged", refreshSoon, "make costs")
-- The quiet read's progress shows in the empty list and, as a read
-- starts, a toast on this page.
local readToasted = 0
ns.Listen("ProfessionReadChanged", function(rs)
    refreshSoon()
    if type(rs) == "table" and rs.active and rs.serial and rs.serial ~= readToasted then
        readToasted = rs.serial
        local text = call(Takeover(), "ReadStatusText")
        if type(text) == "string" and Make.page and Make.page.esVisible then toast(text) end
    end
end, "make read progress")
ns.Listen("PlayerReady", function() refreshCrafter() end, "crafter ready")
-- Fonts follow the look: re-measure the crafter note after a repaint.
ns.Listen("ThemeChanged", function() layoutCrafter() end, "crafter theme")
ns.Listen("SetupDone", function() refreshCrafter() end, "crafter setup")
ns.Listen("SettingsChanged", function(path)
    if type(path) ~= "string" then return end
    if string.find(path, "^craft%.make") then
        refreshSoon()
    elseif path == "ahCutPct" or path == "ahCutMeasured" then
        refreshSoon()
        if Make.page and Make.page.esVisible then
            call(Window, "SetStatus", "makeNote", "Profit uses the usual price and a " .. cutPct() .. "% cut", nil, 14)
        end
    end
end, "make settings")

local function detailOnly()
    if V and V.root:IsVisible() then refreshDetail() else M.dirty = true end
end
ns.Listen("CraftStarted", detailOnly, "make craft started")
ns.Listen("CraftStopped", detailOnly, "make craft stopped")
-- The two-press "Open <Profession>" confirm (Auction House open): the armed
-- button's look and, if the mouse is on it, its tooltip.
ns.Listen("ProfessionOpenConfirm", function()
    detailOnly()
    local b = V and V.craftBtn
    if b and b:IsVisible() and GameTooltip:GetOwner() == b then ExecuteFrameScript(b, "OnEnter") end
end, "make open confirm")
-- The read button's words and the Open tooltip follow the Auction House.
ns.Listen("AHOpened", refreshSoon, "make ah opened")
ns.Listen("AHClosed", refreshSoon, "make ah closed")
ns.On("PLAYER_REGEN_DISABLED", function() combatFlag = true; detailOnly() end, "make combat")
ns.On("PLAYER_REGEN_ENABLED", function() combatFlag = false; detailOnly() end, "make combat end")

-- Probe lines (RecipesPage's "craftui" section calls this).
function Make.Probe(add)
    add("what to make: built %s, rows %s of %s, selected %s, sort %s, open overlay %s",
        tostring(V ~= nil), tostring(#M.rows), tostring(M.total), tostring(M.selID), tostring(M.sortKey or "score"),
        tostring(V and V.craftBtn.esOpenFor))
    local f = makeFilters()
    add("what to make chips: profit %s, now %s, busy %s", tostring(f.profit), tostring(f.now), tostring(f.busy))
    add("crafter card: %s", tostring(crafter ~= nil))
end
