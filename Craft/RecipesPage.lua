-- EmberSoul Coffers: the Recipes page and the Crafting nav group (GPL-3.0, see Core.lua).
--
-- The "craft" nav group ("Crafting": What to make | Recipes) and its
-- "recipes" page (mockup Professions.dc.html):
--   * profession tabs with skill bars for the viewed character (gathering
--     professions dimmed), and the "use the game's own window" swap button,
--   * a recipe list card: search, the Can make / Skill-ups / Profitable /
--     Favourites chips (saved in settings.craft.filters), category rows,
--     difficulty dots in the game's own colours, favourites, cooldowns,
--     "~" for estimated counts,
--   * a detail card: reagents (have / need), cost, sale after the AH cut,
--     profit, "Put it on" for enchants, the Make stepper (no upper limit),
--     the missing-reagents box (bags, banks and alts), Add to queue, and
--     Create all / Create N while the profession is open, else the
--     "Open <Profession>" button (Takeover.Open; an alt's recipes are read-only),
--   * an empty list offers "Read my professions" (Takeover's quiet read),
--   * the queue card (Craft/Queue.lua builds it) under the list,
--   * the "Recipes of" sidebar card, the group note and status segments.
--
-- The list + detail pair is a "recipe view" (Pages.BuildRecipeView) so the
-- compact profession window (Craft/ProfessionWindow.lua) can show the same
-- thing. Every view shows the shared character / profession
-- (ns.Craft.ViewChar / ViewProf, set with ns.Craft.SetView).
--
-- Crafting: Create all / Create N call ns.Craft.Queue.CraftClick directly
-- inside their own OnClick, first thing, one call per press. Nothing here
-- crafts from a timer or an event, and nothing is crafted in combat.
--
-- Other modules (Recipes, Cost, Queue, Takeover, Shopping) are looked up at
-- call time: any of them may be missing, and the page then shows less.

local ADDON, ns = ...
local UI, Theme, Data, Window = ns.UI, ns.Theme, ns.Data, ns.Window

ns.Craft.Pages = ns.Craft.Pages or {}
local Pages = ns.Craft.Pages
local Craft = ns.Craft

local floor, max, min = math.floor, math.max, math.min
local format = string.format

local PAD = 14                      -- detail card padding
local DETAIL_W, DETAIL_MIN_W = 340, 300
local COL_GAP = 14                  -- list | detail gap
local TAB_H = 50                    -- profession tabs
local TAB_GAP = 8
local REAG_H = 31                   -- a reagent row in the detail card
local MAX_REAG = 8                  -- reagent row frames made once
local MAX_MISS = 3                  -- missing rows shown in the Make box
local MAKE_MAX = 9999               -- the Make stepper has no real upper limit
local TOAST_TIME = 2.6
local MIDDOT = " \194\183 "
local TIMES = " \195\151 "
local EMDASH = "\226\128\148"
local ELLIPSIS = "\226\128\166"
-- Enum.TradeskillRelativeDifficulty (TradeSkillUITypesDocumentation.lua:84-95).
local TRIVIAL = (Enum and Enum.TradeskillRelativeDifficulty and Enum.TradeskillRelativeDifficulty.Trivial) or 3
-- Blizzard's own favourite stars (Blizzard_ProfessionsRecipeSchematicForm.xml
-- and the AH use them), referenced at runtime.
local FAV_ON, FAV_OFF = "auctionhouse-icon-favorite", "auctionhouse-icon-favorite-off"

-- The swap glyph (two arrows) for "Use the game's own profession window".
if UI.GLYPHS and not UI.GLYPHS.swap then
    UI.GLYPHS.swap = {
        { -0.5, 0.2, 0.5, 0.2 }, { 0.5, 0.2, 0.26, 0.42 },
        { 0.5, -0.2, -0.5, -0.2 }, { -0.5, -0.2, -0.26, -0.42 },
    }
end

---------------------------------------------------------------------------
-- Small helpers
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

local function num(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return tonumber(v)
end

-- Item name (asks the client to load it when it isn't cached yet).
local function itemName(itemID)
    if not itemID then return "?" end
    local name = C_Item.GetItemNameByID(itemID)
    if type(name) ~= "string" or ns.IsSecret(name) or name == "" then
        if C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, itemID) end
        return "Item " .. tostring(itemID)
    end
    return name
end
Pages.ItemName = itemName

local function itemQuality(itemID)
    if not itemID then return nil end
    local q = C_Item.GetItemQualityByID(itemID)
    if q == nil or ns.IsSecret(q) then return nil end
    return q
end

-- "today", "1 day ago", "3 days ago"
local function agoText(t)
    t = num(t)
    if not t then return nil end
    local days = floor(max(0, time() - t) / 86400)
    if days <= 0 then return "today" end
    if days == 1 then return "1 day ago" end
    return days .. " days ago"
end
Pages.AgoText = agoText

-- "2 days", "47 h 59 min", "12 min"
local function leftText(sec)
    sec = max(0, floor(num(sec) or 0))
    if sec >= 2 * 86400 then return floor(sec / 86400) .. " days" end
    if sec >= 3600 then
        return floor(sec / 3600) .. " h " .. floor((sec % 3600) / 60) .. " min"
    end
    return max(1, floor(sec / 60 + 0.5)) .. " min"
end
Pages.LeftText = leftText

local function classColor(classFile)
    if type(classFile) == "string" and C_ClassColor and C_ClassColor.GetClassColor then
        local ok, c = pcall(C_ClassColor.GetClassColor, classFile)
        if ok and type(c) == "table" and c.r then return { r = c.r, g = c.g, b = c.b, a = 1 } end
    end
    return "highlight"
end
Pages.ClassColor = classColor

-- The game's difficulty colour (Recipes.DifficultyColor), or textDim.
local function diffColor(d)
    local r, g, b = call(Recipes(), "DifficultyColor", d)
    if type(r) == "number" and type(g) == "number" and type(b) == "number" then
        return { r = r, g = g, b = b, a = 1 }
    end
    return "textDim"
end
Pages.DiffColor = diffColor

local function profInfo(charKey, skill)
    if not (charKey and skill) then return nil end
    local list = call(Recipes(), "Professions", charKey)
    if type(list) ~= "table" then return nil end
    for _, p in ipairs(list) do
        if p.skillLineID == skill then return p end
    end
end

local function profName(charKey, skill)
    local p = profInfo(charKey, skill)
    return (p and p.name) or call(Recipes(), "ProfessionName", skill) or "the profession"
end
Pages.ProfName = profName

local function charName(charKey)
    local list = call(Recipes(), "Characters")
    if type(list) == "table" then
        for _, c in ipairs(list) do
            if c.charKey == charKey then return c.name or charKey, c.class end
        end
    end
    if type(charKey) ~= "string" then return "?" end
    return string.match(charKey, "^([^%-]+)") or charKey
end
Pages.CharName = charName

local function plainMoney(copper)
    return UI.FormatMoney(copper, { style = "plain" })
end

local function cutPct()
    local p = num(Data.Get("ahCutPct")) or 5
    if p == floor(p) then return tostring(floor(p)) end
    return tostring(p)
end

-- A money font string showing plain text instead (Service, no price yet).
local function moneyText(fs, text)
    fs.esCopper = nil
    fs:SetText(text or "")
end

local function yieldText(row)
    if row.enchant then return "makes 1 enchant" end
    local a = num(row.qMin) or 1
    local b = num(row.qMax) or a
    if b > a then return "makes " .. a .. "-" .. b end
    return "makes " .. a
end

-- A transient line at the bottom-right of `owner` ("Queued 2 × Flask").
function Pages.Toast(owner, text)
    if not owner or not text then return end
    local t = owner.esToast
    if not t then
        t = UI.Panel(owner, { bg = "raised", border = "border2", role = "control" })
        t:SetFrameLevel(owner:GetFrameLevel() + 40)
        t:SetHeight(34)
        t.esText = UI.Text(t, "body", "text")
        t.esText:SetPoint("LEFT", t, "LEFT", 14, 0)
        t:Hide()
        owner.esToast = t
    end
    t.esText:SetText(text)
    t:SetWidth(floor(t.esText:GetUnboundedStringWidth() + 28 + 0.5))
    t:ClearAllPoints()
    t:SetPoint("BOTTOMRIGHT", owner, "BOTTOMRIGHT", -16, 16)
    if t.esTimer then t.esTimer:Cancel() end
    UI.FadeIn(t, { dy = 10 })
    t.esTimer = ns.NewTimer(TOAST_TIME, function()
        t.esTimer = nil
        UI.FadeOut(t)
    end, "craft toast")
end

---------------------------------------------------------------------------
-- Recipe views (list card + detail card), shared with the compact window
---------------------------------------------------------------------------

local SEL = {}      -- "charKey|skillLineID" -> selected recipeID (this session)
local views = {}    -- every built view

local FILTERS = {
    { key = "can", label = "Can make", tip = "Only recipes you have the reagents for." },
    { key = "skillUp", label = "Skill-ups", tip = "Only recipes that can still raise your skill." },
    { key = "profit", label = "Profitable", tip = "Only recipes that sell for more than their reagents cost." },
    { key = "fav", label = "Favourites", tip = "Only your favourite recipes." },
}

local function filters()
    local f = Data.Get("craft.filters")
    return type(f) == "table" and f or {}
end

local function selKey(charKey, skill)
    return tostring(charKey) .. "|" .. tostring(skill)
end

local LCOLS = {
    { key = "name", label = "Recipe", width = "fill", minWidth = 110 },
    { key = "make", label = "Can make", width = 58, minWidth = 44, justify = "RIGHT" },
    { key = "cost", label = "Cost", width = 84, minWidth = 64, justify = "RIGHT" },
    { key = "profit", label = "Profit each", width = 84, minWidth = 70, justify = "RIGHT" },
}
local LCOL_OPTS = { padLeft = 12, padRight = 12, gap = 10 }

local RCOLS = {
    { key = "name", width = "fill", minWidth = 80 },
    { key = "have", width = 62, justify = "RIGHT" },
    { key = "cost", width = 72, minWidth = 60, justify = "RIGHT" },
}
local RCOL_OPTS = { padLeft = 0, padRight = 0, gap = 8 }

-- Name, star and cooldown share the Recipe cell; the name gives way first.
local function fitName(row)
    local w = row.esNameCell:GetWidth() or 0
    if w <= 0 then return end
    local avail = w - 13 - (row.esStar:IsShown() and 15 or 0)
    local cdW = 0
    if row.esCd:IsShown() then
        cdW = min(row.esCd:GetUnboundedStringWidth() + 1, max(0, avail - 46))
        row.esCd:SetWidth(max(1, cdW))
        cdW = cdW + 6
    end
    local nw = row.esName:GetUnboundedStringWidth() + 1
    row.esName:SetWidth(max(20, min(nw, avail - cdW)))
end

local function showListRegions(row, kind)
    local r, cat = kind == "r", kind == "cat"
    row.esNameCell:SetShown(r)
    row.esMake:SetShown(r)
    row.esCost:SetShown(r)
    row.esProfit:SetShown(r)
    row.esCatBg:SetShown(cat)
    row.esCatName:SetShown(cat)
    row.esCatCount:SetShown(cat)
end

local function createListRow(row)
    local cell = CreateFrame("Frame", nil, row)
    cell:SetHeight(20)
    row.esNameCell = cell
    row.esDot = UI.Dot(cell, 7, "textDim")
    row.esDot:SetPoint("LEFT", cell, "LEFT", 0, 0)
    row.esName = UI.Text(cell, "body", "text")
    row.esName:SetPoint("LEFT", row.esDot, "RIGHT", 6, 0)
    row.esStar = cell:CreateTexture(nil, "OVERLAY")
    row.esStar:SetAtlas(FAV_ON)
    row.esStar:SetSize(11, 11)
    row.esStar:SetPoint("LEFT", row.esName, "RIGHT", 4, 0)
    row.esCd = UI.Text(cell, "small", "textDim")
    row.esMake = UI.Text(row, "number", "text", { justify = "RIGHT" })
    row.esCost = UI.Money(row, "number", "text2")
    row.esCost:SetJustifyH("RIGHT")
    row.esProfit = UI.Money(row, "number", "good")
    row.esProfit:SetJustifyH("RIGHT")
    UI.PlaceColumns(row, LCOLS, { name = cell, make = row.esMake, cost = row.esCost, profit = row.esProfit }, LCOL_OPTS)
    cell:HookScript("OnSizeChanged", ns.Guard(function() if row.esItem and row.esItem.kind == "r" then fitName(row) end end,
        "recipe name size"))
    -- Category rows: a rounded band like the row highlights.
    row.esCatBg = UI.RoundRect(row, { role = "small", inset = { 4, 4, 1, 1 }, sublevel = 0 })
    Theme.Register(row.esCatBg, function(shade) shade:Paint("sunk") end)
    row.esCatName = UI.Text(row, "label", "textDim")
    row.esCatName:SetPoint("LEFT", row, "LEFT", 12, 0)
    row.esCatCount = UI.Text(row, "label", "textDim")
    row.esCatCount:SetPoint("LEFT", row.esCatName, "RIGHT", 0, 0)
end

local function updateListRow(row, item)
    showListRegions(row, item.kind)
    if item.kind == "cat" then
        row.esCatName:SetText(string.upper(item.name or "Other"))
        row.esCatCount:SetText(MIDDOT .. tostring(item.count or 0))
        UI.SetTextStyle(row.esCatCount, nil, "textDim", nil)
        row.esCatCount:SetAlpha(0.7)
        return
    end
    local r, info = item.row, item.info
    local c = diffColor(r.difficulty)
    row.esDot.esColor = c
    row.esDot:SetVertexColor(Theme.Color(c))
    row.esName:SetText(r.name or ("Recipe " .. tostring(item.id)))
    local d = num(r.difficulty)
    UI.SetTextStyle(row.esName, nil, (d and d >= TRIVIAL) and "text2" or "text")
    row.esStar:SetShown(r.fav and true or false)
    local left = call(Recipes(), "CooldownLeft", r)
    row.esCd:ClearAllPoints()
    row.esCd:SetPoint("LEFT", r.fav and row.esStar or row.esName, "RIGHT", 6, 0)
    if type(left) == "number" then
        row.esCd:SetText(left > 0 and ("\194\183 cooldown " .. leftText(left)) or "\194\183 cooldown ready")
        row.esCd:Show()
    else
        row.esCd:Hide()
    end
    fitName(row)
    -- Can make
    if type(left) == "number" and left > 0 then
        row.esMake:SetText(EMDASH)
        UI.SetTextStyle(row.esMake, nil, "textDim")
    elseif info and num(info.canMake) then
        local n = num(info.canMake)
        row.esMake:SetText((info.estimated and "~" or "") .. n)
        UI.SetTextStyle(row.esMake, nil, n > 0 and "text" or "textDim")
    else
        row.esMake:SetText("-")
        UI.SetTextStyle(row.esMake, nil, "textDim")
    end
    -- Cost and profit
    row.esCost:SetMoney(info and info.cost)
    local profit = info and num(info.profit)
    if profit then
        row.esProfit:SetMoney(profit, { sign = true })
        UI.SetTextStyle(row.esProfit, nil, profit > 0 and "good" or (profit < 0 and "bad" or "text2"))
    elseif r.enchant or (info and info.enchant) then
        moneyText(row.esProfit, "Service")
        UI.SetTextStyle(row.esProfit, nil, "textDim")
    else
        moneyText(row.esProfit, "-")
        UI.SetTextStyle(row.esProfit, nil, "textDim")
    end
end

-- The rows the list shows: category heads and recipes passing the filters.
local function buildItems(v, char, skill)
    local all = (char and skill) and call(Recipes(), "List", char, skill) or nil
    if type(all) ~= "table" then all = nil end
    local items, total, firstID = {}, 0, nil
    if not all then return items, 0, nil, nil end
    local f = filters()
    local search = string.lower(v.searchText or "")
    search = string.match(search, "^%s*(.-)%s*$") or ""
    local head, headName
    local expires   -- earliest cooldown end among the rows checked (GetTime)
    for _, e in ipairs(all) do
        local r = e.row
        if type(r) == "table" then
            -- Cheap filters first; Cost.Recipe only for the rows that survive.
            local ok = true
            if f.fav and not r.fav then ok = false end
            if ok and search ~= "" then
                local name = string.lower(r.name or "")
                if not string.find(name, search, 1, true) then ok = false end
            end
            if ok and f.skillUp then
                local d = num(r.difficulty)
                if not (d and d < TRIVIAL) then ok = false end
            end
            local info
            if ok then
                info = call(Cost(), "Recipe", char, e.recipeID)
                if type(info) ~= "table" then info = nil end
            end
            -- A cooldown ends with no event: the built list goes stale then.
            local left = info and num(info.cdLeft)
            if left and left > 0 then expires = min(expires or (GetTime() + left), GetTime() + left) end
            if ok and f.can and not (info and (num(info.canMake) or 0) >= 1) then ok = false end
            if ok and f.profit and not (info and (num(info.profit) or 0) > 0) then ok = false end
            if ok then
                local cname = e.catName or "Other"
                if not head or cname ~= headName then
                    headName = cname
                    head = { kind = "cat", name = cname, count = 0, key = "cat:" .. tostring(#items) .. ":" .. cname }
                    items[#items + 1] = head
                end
                head.count = head.count + 1
                items[#items + 1] = { kind = "r", id = e.recipeID, row = r, info = info, key = e.recipeID }
                total = total + 1
                firstID = firstID or e.recipeID
            end
        end
    end
    return items, total, all, firstID, expires
end

local function syncChips(v)
    local f = filters()
    for key, chip in pairs(v.chips) do chip:SetOn(f[key] and true or false) end
end

local function layoutBar(v)
    local w = v.bar:GetWidth() or 0
    if w <= 0 then return end
    local chipsW = 0
    for _, def in ipairs(FILTERS) do chipsW = chipsW + v.chips[def.key]:GetWidth() + 6 end
    v.search:SetWidth(max(80, min(150, floor(w - 24 - chipsW))))
end

-- Built lists per character, profession, filters and search: reused until
-- recipes, prices or costs change (builtGen, bumped by the signals at the
-- bottom). An outdated entry is still shown while the new one is built, so
-- only the very first build of a list shows the loading state.
local BUILT, builtCount, builtGen = {}, 0, 1
local BUILT_MAX = 24                -- entries kept (search texts add up)

local function builtKey(v, char, skill)
    local f = filters()
    local search = string.lower(v.searchText or "")
    search = string.match(search, "^%s*(.-)%s*$") or ""
    return table.concat({ tostring(char), tostring(skill), f.can and "c" or "", f.skillUp and "s" or "",
                          f.profit and "p" or "", f.fav and "f" or "", search }, "|")
end

local function invalidateBuilt() builtGen = builtGen + 1 end
Pages.InvalidateBuilt = invalidateBuilt

-- items, total, all, firstID; loading = true while the first build of this
-- list is still running (Cost.Warm spreads the costs over frames).
local function builtItems(v, char, skill)
    local bkey = builtKey(v, char, skill)
    local b = BUILT[bkey]
    if b and b.gen == builtGen and not (b.expires and GetTime() >= b.expires) then
        return b.items, b.total, b.all, b.firstID, false
    end
    local ready = true
    local C = Cost()
    if char and skill and C and type(C.Warm) == "function" then
        v.esWarmDone = v.esWarmDone or function() Pages.RefreshView(v) end
        ready = C.Warm(char, skill, v.esWarmDone) and true or false
    end
    if ready then
        local items, total, all, firstID, expires = buildItems(v, char, skill)
        if not b then
            if builtCount >= BUILT_MAX then
                wipe(BUILT)
                builtCount = 0
            end
            builtCount = builtCount + 1
        end
        b = { gen = builtGen, items = items, total = total, all = all, firstID = firstID, expires = expires }
        BUILT[bkey] = b
        return items, total, all, firstID, false
    end
    if b then return b.items, b.total, b.all, b.firstID, false end
    return {}, 0, nil, nil, true
end

-- The profession the read button may read again once all are read: the
-- one on show, if it is this character's.
local function readPrefer()
    local char = viewChar()
    if isMe(char) then return viewProf() end
    return nil
end

-- "Read my professions" (Takeover's quiet read, one profession per press)
-- from the empty list. The open runs inside this click.
local function readClick(v)
    if inCombat() then
        Pages.Toast(v.root, "After combat")
        return
    end
    local ok, msg = call(Takeover(), "ReadProfessions", "button", readPrefer())
    if type(msg) == "string" and msg ~= "" then Pages.Toast(v.root, msg) end
    Pages.RefreshView(v)
end

-- The Auction House is open and a profession can't open beside it on this
-- screen (Takeover.NeedsConfirm): a read waits until it closes, and the
-- buttons say so.
local function ahOpen() return call(Takeover(), "NeedsConfirm") and true or false end

local function readTipBody()
    local body = call(Takeover(), "ReadTipText", readPrefer())
    if type(body) == "string" then return body end
    return "Opens one of your crafting professions out of sight for a moment and saves its recipes."
end

-- The empty list's button, made on first need, under the empty text.
local function readButton(v)
    if v.readBtn then return v.readBtn end
    local b = UI.Button(v.list, "Read my professions", function() readClick(v) end,
        { height = 32, kind = "primary", tooltip = "Read my professions", tooltipBody = readTipBody })
    b:SetPoint("TOP", v.list.esEmptyText, "BOTTOM", 0, -14)
    b:SetFrameLevel(v.list:GetFrameLevel() + 20)
    b:Hide()
    v.readBtn = b
    return b
end

-- Title, text and whether the read button shows, for a list with nothing saved.
local function noRecipesState(char, skill)
    if not isMe(char) then
        return "No saved recipes", format("Log in to %s once to save their recipes.", charName(char)), false
    end
    local p = skill and profInfo(char, skill)
    if type(p) == "table" and p.craftUI == false then
        return "No recipes", profName(char, skill) .. " is a gathering profession, so it has no recipes.", false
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

local function refreshList(v)
    local char, skill = viewChar(), viewProf()
    local items, total, all, firstID, loading = builtItems(v, char, skill)
    local showRead, busy = false, false
    if loading then
        v.list:SetEmpty("Loading recipes" .. ELLIPSIS, "Working out the costs for this profession.")
    elseif not all or #all == 0 then
        local title, text
        title, text, showRead, busy = noRecipesState(char, skill)
        v.list:SetEmpty(title, text)
    else
        v.list:SetEmpty("", "No recipes match these filters.")
    end
    if showRead or v.readBtn then
        local b = readButton(v)
        local label, enabled, wish = call(Takeover(), "ReadButtonInfo", readPrefer())
        b:SetLabel(type(label) == "string" and label or "Read my professions")
        b:SetShown(showRead and #items == 0)
        local en = not busy and not inCombat() and enabled ~= false
        b:SetEnabled(en)
        -- Once the game blocks the direct open: a secure "Read <profession>"
        -- overlay (out of combat only; Takeover keeps the wish through combat).
        if not inCombat() then
            local want = (showRead and #items == 0 and en) and wish or nil
            if want then
                call(Takeover(), "AttachRead", b, want)
            elseif b.esReadWish then
                call(Takeover(), "DetachOpen", b)
                b:SetEnabled(en)   -- DetachOpen may restore a pre-combat state
            end
            b.esReadWish = want
        end
    end
    local key = selKey(char, skill)
    local sel = SEL[key]
    if sel then
        local row, rskill = call(Recipes(), "Recipe", char, sel)
        if not row or (rskill ~= nil and rskill ~= skill) then sel = nil end
    end
    -- While loading, keep the saved choice (the list isn't there to pick from).
    if not sel and not loading then sel = firstID or (all and all[1] and all[1].recipeID) or nil end
    if not loading then SEL[key] = sel end
    if sel ~= v.selID or key ~= v.viewKey then
        v.n = 1
        v.stepper:SetValue(1)
        v.targetGuid = nil
    end
    v.selID = sel
    v.list:SetItems(items)
    v.list:SetSelected(sel and { key = sel } or nil)
    if key ~= v.viewKey or (v.esScrollPending and not loading) then
        v.viewKey = key
        v.esScrollPending = loading or nil
        local index = 1
        for i, item in ipairs(items) do
            if item.key == sel then index = i break end
        end
        v.list:ScrollToIndex(index)
    end
    v.total = total
end

---------------------------------------------------------------------------
-- Detail card
---------------------------------------------------------------------------

-- UNVERIFIED (T16): the button opens the profession itself (Takeover.Open in
-- its OnClick); the wish below only matters in Takeover's secure fallback,
-- where an overlay casting the profession spell covers the button. The wish
-- is kept whether the button shows right now or not (Takeover places the
-- overlay when it shows), so a refresh while hidden no longer drops it.
local function setOpenOverlay(v, skill)
    local b = v.openBtn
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
    r.esHave = UI.Text(r, "number", "good", { justify = "RIGHT" })
    r.esCost = UI.Money(r, "number", "text2")
    r.esCost:SetJustifyH("RIGHT")
    UI.PlaceColumns(r, RCOLS, { name = r.esName, have = r.esHave, cost = r.esCost }, RCOL_OPTS)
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
    end, "reagent tooltip")
    UI.Script(r, "OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "reagent tooltip")
    return r
end

local function totalLine(parent, label, strong)
    local f = CreateFrame("Frame", nil, parent)
    f:SetHeight(18)
    f.esLabel = UI.Text(f, "body", strong and "text" or "textDim", { text = label })
    f.esLabel:SetPoint("LEFT")
    f.esMoney = UI.Money(f, "number", "text")
    f.esMoney:SetPoint("RIGHT")
    f.esLabel:SetPoint("RIGHT", f.esMoney, "LEFT", -8, 0)
    return f
end

local function favClick(v)
    local st = v.st
    if not st or not st.canFav then return end
    local row = call(Recipes(), "Recipe", st.char, st.id)
    if not row then return end
    local ok = call(Recipes(), "SetFavorite", st.id, not row.fav)
    if not ok then Pages.Toast(v.root, "Open " .. st.prof .. " to change favourites") end
end

-- Create N: the craft call comes first; the checks before it only read.
local function createClick(v)
    local st = v.st
    if not st or not st.live or inCombat() then return end
    if st.onCd then
        Pages.Toast(v.root, "On cooldown")
        return
    end
    -- One enchant per press: it goes on one chosen item (as What to make does).
    local n = st.enchant and 1 or st.n
    if (st.canMake or 0) < n then
        Pages.Toast(v.root, "Missing reagents for " .. n .. ". Buy them, or add it to the queue.")
        return
    end
    local ok, reason = call(Queue(), "CraftClick", st.id, n, st.enchant and v.target or nil)
    if ok == false and type(reason) == "string" and reason ~= "" then Pages.Toast(v.root, reason) end
end

local function createAllClick(v)
    local st = v.st
    if not st or not st.live or st.enchant or st.onCd or inCombat() then return end
    local n = call(Queue(), "CreateAllCount", st.id)
    if type(n) ~= "number" or n < 1 then return end
    local ok, reason = call(Queue(), "CraftClick", st.id, n)
    if ok == false and type(reason) == "string" and reason ~= "" then Pages.Toast(v.root, reason) end
end

-- The target lives in Queue (SetTarget / GetTarget), so Craft next and the
-- queue put the enchant on the same item this page shows.
local function openBagPicker(v)
    local st = v.st
    if not st or not st.id then return end
    local function refresh() Pages.RefreshDetail(v) end
    -- A dismissed menu re-syncs the segment to the stored target.
    call(Queue(), "OpenBagPicker", v.putSeg, st.id, refresh, refresh)
end

local function hookPutButtons(v)
    for _, b in ipairs(v.putSeg.esButtons or {}) do
        if not b.esBagHook then
            b.esBagHook = true
            b:HookScript("OnClick", ns.Guard(function(self)
                if self.esValue == "bags" then openBagPicker(v) end
            end, "put it on bags"))
        end
    end
end

local function onTargetSeg(v, value)
    if value ~= "eq" then return end   -- "bags" opens the picker (hookPutButtons)
    local st = v.st
    for _, tg in ipairs(v.targets or {}) do
        if tg.equipped then
            if st and st.id then call(Queue(), "SetTarget", st.id, tg) end
            break
        end
    end
    Pages.RefreshDetail(v)
end

-- Make box: lays its pieces out top-down for the state; returns its height.
local function layoutMakeBox(v, maxMiss)
    local box, st = v.box, v.st
    local y = 10
    v.makeLabel:ClearAllPoints()
    v.makeLabel:SetPoint("LEFT", box, "TOPLEFT", 12, -(y + 14))
    v.stepper:ClearAllPoints()
    v.stepper:SetPoint("LEFT", v.makeLabel, "RIGHT", 10, 0)
    v.addBtn:ClearAllPoints()
    v.addBtn:SetPoint("RIGHT", box, "TOPRIGHT", -12, -(y + 14))
    y = y + 28 + 8

    local missShown = 0
    if st.short then
        v.missHead:ClearAllPoints()
        v.missHead:SetPoint("LEFT", box, "TOPLEFT", 12, -(y + 9))
        v.missHead:SetPoint("RIGHT", box, "TOPRIGHT", -12, -(y + 9))
        y = y + 18 + 4
        missShown = min(#st.miss, maxMiss)
        for i, mr in ipairs(v.missRows) do
            if i <= missShown then
                mr:ClearAllPoints()
                mr:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
                mr:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
                mr:Show()
                y = y + 18 + 2
            else
                mr:Hide()
            end
        end
        local more = #st.miss - missShown
        if more > 0 then
            v.missMore:SetText("+" .. more .. " more in the shopping list")
            v.missMore:ClearAllPoints()
            v.missMore:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
            v.missMore:Show()
            y = y + 16
        else
            v.missMore:Hide()
        end
        -- One row of two equal small buttons. Short labels when the full
        -- ones don't fit (narrow window, large font); tooltips keep the full text.
        y = y + 4
        -- The box spans the detail body less PAD each side (layoutDetail);
        -- read from the body so the first layout, before the box is anchored, measures right.
        local boxW = (v.body:GetWidth() or 0) - 2 * PAD
        local half = floor((max(60, boxW - 24) - 6) / 2)
        v.shopBtn:SetLabel("Add to shopping list")
        if v.shopBtn.esText:GetUnboundedStringWidth() + 16 > half then
            v.shopBtn:SetLabel("Add to list")
        end
        v.shopBtn:ClearAllPoints()
        v.shopBtn:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        v.shopBtn:SetWidth(half)
        v.buyBtn:ClearAllPoints()
        v.buyBtn:SetPoint("TOPLEFT", v.shopBtn, "TOPRIGHT", 6, 0)
        v.buyBtn:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 24 + 6
    else
        for _, mr in ipairs(v.missRows) do mr:Hide() end
        v.missMore:Hide()
        v.enough:ClearAllPoints()
        v.enough:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        v.enough:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + floor((v.enough:GetStringHeight() or 14) + 0.5) + 8
    end
    v.missHead:SetShown(st.short and true or false)
    v.shopBtn:SetShown(st.short and true or false)
    v.buyBtn:SetShown(st.short and true or false)
    v.enough:SetShown(not st.short)

    local w = box:GetWidth() or 0
    if st.live then
        local inner = max(60, w - 24 - 6)
        v.allBtn:ClearAllPoints()
        v.allBtn:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        v.allBtn:SetWidth(floor(inner / 2.3))
        v.makeBtn:ClearAllPoints()
        v.makeBtn:SetPoint("TOPLEFT", v.allBtn, "TOPRIGHT", 6, 0)
        v.makeBtn:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 36
    else
        v.openBtn:ClearAllPoints()
        v.openBtn:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        v.openBtn:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + 36 + 6
        v.offText:ClearAllPoints()
        v.offText:SetPoint("TOPLEFT", box, "TOPLEFT", 12, -y)
        v.offText:SetPoint("TOPRIGHT", box, "TOPRIGHT", -12, -y)
        y = y + floor((v.offText:GetStringHeight() or 14) + 0.5)
    end
    v.allBtn:SetShown(st.live)
    v.makeBtn:SetShown(st.live)
    v.openBtn:SetShown(not st.live)
    v.offText:SetShown(not st.live)
    y = y + 10
    box:SetHeight(y)
    return y
end

local function layoutDetail(v)
    local c, st = v.body, v.st
    if not st then return end
    local H, W = c:GetHeight() or 0, c:GetWidth() or 0
    if H <= 0 or W <= 0 then return end
    local y = PAD + 40 + 12
    local function top(f, h)
        f:ClearAllPoints()
        f:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
        f:SetPoint("TOPRIGHT", c, "TOPRIGHT", -PAD, -y)
        if h then f:SetHeight(h) end
    end

    if st.note then
        local th = v.noteText:GetStringHeight() or 14
        local h = floor(th + 14 + 0.5)
        top(v.note, h)
        y = y + h + 10
    end
    v.note:SetShown(st.note and true or false)

    if st.put then
        v.putLabel:ClearAllPoints()
        v.putLabel:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
        y = y + 14 + 6
        if st.putItems > 0 then
            v.putSeg:ClearAllPoints()
            v.putSeg:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
            v.putSeg:Show()
            y = y + (v.putSeg:GetHeight() or 24) + 4
        else
            v.putSeg:Hide()
        end
        top(v.putText)
        v.putText:SetHeight(16)
        y = y + 16 + 8
    else
        v.putSeg:Hide()
    end
    v.putLabel:SetShown(st.put and true or false)
    v.putText:SetShown(st.put and true or false)

    v.reagLabel:ClearAllPoints()
    v.reagLabel:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -y)
    y = y + 14 + 4

    -- Bottom block, built upwards: the Make box, then the run progress.
    local nReag = #st.reag
    local totalsH = 3 * 18 + 2 * 4
    local boxH, bottom, fit
    for _, maxMiss in ipairs({ MAX_MISS, 1 }) do
        boxH = layoutMakeBox(v, maxMiss)
        bottom = PAD + boxH + 10 + (st.crafting and (26 + 10) or 0)
        fit = max(0, floor((H - y - bottom - totalsH - 10) / REAG_H))
        if fit >= min(nReag, 3) then break end
    end
    v.box:ClearAllPoints()
    v.box:SetPoint("BOTTOMLEFT", c, "BOTTOMLEFT", PAD, PAD)
    v.box:SetPoint("BOTTOMRIGHT", c, "BOTTOMRIGHT", -PAD, PAD)
    if st.crafting then
        v.prog:ClearAllPoints()
        v.prog:SetPoint("BOTTOMLEFT", v.box, "TOPLEFT", 0, 10)
        v.prog:SetPoint("BOTTOMRIGHT", v.box, "TOPRIGHT", 0, 10)
    end
    v.prog:SetShown(st.crafting and true or false)

    -- Reagent rows: as many as fit; the last slot says how many more.
    local shown = min(nReag, MAX_REAG, fit)
    local moreSlot = (shown < nReag and shown > 0)
    for i, rr in ipairs(v.reagRows) do
        if i <= shown then
            rr:ClearAllPoints()
            rr:SetPoint("TOPLEFT", v.reagBox, "TOPLEFT", 0, -(i - 1) * REAG_H)
            rr:SetPoint("TOPRIGHT", v.reagBox, "TOPRIGHT", 0, -(i - 1) * REAG_H)
            local g = st.reag[i]
            local isMore = moreSlot and i == shown
            rr.esName:SetShown(not isMore)
            rr.esHave:SetShown(not isMore)
            rr.esCost:SetShown(not isMore)
            rr.esMore:SetShown(isMore)
            if isMore then
                rr.esItemID = nil
                rr.esMore:SetText("+" .. (nReag - shown + 1) .. " more reagents")
            else
                rr.esItemID = g.itemID
                rr.esName:SetText((g.qty or "?") .. TIMES .. itemName(g.itemID))
                local have, need = num(g.have), num(g.need) or 0
                rr.esHave:SetText((have and tostring(have) or "?") .. " / " .. need)
                UI.SetTextStyle(rr.esHave, nil, (have and have >= need) and "good" or "bad")
                rr.esCost:SetMoney(g.cost)
            end
            rr:Show()
        else
            rr.esItemID = nil
            rr:Hide()
        end
    end
    top(v.reagBox, max(1, shown * REAG_H))
    y = y + shown * REAG_H + 10

    top(v.totals, totalsH)
end

-- Fills the detail card for the selected recipe of the shared view.
local function refreshDetail(v)
    local char, skill = viewChar(), viewProf()
    local id = v.selID
    local row = id and char and call(Recipes(), "Recipe", char, id) or nil
    if type(row) ~= "table" then
        v.st = nil
        v.body:Hide()
        v.empty:Show()
        setOpenOverlay(v, nil)
        return
    end
    v.empty:Hide()
    v.body:Show()

    local n = v.n or 1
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
    local run = call(Queue(), "CurrentRun")
    local running = type(run) == "table"
    local st = {
        id = id, char = char, skill = skill, n = n, mine = mine, live = live, enchant = enchant,
        name = row.name or ("Recipe " .. tostring(id)), prof = pname, onCd = onCd,
        canMake = (info and num(info.canMake)) or 0, running = running,
        canFav = mine and live,
    }
    v.st = st

    -- Header
    v.icon:SetItem(row.icon, itemQuality(row.out))
    v.name:SetText(st.name)
    local d = num(row.difficulty)
    UI.SetTextStyle(v.name, nil, (d and d < TRIVIAL) and diffColor(d) or "text")
    v.sub:SetText(pname .. MIDDOT .. yieldText(row))
    v.fav:SetIcon(row.fav and FAV_ON or FAV_OFF, true)
    v.fav:SetEnabled(st.canFav)
    v.favTitle = row.fav and "Remove from favourites" or "Add to favourites"
    if st.canFav then
        v.favDesc = nil
    elseif mine then
        v.favDesc = "Open " .. pname .. " to change favourites"
    else
        v.favDesc = "Favourites change on " .. charName(char) .. " only"
    end

    -- Note: cooldown, else the skill-up chance
    local note, kind
    if onCd then
        note, kind = "On cooldown" .. MIDDOT .. "ready again in " .. leftText(cdLeft), "warn"
    elseif cdLeft == 0 then
        note, kind = "Cooldown ready", "accent"
    else
        note = call(Recipes(), "DifficultyNote", row.difficulty)
        kind = "accent"
    end
    st.note = type(note) == "string" and note ~= "" and note or nil
    if st.note then
        v.noteText:SetText(st.note)
        if kind == "warn" then
            UI.PaintBackdrop(v.note, "warn", 0.1, nil)
            v.note.esBgToken = "warn"
            UI.SetTextStyle(v.noteText, nil, "warn")
        else
            UI.PaintBackdrop(v.note, "highlight", 0.1, nil)
            v.note.esBgToken = "highlight"
            UI.SetTextStyle(v.noteText, nil, "highlightHi")
        end
    end

    -- Put it on (enchants, profession open)
    st.put = enchant and live
    st.putItems = 0
    v.target = nil
    if st.put then
        -- UNVERIFIED (T25): enchant targets come from GetEnchantItems (Queue).
        local targets = call(Queue(), "EnchantTargets", id)
        if type(targets) ~= "table" then targets = {} end
        v.targets = targets
        local eq, bags = nil, {}
        for _, tg in ipairs(targets) do
            if type(tg) == "table" then
                if tg.equipped then
                    eq = eq or tg
                else
                    bags[#bags + 1] = tg
                end
            end
        end
        v.bagTargets = bags
        -- Queue keeps the choice (else the first equipped item).
        local chosen = call(Queue(), "GetTarget", id)
        if type(chosen) ~= "table" then chosen = nil end
        v.target = chosen and chosen.location or nil
        v.targetGuid = chosen and chosen.guid or nil
        local items = {}
        if eq then
            local slot = (type(eq.slotName) == "string" and eq.slotName ~= "") and eq.slotName or (eq.name or "item")
            items[#items + 1] = { value = "eq", label = "Equipped " .. slot, tooltip = eq.name }
        end
        if #bags > 0 then items[#items + 1] = { value = "bags", label = "From your bags" } end
        st.putItems = #items
        v.putSeg:SetItems(items)
        hookPutButtons(v)
        v.putSeg:SetValue(chosen and (chosen.equipped and "eq" or "bags") or nil)
        if chosen then
            v.putText:SetText("Puts it on " .. (chosen.name or "that item"))
        elseif #bags > 0 then
            v.putText:SetText("Pick one from your bags, or the game asks when you create it.")
        else
            v.putText:SetText("Nothing to put it on yet. The game asks when you create it.")
        end
    end

    -- Reagents (per craft; have / need for N)
    local reag = {}
    if info and type(info.reagents) == "table" then
        for _, g in ipairs(info.reagents) do
            local unit, qty = num(g.unit), num(g.qty)
            reag[#reag + 1] = { itemID = g.itemID, qty = qty, have = g.have, need = g.need,
                                cost = (unit and qty) and unit * qty or num(g.total) }
        end
    elseif type(row.reagents) == "table" then
        for _, g in ipairs(row.reagents) do
            local qty = num(g.qty)
            reag[#reag + 1] = { itemID = type(g.ids) == "table" and g.ids[1] or nil, qty = qty,
                                need = (qty or 0) * n }
        end
    end
    st.reag = reag

    -- Totals
    v.costLine.esMoney:SetMoney(info and info.cost)
    if enchant then
        v.sellLine.esLabel:SetText("Sold as a service")
        moneyText(v.sellLine.esMoney, "no auction price")
        UI.SetTextStyle(v.sellLine.esMoney, nil, "textDim")
    else
        v.sellLine.esLabel:SetText("Sells for, after the " .. cutPct() .. "% cut")
        local net = info and num(info.net)
        if net then
            v.sellLine.esMoney:SetMoney(net)
            UI.SetTextStyle(v.sellLine.esMoney, nil, "text")
        else
            moneyText(v.sellLine.esMoney, "no price yet")
            UI.SetTextStyle(v.sellLine.esMoney, nil, "textDim")
        end
    end
    local profit = info and num(info.profit)
    if profit then
        v.profitLine.esMoney:SetMoney(profit, { sign = true })
        UI.SetTextStyle(v.profitLine.esMoney, nil, profit > 0 and "good" or (profit < 0 and "bad" or "text"))
    else
        moneyText(v.profitLine.esMoney, enchant and "tips only" or "-")
        UI.SetTextStyle(v.profitLine.esMoney, nil, "textDim")
    end

    -- Run progress (a run of this recipe)
    st.crafting = running and run.recipeID == id
    if st.crafting then
        local total = max(1, num(run.total) or 1)
        local done = min(total, num(run.done) or 0)
        v.progText:SetText(format("Crafting %d of %d%s", min(total, done + 1), total, ELLIPSIS))
        v.progBar:SetProgress((done + 1) / total)
    end

    -- Make box
    v.stepper:SetValue(n)
    v.addBtn:SetEnabled(Queue() ~= nil and type(Queue().Add) == "function")
    local miss = call(Cost(), "Missing", char, id, n)
    local mrows = (type(miss) == "table" and type(miss.rows) == "table") and miss.rows or {}
    st.short = #mrows > 0
    st.miss = mrows
    if st.short then
        local tot = type(miss) == "table" and num(miss.total) or nil
        v.missHead:SetText("Missing for " .. n .. ((tot and tot > 0) and (MIDDOT .. plainMoney(tot)) or ""))
        for i, mr in ipairs(v.missRows) do
            local m = mrows[i]
            if m then
                mr.esName:SetText((num(m.missing) or "?") .. TIMES .. itemName(m.itemID))
                mr.esCost:SetMoney(num(m.cost))
            end
        end
        v.shopBtn:SetEnabled(Shopping() ~= nil)
        v.buyBtn:SetEnabled(Shopping() ~= nil)
    else
        if onCd then
            v.enough:SetText("On cooldown. Queue it and craft it when it's ready.")
            UI.SetTextStyle(v.enough, nil, "warn")
        elseif live and st.canMake < ((enchant and 1) or n) then
            -- Cost counts banks and alts; Create only uses what is in the bags.
            v.enough:SetText("Some are in your bank or on another character. Move them to your bags to create.")
            UI.SetTextStyle(v.enough, nil, "warn")
        else
            v.enough:SetText("You have everything for " .. n .. ".")
            UI.SetTextStyle(v.enough, nil, "good")
        end
    end

    st.wantOpen = nil
    if live then
        local allN = (not enchant) and call(Queue(), "CreateAllCount", id) or nil
        if enchant then
            v.allBtn:SetLabel("One at a time")
            v.allBtn:Disable()
        elseif type(allN) == "number" and allN > 1 then
            v.allBtn:SetLabel("Create all (" .. allN .. ")")
            v.allBtn:SetEnabled(not combat and not running and not onCd)
        else
            v.allBtn:SetLabel("Create all")
            v.allBtn:Disable()
        end
        local k = enchant and 1 or n
        v.makeBtn:SetLabel("Create " .. k)
        v.makeBtn:SetKind((st.canMake >= k and not running and not onCd) and "primary" or "normal")
        v.makeBtn:SetEnabled(not combat and not running)
    elseif mine then
        local can = call(Takeover(), "CanOpen", skill) and true or false
        v.openBtn:SetLabel("Open " .. pname)
        -- Armed (Auction House open, pressed once): the warning look until
        -- the second press or the confirm runs out.
        v.openBtn:SetKind(call(Takeover(), "IsArmed", v.openBtn, skill) and "danger" or "primary")
        v.openBtn:SetEnabled(can and not combat)
        v.offText:SetText("Counts are estimates until " .. pname .. " is open.")
        st.canOpen = can
        st.wantOpen = (can and not combat) and skill or nil
    else
        local alt = charName(char)
        v.openBtn:SetLabel("Log in to craft")
        v.openBtn:SetKind("normal")
        v.openBtn:Disable()
        v.offText:SetText(format("Saved from %s. Craft it on %s; you can still queue it and buy the reagents here.", alt, alt))
    end

    layoutDetail(v)
    setOpenOverlay(v, st.wantOpen)
end
Pages.RefreshDetail = refreshDetail

local function buttonTip(v, which)
    local st = v.st
    if not st then return nil end
    if inCombat() then return "After combat" end
    if which == "make" then
        if st.running then return "Crafting" .. ELLIPSIS end
        return "Create " .. st.n, "One press crafts it. Moving or Escape stops it."
    elseif which == "all" then
        if st.enchant then return "One at a time", "Enchants are made one press at a time." end
        return "Create all", "Makes as many as your reagents allow."
    elseif which == "open" then
        if not st.mine then return "Log in to craft" end
        if not st.canOpen then return "Open " .. st.prof, "This character can't open it from here." end
        if call(Takeover(), "IsArmed", v.openBtn, st.skill) then
            return "Open " .. st.prof, call(Takeover(), "ConfirmText", st.skill)
        end
        if ahOpen() then
            return "Open " .. st.prof, "This closes the auction house. Press twice to open " .. st.prof .. "."
        end
        return "Open " .. st.prof, "Opens " .. st.prof .. " so you can create it."
    end
end

local function buildDetailCard(v, parent)
    local d = UI.Panel(parent, { bg = "panel", border = "line" })
    v.detail = d
    v.empty = UI.Empty(d, "Nothing selected", "Pick a recipe on the left to see what it takes.")
    v.empty:SetPoint("CENTER")
    local c = CreateFrame("Frame", nil, d)
    c:SetAllPoints(d)
    v.body = c

    v.icon = UI.ItemIcon(c, 40)
    v.icon:SetPoint("TOPLEFT", c, "TOPLEFT", PAD, -PAD)
    v.fav = UI.IconButton(c, FAV_OFF, function() return v.favTitle or "Favourite" end, function() favClick(v) end,
        { atlas = true, size = 30, iconSize = 18, keepColor = true, desc = function() return v.favDesc end })
    v.fav:SetPoint("RIGHT", c, "TOPRIGHT", -(PAD - 4), -(PAD + 20))
    v.name = UI.Text(c, "body", "text")
    v.name:SetPoint("BOTTOMLEFT", v.icon, "RIGHT", 10, 1)
    v.name:SetPoint("BOTTOMRIGHT", v.fav, "LEFT", -6, 1)
    v.sub = UI.Text(c, "small", "textDim")
    v.sub:SetPoint("TOPLEFT", v.icon, "RIGHT", 10, -2)
    v.sub:SetPoint("TOPRIGHT", v.fav, "LEFT", -6, -2)

    v.note = UI.Panel(c, { bg = "highlight", alpha = 0.1, border = false, role = "control" })
    v.noteText = UI.Text(v.note, "small", "highlightHi", { wrap = true, justifyV = "TOP" })
    v.noteText:SetPoint("TOPLEFT", v.note, "TOPLEFT", 10, -7)
    v.noteText:SetPoint("TOPRIGHT", v.note, "TOPRIGHT", -10, -7)

    v.putLabel = UI.Label(c, "Put it on")
    v.putSeg = UI.Segmented(c, {}, function(value) onTargetSeg(v, value) end, {})
    v.putText = UI.Text(c, "small", "textDim")

    v.reagLabel = UI.Label(c, "Reagents")
    v.reagBox = CreateFrame("Frame", nil, c)
    v.reagBox:SetClipsChildren(true)
    v.reagRows = {}
    for i = 1, MAX_REAG do v.reagRows[i] = makeReagRow(v.reagBox) end

    v.totals = CreateFrame("Frame", nil, c)
    v.costLine = totalLine(v.totals, "Reagents cost")
    v.costLine:SetPoint("TOPLEFT", v.totals, "TOPLEFT", 0, 0)
    v.costLine:SetPoint("TOPRIGHT", v.totals, "TOPRIGHT", 0, 0)
    v.sellLine = totalLine(v.totals, "Sells for")
    v.sellLine:SetPoint("TOPLEFT", v.costLine, "BOTTOMLEFT", 0, -4)
    v.sellLine:SetPoint("TOPRIGHT", v.costLine, "BOTTOMRIGHT", 0, -4)
    v.profitLine = totalLine(v.totals, "Profit each", true)
    v.profitLine:SetPoint("TOPLEFT", v.sellLine, "BOTTOMLEFT", 0, -4)
    v.profitLine:SetPoint("TOPRIGHT", v.sellLine, "BOTTOMRIGHT", 0, -4)

    -- Run progress
    v.prog = CreateFrame("Frame", nil, c)
    v.prog:SetHeight(26)
    v.progText = UI.Text(v.prog, "small", "text")
    v.progText:SetPoint("TOPLEFT", v.prog, "TOPLEFT", 0, 0)
    v.progHint = UI.Text(v.prog, "small", "textDim", { justify = "RIGHT",
        text = v.compact and "Moving stops it" or "Moving or Escape stops it" })
    v.progHint:SetPoint("TOPRIGHT", v.prog, "TOPRIGHT", 0, 0)
    v.progBar = UI.ProgressBar(v.prog, { height = 6 })
    v.progBar:SetPoint("BOTTOMLEFT", v.prog, "BOTTOMLEFT", 0, 0)
    v.progBar:SetPoint("BOTTOMRIGHT", v.prog, "BOTTOMRIGHT", 0, 0)
    v.prog:Hide()

    -- Make box
    local box = UI.Panel(c, { bg = "raised", border = false, role = "card" })
    v.box = box
    v.makeLabel = UI.Text(box, "body", "text", { text = "Make" })
    v.stepper = UI.Stepper(box, { min = 1, max = MAKE_MAX, value = 1, onChange = function(n)
        v.n = n
        refreshDetail(v)
    end })
    v.addBtn = UI.Button(box, "Add to queue", function()
        local st = v.st
        if not st then return end
        local q = Queue()
        if not (q and type(q.Add) == "function") then return end
        q.Add(st.char, st.id, st.n)
        Pages.Toast(v.root, "Queued " .. st.n .. TIMES .. st.name)
    end, { tooltip = "Add to queue", tooltipBody = "Craft it later with Craft next, one press each." })
    v.missHead = UI.Text(box, "small", "warn")
    v.shopBtn = UI.Button(box, "Add to shopping list", function()
        -- The missing reagents for the Make count go on the list (merged),
        -- without opening it.
        local st, sh = v.st, Shopping()
        if not (st and sh and type(sh.AddMissing) == "function") then return end
        local added = tonumber(sh.AddMissing(st.char, st.id, st.n)) or 0
        if added == 0 and not (type(Data.CanWrite) == "function" and Data.CanWrite()) then
            Pages.Toast(v.root, "Can't change the shopping list right now")
        elseif added > 0 then
            Pages.Toast(v.root, "Added " .. added .. (added == 1 and " reagent" or " reagents") .. " to your shopping list")
        else
            Pages.Toast(v.root, "Already on your shopping list")
        end
    end, { width = 120, height = 24, role = "small", tooltip = "Add to shopping list",
           tooltipBody = "Puts this recipe's missing reagents on your shopping list, to buy later at the auction house." })
    v.buyBtn = UI.Button(box, "Buy missing", function()
        -- The missing reagents for the Make count go on the list (merged,
        -- the same numbers as this box), then the list opens.
        local st, sh = v.st, Shopping()
        if not sh then return end
        if st and type(sh.BuyMissing) == "function" then
            sh.BuyMissing(st.char, st.id, st.n)
        else
            call(sh, "ShopAtAH")
        end
    end, { width = 120, height = 24, role = "small", tooltip = "Buy missing",
           tooltipBody = "Puts this recipe's missing reagents on your shopping list and opens it on the auction house. Each buy is one press." })
    v.missRows = {}
    for i = 1, MAX_MISS do
        local mr = CreateFrame("Frame", nil, box)
        mr:SetHeight(18)
        mr.esName = UI.Text(mr, "body", "text")
        mr.esCost = UI.Money(mr, "number", "text2")
        mr.esCost:SetPoint("RIGHT")
        mr.esName:SetPoint("LEFT")
        mr.esName:SetPoint("RIGHT", mr.esCost, "LEFT", -8, 0)
        mr:Hide()
        v.missRows[i] = mr
    end
    v.missMore = UI.Text(box, "small", "textDim")
    v.enough = UI.Text(box, "small", "good", { wrap = true, justifyV = "TOP" })

    v.allBtn = UI.Button(box, "Create all", function() createAllClick(v) end, { height = 36, width = 120 })
    v.makeBtn = UI.Button(box, "Create 1", function() createClick(v) end, { height = 36, width = 160, kind = "primary" })
    v.openBtn = UI.Button(box, "Open", function()
        -- Opens it here, inside this click (Takeover.Open). In Takeover's
        -- secure fallback an overlay on top takes the click instead.
        local st = v.st
        if not (st and st.mine and not st.live and st.skill) or inCombat() then return end
        -- While the Auction House is open the first press only asks (Takeover's
        -- two-press confirm, keyed on this button); its line comes back as msg.
        local ok, msg = call(Takeover(), "Open", st.skill, function(text)
            Pages.Toast(v.root, text)
        end, v.openBtn)
        if not ok and type(msg) == "string" and msg ~= "" then Pages.Toast(v.root, msg) end
    end, { height = 36, width = 200, kind = "primary" })
    v.offText = UI.Text(box, "small", "textDim", { wrap = true, justifyV = "TOP" })
    UI.AttachTooltip(v.makeBtn, function() return (buttonTip(v, "make")) end,
        function() return select(2, buttonTip(v, "make")) end)
    UI.AttachTooltip(v.allBtn, function() return (buttonTip(v, "all")) end,
        function() return select(2, buttonTip(v, "all")) end)
    UI.AttachTooltip(v.openBtn, function() return (buttonTip(v, "open")) end,
        function() return select(2, buttonTip(v, "open")) end)
    -- Takeover follows the placeholder's hide / show by itself; the wish is
    -- dropped only through setOpenOverlay.
    v.openBtn.esAfterOpen = function() end

    c:HookScript("OnSizeChanged", ns.Guard(function() layoutDetail(v) end, "recipe detail size"))
end

local function buildListCard(v, parent)
    local t = Theme.Get()
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    v.listCard = card

    local bar = UI.Panel(card, { bg = "sunk", border = false, role = "fit" })
    bar:SetPoint("TOPLEFT", card, "TOPLEFT", 1, -1)
    bar:SetPoint("TOPRIGHT", card, "TOPRIGHT", -1, -1)
    bar:SetHeight(46)
    v.bar = bar
    local line = UI.Divider(bar, false, "line")
    line:SetPoint("BOTTOMLEFT")
    line:SetPoint("BOTTOMRIGHT")

    local debKey = "craft search " .. tostring(v.index)
    v.search = UI.Input(bar, { search = true, placeholder = "Search recipes", width = 150,
        onChange = function(text)
            v.searchText = text or ""
            ns.Debounce(debKey, 0.15, function() Pages.RefreshView(v) end, "craft search")
        end })
    v.search:SetPoint("LEFT", bar, "LEFT", 12, 0)
    v.chips = {}
    local prev = v.search
    for _, def in ipairs(FILTERS) do
        local key = def.key
        local chip = UI.Chip(bar, def.label, function(_, on)
            Data.Set("craft.filters." .. key, on and true or false)
        end, { on = filters()[key] and true or false, tooltip = def.label, tooltipBody = def.tip })
        chip:SetPoint("LEFT", prev, "RIGHT", 6, 0)
        v.chips[key] = chip
        prev = chip
    end
    bar:HookScript("OnSizeChanged", ns.Guard(function() layoutBar(v) end, "recipe bar size"))

    local header = UI.HeaderRow(card, LCOLS, nil, LCOL_OPTS)
    header:SetPoint("TOPLEFT", bar, "BOTTOMLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", bar, "BOTTOMRIGHT", 0, 0)

    v.list = UI.ScrollList(card, {
        rowHeight = t.rowHeight + 3,
        selectable = true,
        keyOf = function(item) return item.key end,
        emptyTitle = "", emptyText = "",
        createRow = createListRow,
        updateRow = updateListRow,
        onClick = function(item, row, mouseButton, list)
            if item.kind == "r" then
                Pages.Select(v, item.id)
            else
                list:SetSelected(v.selID and { key = v.selID } or nil)
            end
        end,
        onEnter = function(item, row)
            if item.kind ~= "r" or not item.row.out then return end
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(item.row.out)
            GameTooltip:Show()
        end,
        onLeave = function(item, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    v.list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    -- Keep the clipped bottom inside the card's rounded corners.
    local list = v.list
    local function placeListBottom()
        local r = UI.GetRadius(card)
        local pad = 1
        if r > 4 then pad = math.ceil(r - math.sqrt(r * r - (r - 4) * (r - 4))) end
        list:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -1, pad)
    end
    placeListBottom()
    ns.Listen("ThemeChanged", placeListBottom, "recipe list pad")
end

-- Selects a recipe in a view (and the shared selection for its profession).
function Pages.Select(v, recipeID)
    if not v or not recipeID then return end
    SEL[selKey(viewChar(), viewProf())] = recipeID
    if v.selID ~= recipeID then
        v.selID = recipeID
        v.n = 1
        v.stepper:SetValue(1)
        v.targetGuid = nil
    end
    v.list:SetSelected({ key = recipeID })
    refreshDetail(v)
end

-- Refreshes a view now if it is visible, else on its next show.
function Pages.RefreshView(v)
    if not v then return end
    if not v.root:IsVisible() then
        v.dirty = true
        return
    end
    v.dirty = false
    v.refreshedAt = GetTime()
    syncChips(v)
    layoutBar(v)
    refreshList(v)
    refreshDetail(v)
end

-- Every view, soon (signals arrive in bursts).
function Pages.RefreshViews()
    ns.Debounce("craft views", 0.05, function()
        for _, v in ipairs(views) do Pages.RefreshView(v) end
    end, "craft views")
end

-- Details only (run progress, combat): cheap, no list rebuild.
local function refreshDetails()
    for _, v in ipairs(views) do
        if v.root:IsVisible() then
            refreshDetail(v)
        else
            v.dirty = true
        end
    end
end

-- Builds a list card and a detail card side by side in parent.
-- opts: { compact = true (compact window: shorter progress hint),
--         top = offset from parent's top (default 0) }.
-- The list card's bottom: view:SetListBottom(frame, gap) (frame nil = parent's bottom).
-- Returns the view: { listCard, detail, list, root, ... } with :Refresh(),
-- :SetListBottom(frame, gap).
function Pages.BuildRecipeView(parent, opts)
    opts = opts or {}
    local v = { root = parent, compact = opts.compact and true or false, n = 1, searchText = "" }
    views[#views + 1] = v
    v.index = #views
    buildListCard(v, parent)
    buildDetailCard(v, parent)
    local topY = -(opts.top or 0)
    v.detail:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, topY)
    v.detail:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)
    v.detail:SetWidth(DETAIL_W)
    v.listCard:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, topY)
    v.listCard:SetPoint("TOPRIGHT", v.detail, "TOPLEFT", -COL_GAP, 0)
    v.listCard:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 0)

    function v:SetListBottom(frame, gap)
        if frame then
            self.listCard:SetPoint("BOTTOMLEFT", frame, "TOPLEFT", 0, gap or 12)
        else
            self.listCard:SetPoint("BOTTOMLEFT", self.root, "BOTTOMLEFT", 0, 0)
        end
    end
    function v:Refresh() Pages.RefreshView(self) end

    -- The detail card is 340 wide and narrows to 300 in a small window.
    local function layoutPanes()
        local pw = parent:GetWidth() or 0
        if pw <= 0 then return end
        local dw = max(DETAIL_MIN_W, min(DETAIL_W, floor(pw * 0.4)))
        if dw ~= v.detailW then
            v.detailW = dw
            v.detail:SetWidth(dw)
        end
    end
    parent:HookScript("OnSizeChanged", ns.Guard(layoutPanes, "recipe view size"))
    parent:HookScript("OnShow", ns.Guard(function()
        if v.dirty then Pages.RefreshView(v) end
    end, "recipe view show"))
    layoutPanes()
    v.dirty = true
    return v
end

---------------------------------------------------------------------------
-- The Recipes page: profession tabs, the view, the queue card
---------------------------------------------------------------------------

local P = { tabs = {} }

local function paintTab(b)
    if b.esOn then
        UI.PaintBackdropGradient(b, "DOWN", "highlight", "highlight", 0.12, 0.03, "highlight", 0.65)
    else
        UI.PaintBackdrop(b, "panel", nil, (b.esHover and not b.esOff) and "border2" or "line", nil)
    end
    b:SetAlpha(b.esOff and 0.5 or 1)
    UI.PaintBackdrop(b.esTrack, "line", nil, nil)
    if b.esOff then
        UI.PaintBackdrop(b.esFill, "border2", nil, nil)
    else
        UI.PaintBackdropGradient(b.esFill, "RIGHT", "accentA", "accentB")
    end
end

local function sizeFill(b)
    local w = b.esTrack:GetWidth() or 0
    local pct = b.esPct or 0
    b.esFill:SetWidth(max(1, w * pct))
    b.esFill:SetShown(pct > 0 and w > 0)
end

local function tabButton(i)
    local b = P.tabs[i]
    if b then return b end
    b = CreateFrame("Button", nil, P.tabsRow)
    b:RegisterForClicks("AnyUp")
    b:SetHeight(TAB_H)
    UI.Backdrop(b, "card")
    b.esIcon = UI.ItemIcon(b, 30)
    b.esIcon:SetPoint("LEFT", b, "LEFT", 10, 0)
    b.esSkill = UI.Text(b, "small", "textDim", { justify = "RIGHT" })
    b.esSkill:SetPoint("RIGHT", b, "RIGHT", -12, 7)
    b.esName = UI.Text(b, "body", "text")
    b.esName:SetPoint("LEFT", b.esIcon, "RIGHT", 10, 7)
    b.esName:SetPoint("RIGHT", b.esSkill, "LEFT", -8, 0)
    b.esTrack = CreateFrame("Frame", nil, b)
    b.esTrack:SetHeight(4)
    b.esTrack:SetPoint("LEFT", b.esIcon, "RIGHT", 10, -9)
    b.esTrack:SetPoint("RIGHT", b, "RIGHT", -12, -9)
    UI.Backdrop(b.esTrack, "pill")
    b.esFill = CreateFrame("Frame", nil, b.esTrack)
    b.esFill:SetPoint("TOPLEFT", b.esTrack, "TOPLEFT", 0, 0)
    b.esFill:SetPoint("BOTTOMLEFT", b.esTrack, "BOTTOMLEFT", 0, 0)
    b.esFill:SetWidth(1)
    UI.Backdrop(b.esFill, "pill")
    Theme.Register(b, paintTab)
    b:HookScript("OnEnter", ns.Guard(function(self) self.esHover = true; paintTab(self) end, "craft tab enter"))
    b:HookScript("OnLeave", ns.Guard(function(self) self.esHover = false; paintTab(self) end, "craft tab leave"))
    b.esTrack:HookScript("OnSizeChanged", ns.Guard(function() sizeFill(b) end, "craft tab bar"))
    UI.Script(b, "OnClick", function(self)
        if self.esOff or not self.esSkillID then return end
        call(Craft, "SetView", nil, self.esSkillID)
    end, "craft tab")
    UI.AttachTooltip(b, function(self) return self.esTip end)
    P.tabs[i] = b
    return b
end

local function layoutTabs()
    local row = P.tabsRow
    if not row then return end
    local w = row:GetWidth() or 0
    if w <= 0 then return end
    local right = P.swap:IsShown() and (P.swap:GetWidth() + 12) or 0
    local n = P.tabCount or 0
    if n == 0 then return end
    local tw = floor((w - right - (n - 1) * TAB_GAP) / n)
    for i = 1, n do
        local b = P.tabs[i]
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", row, "TOPLEFT", (i - 1) * (tw + TAB_GAP), 0)
        b:SetWidth(max(40, tw))
    end
end

local function refreshTabs()
    if not P.tabsRow then return end
    local char, cur = viewChar(), viewProf()
    local list = call(Recipes(), "Professions", char)
    if type(list) ~= "table" then list = {} end
    for i, p in ipairs(list) do
        local b = tabButton(i)
        local name = p.name or "?"
        b.esSkillID = p.skillLineID
        b.esOff = (p.craftUI == false)   -- nil (unknown) counts as crafting, as in Recipes.lua
        b.esOn = (p.skillLineID == cur) and not b.esOff
        b.esIcon:SetItem(p.icon)
        b.esName:SetText(name)
        local skill, cap = num(p.skill), num(p.max)
        b.esSkill:SetText((skill and cap) and (skill .. " / " .. cap) or "")
        b.esPct = (skill and cap and cap > 0) and min(1, skill / cap) or 0
        if b.esOff then
            b.esTip = name .. " is a gathering profession, so it has no recipes"
        elseif isLive(char, p.skillLineID) then
            b.esTip = name .. " is open"
        else
            local ago = agoText(p.scannedAt)
            b.esTip = ago and (name .. MIDDOT .. "saved " .. ago) or (name .. MIDDOT .. "recipes not saved yet")
        end
        paintTab(b)
        sizeFill(b)
        b:Show()
    end
    for i = #list + 1, #P.tabs do P.tabs[i]:Hide() end
    P.tabCount = #list
    if #list == 0 then
        P.noTabs:SetText("No professions saved for " .. charName(char) .. " yet.")
        P.noTabs:Show()
    else
        P.noTabs:Hide()
    end
    layoutTabs()
end

local function sizeQueue()
    local qc = P.queue
    if not qc then return end
    local fn = qc.GetDesiredHeight
    local h = type(fn) == "function" and num(fn(qc)) or nil
    if h and h > 0 then qc:SetHeight(h) end
end

local function buildPage(parent, page)
    P.root = parent
    P.tabsRow = CreateFrame("Frame", nil, parent)
    P.tabsRow:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    P.tabsRow:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, 0)
    P.tabsRow:SetHeight(TAB_H)
    P.swap = UI.IconButton(P.tabsRow, "swap", "Use the game's own profession window", function()
        call(Takeover(), "UseGameWindow")
    end, { glyph = true, size = 30, kind = "normal",
           desc = "The game's window opens from now on. Switch back in Settings." })
    P.swap:SetPoint("RIGHT", P.tabsRow, "RIGHT", 0, 0)
    P.noTabs = UI.Text(P.tabsRow, "body", "textDim")
    P.noTabs:SetPoint("LEFT", P.tabsRow, "LEFT", 4, 0)
    P.noTabs:Hide()
    P.tabsRow:HookScript("OnSizeChanged", ns.Guard(layoutTabs, "craft tabs size"))

    P.view = Pages.BuildRecipeView(parent, { top = TAB_H + 12 })

    local qc = call(Queue(), "BuildCard", parent)
    if type(qc) == "table" and qc.SetPoint then
        P.queue = qc
        qc:ClearAllPoints()
        qc:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 0)
        qc:SetPoint("BOTTOMRIGHT", P.view.detail, "BOTTOMLEFT", -COL_GAP, 0)
        sizeQueue()
        P.view:SetListBottom(qc, 12)
    end
end

local function onShow()
    if viewProf() == nil then call(Craft, "SetView", viewChar(), nil) end
    if P.swap then
        local tk = Takeover()
        P.swap:SetShown(tk ~= nil and type(tk.UseGameWindow) == "function")
    end
    refreshTabs()
    sizeQueue()
    -- The view's own OnShow hook may have refreshed it this frame already.
    if P.view and P.view.refreshedAt ~= GetTime() then Pages.RefreshView(P.view) end
end

P.page = Window.RegisterPage("recipes", {
    title = "Recipes",
    order = 20,
    navGroup = "craft",
    build = buildPage,
    onShow = onShow,
})
Window.RegisterNavGroup("craft", { title = "Crafting", order = 30 })

---------------------------------------------------------------------------
-- "Recipes of" sidebar card (Recipes page only; Window's def.pages)
---------------------------------------------------------------------------

local side

local function paintCharButton(b)
    if b.esOn then
        UI.PaintBackdrop(b, "highlight", 0.12, "highlight", 0.45)
        Theme.TextColor(b.esName, "text")
    elseif b.esHover then
        UI.PaintBackdrop(b, "hover", nil, nil)
        Theme.TextColor(b.esName, "text")
    else
        UI.PaintBackdrop(b, nil, nil, nil)
        Theme.TextColor(b.esName, "text2")
    end
end

local function charButton(i)
    local b = side.esButtons[i]
    if b then return b end
    b = CreateFrame("Button", nil, side)
    b:RegisterForClicks("AnyUp")
    b:SetHeight(26)
    UI.Backdrop(b, "control")
    b.esDot = UI.Dot(b, 7, "highlight")
    b.esDot:SetPoint("LEFT", b, "LEFT", 8, 0)
    b.esTag = UI.Text(b, "small", "textDim", { justify = "RIGHT" })
    b.esTag:SetPoint("RIGHT", b, "RIGHT", -8, 0)
    b.esName = UI.Text(b, "body", "text2")
    b.esName:SetPoint("LEFT", b.esDot, "RIGHT", 6, 0)
    b.esName:SetPoint("RIGHT", b.esTag, "LEFT", -6, 0)
    Theme.Register(b, paintCharButton)
    b:HookScript("OnEnter", ns.Guard(function(self) self.esHover = true; paintCharButton(self) end, "recipes of enter"))
    b:HookScript("OnLeave", ns.Guard(function(self) self.esHover = false; paintCharButton(self) end, "recipes of leave"))
    UI.Script(b, "OnClick", function(self)
        if self.esKey then call(Craft, "SetView", self.esKey, nil) end
    end, "recipes of")
    side.esButtons[i] = b
    return b
end

local function layoutSide()
    if not side then return end
    local y = 9 + floor((side.esLabel:GetStringHeight() or 11) + 0.5) + 8
    for i = 1, side.esCount or 0 do
        local b = side.esButtons[i]
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", side, "TOPLEFT", 6, -y)
        b:SetPoint("TOPRIGHT", side, "TOPRIGHT", -6, -y)
        y = y + 26 + 4
    end
    y = y + 2
    -- The note wraps: it is measured at the card's own width (the nav's,
    -- less its insets, before the card has one), so the card grows to fit.
    side.esNote:ClearAllPoints()
    side.esNote:SetPoint("TOPLEFT", side, "TOPLEFT", 10, -y)
    local w = side:GetWidth() or 0
    if w <= 0 then w = ((side:GetParent() and side:GetParent():GetWidth()) or 0) - 16 end
    local nh = 30
    if w > 20 then nh = UI.FitTextHeight(side.esNote, w - 20) end
    local h = floor(y + nh + 10 + 0.5)
    if math.abs((side:GetHeight() or 0) - h) >= 1 then side:SetHeight(h) end
end

local function refreshSide()
    if not side then return end
    local list = call(Recipes(), "Characters")
    if type(list) ~= "table" then list = {} end
    local cur = viewChar()
    for i, c in ipairs(list) do
        local b = charButton(i)
        b.esKey = c.charKey
        b.esOn = (c.charKey == cur)
        local col = classColor(c.class)
        b.esDot.esColor = col
        b.esDot:SetVertexColor(Theme.Color(col))
        b.esName:SetText(c.name or c.charKey or "?")
        b.esTag:SetText((c.isMe or isMe(c.charKey)) and "you" or "alt")
        paintCharButton(b)
        b:Show()
    end
    for i = #list + 1, #side.esButtons do side.esButtons[i]:Hide() end
    side.esCount = #list
    layoutSide()
end

if Window.RegisterSidebar then
    Window.RegisterSidebar("recipesOf", { order = 40, pages = { recipes = true }, build = function(parent)
        local card = UI.Panel(parent, { bg = "panel", border = "line" })
        card.esLabel = UI.Label(card, "Recipes of")
        card.esLabel:SetPoint("TOPLEFT", card, "TOPLEFT", 10, -9)
        card.esButtons = {}
        card.esNote = UI.Text(card, "small", "textDim", { wrap = true, justifyV = "TOP",
            text = "Alts' recipes are saved each time they open a profession." })
        card:SetHeight(80)
        card:HookScript("OnSizeChanged", ns.Guard(layoutSide, "recipes of size"))
        card:HookScript("OnShow", ns.Guard(layoutSide, "recipes of show"))
        side = card
        refreshSide()
        return card
    end })
end

---------------------------------------------------------------------------
-- Group note and status bar (both craft pages)
---------------------------------------------------------------------------

local CRAFT_PAGES = { make = true, recipes = true }
local craftPageShown = nil

local function updateChrome()
    local char, skill = viewChar(), viewProf()
    local note, kind
    local rs = call(Takeover(), "ReadState")
    if type(rs) == "table" and rs.active then
        -- A quiet read is running: say so in the Crafting header.
        note, kind = "Reading " .. tostring(rs.name or "?") .. ELLIPSIS, "accent"
    elseif skill then
        if isLive(char, skill) then
            note, kind = profName(char, skill) .. " window open", "good"
        else
            local p = profInfo(char, skill)
            local ago = p and agoText(p.scannedAt)
            if ago then
                if isMe(char) then
                    note = "Saved " .. ago
                else
                    note = charName(char) .. MIDDOT .. "saved " .. ago
                end
                kind = "neutral"
            end
        end
    end
    call(Window, "SetGroupNote", "craft", note, kind)
    if craftPageShown then
        local live = skill ~= nil and isLive(char, skill)
        call(Window, "SetStatus", "craft",
            live and ("Live counts from " .. profName(char, skill)) or "Showing saved recipes",
            live and "good" or "textDim", 12)
        call(Window, "SetStatus", "reagents", "Reagent counts include your bags, bank and alts", nil, 13)
    end
end
Pages.UpdateChrome = updateChrome

local function onItemInfo()
    ns.Debounce("craft item names", 0.3, function()
        Pages.RefreshViews()
        call(Craft.Make, "Refresh")
    end, "craft item names")
end

ns.Listen("PageShown", function(id)
    if not CRAFT_PAGES[id] then return end
    craftPageShown = id
    ns.On("GET_ITEM_INFO_RECEIVED", onItemInfo, "craft item info")
    updateChrome()
end, "craft page shown")

ns.Listen("PageHidden", function(id)
    if not CRAFT_PAGES[id] then return end
    craftPageShown = nil
    ns.Off("GET_ITEM_INFO_RECEIVED", onItemInfo)
    call(Window, "SetStatus", "craft", nil)
    call(Window, "SetStatus", "reagents", nil)
end, "craft page hidden")

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

local function everything()
    Pages.RefreshViews()
    if P.page and P.page.frame and P.page.frame:IsVisible() then
        refreshTabs()
    end
    refreshSide()
    updateChrome()
end

-- Built lists go out of date (listened first, before the refreshes below).
ns.Listen("RecipesUpdated", invalidateBuilt, "recipes built recipes")
ns.Listen("PricesUpdated", invalidateBuilt, "recipes built prices")
ns.Listen("CraftCostsChanged", invalidateBuilt, "recipes built costs")
ns.Listen("ProfessionOpened", invalidateBuilt, "recipes built prof opened")
ns.Listen("ProfessionClosed", invalidateBuilt, "recipes built prof closed")

ns.Listen("CraftViewChanged", everything, "recipes view changed")
ns.Listen("RecipesUpdated", everything, "recipes updated")
ns.Listen("ProfessionOpened", everything, "recipes prof opened")
ns.Listen("ProfessionClosed", everything, "recipes prof closed")
ns.Listen("CraftCostsChanged", Pages.RefreshViews, "recipes costs")
-- The quiet read's progress shows in the empty list, the Crafting header
-- and, as a read starts, a toast on the Recipes page.
local readToasted = 0
ns.Listen("ProfessionReadChanged", function(rs)
    Pages.RefreshViews()
    updateChrome()
    if type(rs) == "table" and rs.active and rs.serial and rs.serial ~= readToasted then
        readToasted = rs.serial
        local text = call(Takeover(), "ReadStatusText")
        if type(text) == "string" and P.page and P.page.esVisible and P.view and P.view.root then
            Pages.Toast(P.view.root, text)
        end
    end
end, "recipes read progress")
ns.Listen("PlayerReady", function() refreshSide() end, "recipes of ready")
-- Fonts follow the look: re-measure the Recipes of note after a repaint.
ns.Listen("ThemeChanged", function() layoutSide() end, "recipes of theme")
ns.Listen("SetupDone", function() refreshSide() end, "recipes of setup")
ns.Listen("SettingsChanged", function(path)
    if type(path) ~= "string" then return end
    if string.find(path, "^craft%.filters") or path == "ahCutPct" then Pages.RefreshViews() end
end, "recipes settings")
ns.Listen("CraftQueueChanged", function() ns.After(0, sizeQueue, "craft queue size") end, "recipes queue")
ns.Listen("ThemeChanged", function() ns.After(0, sizeQueue, "craft queue size") end, "recipes queue theme")
-- Fonts follow the look: re-measure the detail (button labels, wrapped text) after a repaint.
ns.Listen("ThemeChanged", function()
    ns.After(0, function()
        for _, vv in ipairs(views) do
            if vv.st then layoutDetail(vv) end
        end
    end, "recipe detail theme")
end, "recipe detail theme")
ns.Listen("CraftStarted", refreshDetails, "recipes craft started")
ns.Listen("CraftProgress", refreshDetails, "recipes craft progress")
ns.Listen("CraftStopped", function(recipeID, done)
    refreshDetails()
    done = num(done) or 0
    if done <= 0 then return end
    for _, v in ipairs(views) do
        if v.root:IsVisible() then
            local row = call(Recipes(), "Recipe", me(), recipeID)
            local name = type(row) == "table" and row.name or "it"
            Pages.Toast(v.root, "Made " .. done .. TIMES .. name)
            break
        end
    end
end, "recipes craft stopped")
-- Craft buttons are off in combat; secure overlays are Takeover's business.
-- The two-press "Open <Profession>" confirm (Auction House open): the armed
-- button's look and, if the mouse is on it, its tooltip.
ns.Listen("ProfessionOpenConfirm", function()
    refreshDetails()
    for _, v in ipairs(views) do
        local b = v.openBtn
        if b and b:IsVisible() and GameTooltip:GetOwner() == b then ExecuteFrameScript(b, "OnEnter") end
    end
end, "recipes open confirm")
-- The read button's words and the Open tooltips follow the Auction House.
ns.Listen("AHOpened", Pages.RefreshViews, "recipes ah opened")
ns.Listen("AHClosed", Pages.RefreshViews, "recipes ah closed")
ns.On("PLAYER_REGEN_DISABLED", function() combatFlag = true; refreshDetails() end, "recipes combat")
ns.On("PLAYER_REGEN_ENABLED", function() combatFlag = false; refreshDetails() end, "recipes combat end")

ns.RegisterSlash("craft", function() ns.OpenPage("craft") end, "open the crafting pages")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("craftui", function(add)
    local rp = Window.GetPage and Window.GetPage("recipes")
    local mp = Window.GetPage and Window.GetPage("make")
    add("pages built: recipes %s, make %s; current page %s",
        tostring(rp and rp.built), tostring(mp and mp.built), tostring(Window.CurrentPage and Window.CurrentPage()))
    local char, skill = viewChar(), viewProf()
    add("view: %s / %s (%s), live %s, me %s", tostring(char), tostring(skill), profName(char, skill),
        tostring(isLive(char, skill)), tostring(isMe(char)))
    add("modules: Recipes %s, Cost %s, Queue %s, Takeover %s, Shopping %s, Compact %s",
        tostring(Recipes() ~= nil), tostring(Cost() ~= nil), tostring(Queue() ~= nil),
        tostring(Takeover() ~= nil), tostring(Shopping() ~= nil), tostring(Craft.Compact ~= nil))
    for i, v in ipairs(views) do
        add("view %d: visible %s, rows %s, selected %s, open wish %s, read button %s, combat %s", i,
            tostring(v.root:IsVisible()), tostring(v.total), tostring(v.selID),
            tostring(v.openBtn and v.openBtn.esOpenFor), tostring(v.readBtn ~= nil and v.readBtn:IsShown()),
            tostring(inCombat()))
    end
    add("sidebar cards: recipesOf %s (shown %s), queue card %s",
        tostring(side ~= nil), tostring(side and side:IsShown()), tostring(P.queue ~= nil))
    local comp = Craft.Compact
    if comp then
        add("compact window shown: %s", tostring(call(comp, "IsShown")))
    end
    local f = filters()
    add("filters: can %s, skillUp %s, profit %s, fav %s",
        tostring(f.can), tostring(f.skillUp), tostring(f.profit), tostring(f.fav))
    call(Craft.Make, "Probe", add)
end)
