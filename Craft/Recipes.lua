-- EmberSoul Coffers
-- Copyright (C) 2026 ExGadris
--
-- This program is free software: you can redistribute it and/or modify it
-- under the terms of the GNU General Public License as published by the Free
-- Software Foundation, either version 3 of the License, or (at your option)
-- any later version.
--
-- This program is distributed in the hope that it will be useful, but WITHOUT
-- ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
-- FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
-- more details.
--
-- You should have received a copy of the GNU General Public License along
-- with this program (the LICENSE file). If not, see
-- <https://www.gnu.org/licenses/>.
--
-- Craft/Recipes: the recipe cache and the crafting cost model.
--   * Skill bars for this character (GetProfessions / GetProfessionInfo) at
--     login and on SKILL_LINES_CHANGED.
--   * Recipe scan of this character's own live trade skill (never linked,
--     guild or NPC views): on TRADE_SKILL_LIST_UPDATE once
--     IsDataSourceChanging() is false, debounced, "show learned" switched on
--     first, spread over frames, then one swap of that skill line's tables.
--   * Alts are read-only: only the logged-in character's table is written.
--   * Vendor buy prices seen at merchants (db.vendor).
--   * Crafted output booked to the cost basis.
--   * ns.Craft.Cost: reagent price = min(AH usual, vendor, own craft cost one
--     level deep), craft cost, profit after the AH cut, can make, missing.
--   * The shared view (ns.Craft.ViewChar / ViewProf / SetView / IsMe).
--   * Tooltip line "Used in N of your recipes", prune keep-check, probe.
--
-- Each saved profession also keeps scanSkill (its rank at the last scan)
-- and needsRead (a recipe learned while closed), for Recipes.NeedsRead.
-- Signals fired: RecipesScanned(skillLineID) (every saved scan),
-- RecipesUpdated(charKey, skillLineID|nil),
-- ProfessionOpened(skillLineID), ProfessionClosed(skillLineID),
-- VendorPricesUpdated(), CraftCostsChanged(), CraftViewChanged(charKey, skillLineID).

local ADDON, ns = ...

local Craft = ns.Craft
Craft.Recipes = Craft.Recipes or {}
Craft.Cost = Craft.Cost or {}
local Recipes, Cost = Craft.Recipes, Craft.Cost
local Data, Prices, Inv = ns.Data, ns.Prices, ns.Inv

local floor, max = math.floor, math.max
local SCAN_PER_FRAME = 20
local SETTLE_DELAY = 0.3
local LEARNED_WAIT = 1.0

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

-- A plain number, or nil (secret values and other types drop out).
local function num(v)
    if ns.IsSecret(v) then return nil end
    if type(v) == "number" then return v end
    return nil
end

local function str(v)
    if ns.IsSecret(v) then return nil end
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

local function isTrue(v)
    if ns.IsSecret(v) then return false end
    return v == true
end

-- pcall a C_TradeSkillUI function by name: ok, results... (ok false when absent).
local function tsCall(name, ...)
    local api = C_TradeSkillUI
    local fn = api and api[name]
    if type(fn) ~= "function" then return false end
    return pcall(fn, ...)
end

local function packN(...) return select("#", ...), { ... } end

local function countKeys(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
end

local function marketOK(c)
    local market = Data.MarketKey()
    return c.market == nil or market == nil or c.market == market
end

local function charTable(charKey)
    local db = Data.db
    if not db or type(db.chars) ~= "table" or not charKey then return nil end
    local c = db.chars[charKey]
    return type(c) == "table" and c or nil
end

-- This character's prof table; create = true makes it (only when we may write).
local function myProfs(create)
    if create and not Data.CanWrite() then create = false end
    local c = Data.Char(create)
    if not c then return nil end
    if type(c.prof) ~= "table" then
        if not create then return nil end
        c.prof = {}
    end
    return c.prof
end

function Craft.IsMe(charKey)
    return charKey ~= nil and charKey == Data.CharKey()
end

---------------------------------------------------------------------------
-- Live trade skill state
---------------------------------------------------------------------------

local S = {
    open = false,          -- TRADE_SKILL_SHOW seen, TRADE_SKILL_CLOSE not yet
    foreign = false,       -- the open view is linked, guild or NPC
    live = nil,            -- skillLineID of this character's own open trade skill
    child = nil,           -- its child (expansion) professionID, for IsRecipeInSkillLine
    liveName = nil,
    ready = false,         -- data settled for `live`
    learnedForced = false, -- SetShowLearned(true) already called this open
    scan = nil,            -- ns.Spread handle
    token = 0,
    state = "idle",        -- "idle" | "waiting" | "scanning"
    lastScan = nil,        -- probe facts (T20)
    idKept = {},           -- scanned lines kept though not on the skill bars (T20)
    lastCrafted = nil,     -- probe facts (T22)
    diffSeen = {},         -- relativeDifficulty values seen (T22)
    t23 = { qualities = 0, salvage = 0, operation = 0, concentration = 0 },
    commits = 0,           -- scans saved this session (Takeover's quiet read)
}

local function isChanging()
    local ok, v = tsCall("IsDataSourceChanging")
    return ok and isTrue(v)
end

local function isForeign()
    local okL, linked = tsCall("IsTradeSkillLinked")
    if okL and isTrue(linked) then return true end
    local okG, guild = tsCall("IsTradeSkillGuild")
    if okG and isTrue(guild) then return true end
    local okN, npc = tsCall("IsNPCCrafting")
    if okN and isTrue(npc) then return true end
    return false
end

-- The open trade skill: skillLineID (the id GetProfessionInfo's 7th return
-- uses, as the Camelot ProfessionsFrame compares it), child id, name.
local function liveInfo()
    local ok, info = tsCall("GetChildProfessionInfo")
    if not ok or type(info) ~= "table" or not num(info.professionID) or info.professionID == 0 then
        ok, info = tsCall("GetBaseProfessionInfo")
        if not ok or type(info) ~= "table" then return nil end
    end
    local child = num(info.professionID)
    local line = num(info.parentProfessionID) or child
    if not line or line == 0 then return nil end
    return line, child, str(info.parentProfessionName) or str(info.professionName)
end

-- Filters other than "show learned" that hide learned recipes. While one is
-- on, a scan only adds and updates rows (never removes any).
local NARROW = { "GetOnlyShowMakeableRecipes", "GetOnlyShowSkillUpRecipes", "GetOnlyShowFirstCraftRecipes",
                 "AreAnyInventorySlotsFiltered", "AnyRecipeCategoriesFiltered" }
local function filtersNarrowed()
    for _, name in ipairs(NARROW) do
        local ok, v = tsCall(name)
        if ok and isTrue(v) then return true end
    end
    local ok, text = tsCall("GetRecipeItemNameFilter")
    if ok and str(text) then return true end
    if C_PetJournal and type(C_PetJournal.GetNumPetSources) == "function" then
        local okN, n = pcall(C_PetJournal.GetNumPetSources)
        n = okN and num(n) or 0
        for i = 1, n do
            local okF, filtered = tsCall("IsRecipeSourceTypeFiltered", i)
            if okF and isTrue(filtered) then return true end
        end
    end
    return false
end

---------------------------------------------------------------------------
-- Skill bars (this character)
---------------------------------------------------------------------------

local BAR_FIELDS = { "name", "icon", "skill", "max", "spellID", "craftUI" }

local function professionIndices()
    if type(GetProfessions) ~= "function" then return nil end
    local n, t = packN(pcall(GetProfessions))
    if not t[1] then return nil end
    local out = {}
    for i = 2, n do
        local idx = num(t[i])
        if idx then out[#out + 1] = idx end
    end
    return out
end

-- One profession: { id, name, icon, skill, max, spellID, craftUI } or nil.
-- Secret values drop that field. UNVERIFIED (T24)
local function readProfession(index)
    if type(GetProfessionInfo) ~= "function" then return nil end
    local ok, name, icon, rank, maxRank, _, spellOffset, skillLine = pcall(GetProfessionInfo, index)
    if not ok then return nil end
    local id = num(skillLine)
    if not id or id == 0 then return nil end
    local e = { id = id, name = str(name), skill = num(rank), max = num(maxRank) }
    if not ns.IsSecret(icon) and (type(icon) == "number" or type(icon) == "string") then e.icon = icon end
    spellOffset = num(spellOffset)
    if spellOffset and C_SpellBook and type(C_SpellBook.GetSpellBookItemInfo) == "function"
        and Enum and Enum.SpellBookSpellBank then
        local okS, sb = pcall(C_SpellBook.GetSpellBookItemInfo, spellOffset + 1, Enum.SpellBookSpellBank.Player)
        if okS and type(sb) == "table" then e.spellID = num(sb.spellID) end
    end
    if e.spellID then
        local okC, can = tsCall("CanTradeSkillShowCraftingUI", e.spellID) -- UNVERIFIED (T19)
        if okC and not ns.IsSecret(can) and type(can) == "boolean" then e.craftUI = can end
    end
    return e
end

local function refreshSkillBars()
    if not Data.CanWrite() then return end
    local idx = professionIndices()
    if not idx then return end
    local profs = myProfs(true)
    if not profs then return end
    local seen, seenNames, readAll, changed = {}, {}, true, false
    for _, i in ipairs(idx) do
        local e = readProfession(i)
        if e and e.name then
            seen[e.id] = true
            seenNames[e.name] = true
            local p = profs[e.id]
            if type(p) ~= "table" then
                p = {}
                profs[e.id] = p
                changed = true
            end
            for _, k in ipairs(BAR_FIELDS) do
                local v = e[k]
                if v ~= nil and p[k] ~= v then
                    p[k] = v
                    changed = true
                end
            end
            -- The live, settled profession is re-scanned on every list update,
            -- so a skill-up while it is open needs no read at the next login.
            if e.id == S.live and S.ready and not S.foreign and p.scannedAt then
                p.scanSkill = p.skill
            end
        else
            readAll = false
        end
    end
    -- Abandoned professions go, but only when every profession read cleanly,
    -- and never the one that is open right now. A scanned entry whose name
    -- is still on the skill bars stays even when its id is not there: the
    -- scan's skill-line id may differ from GetProfessionInfo's (T20), and
    -- dropping it would lose its saved recipes.
    if readAll and #idx > 0 then
        for id, p in pairs(profs) do
            if not seen[id] and id ~= S.live then
                local scanned = type(p) == "table" and type(p.recipes) == "table" and next(p.recipes) ~= nil
                    and p.scannedAt ~= nil
                if scanned and p.name and seenNames[p.name] then
                    S.idKept[id] = p.name
                else
                    profs[id] = nil
                    changed = true
                end
            end
        end
    end
    if changed then ns.Fire("RecipesUpdated", Data.CharKey(), nil) end
end

---------------------------------------------------------------------------
-- Recipe reads
---------------------------------------------------------------------------

local function readCategory(id, cats, depth)
    if not id or cats[id] or depth > 8 then return end
    local ok, info = tsCall("GetCategoryInfo", id) -- UNVERIFIED (T22): shape
    if not ok or type(info) ~= "table" then return end
    local parent = num(info.parentCategoryID)
    cats[id] = { name = str(info.name), parent = parent, order = num(info.uiOrder) }
    if parent and parent ~= id then readCategory(parent, cats, depth + 1) end
end

-- Slots the craft always consumes: Basic ones, plus any slot the schematic
-- marks required (a mandatory Modifying slot is priced at its cheapest
-- choice, like a basic one). Returns the reagent list and true when a
-- consumed slot cannot be priced from items (a currency slot, or no item
-- ids): the recipe's cost is then unknown rather than understated.
local function readReagents(slots)
    local out, unpriceable = {}, false
    if type(slots) ~= "table" then return out, unpriceable end
    local basic = (Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic) or 1
    local currency = (Enum and Enum.TradeskillSlotDataType and Enum.TradeskillSlotDataType.Currency) or 3
    for _, slot in ipairs(slots) do
        if type(slot) == "table" and (isTrue(slot.required) or num(slot.reagentType) == basic) then
            local ids = {}
            if type(slot.reagents) == "table" then
                for _, r in ipairs(slot.reagents) do
                    local id = type(r) == "table" and num(r.itemID)
                    if id and id > 0 then ids[#ids + 1] = id end
                end
            end
            local qty = num(slot.quantityRequired)
            if qty and qty > 0 then
                if num(slot.dataSlotType) == currency or #ids == 0 then
                    unpriceable = true
                else
                    out[#out + 1] = { ids = ids, qty = qty }
                end
            end
        end
    end
    return out, unpriceable
end

local function inSkillLine(id, line, child)
    local api = C_TradeSkillUI
    if not api or type(api.IsRecipeInSkillLine) ~= "function" then return true end
    if child then
        local ok, v = pcall(api.IsRecipeInSkillLine, id, child)
        if ok and isTrue(v) then return true end
    end
    if line and line ~= child then
        local ok, v = pcall(api.IsRecipeInSkillLine, id, line)
        if ok and isTrue(v) then return true end
    end
    return false
end

-- One learned recipe as a cache row, plus whether it is in the skill line.
-- nil when not learned or unreadable.
local function readRecipe(id, line, child, cats)
    local ok, info = tsCall("GetRecipeInfo", id) -- UNVERIFIED (T22): fields filled
    if not ok or type(info) ~= "table" or not isTrue(info.learned) then return nil end
    local name = str(info.name)
    if not name then return nil end
    local row = { name = name, icon = num(info.icon), cat = num(info.categoryID), learned = true,
                  fav = isTrue(info.favorite) }
    local d = num(info.relativeDifficulty)
    if d then
        row.difficulty = d
        S.diffSeen[d] = (S.diffSeen[d] or 0) + 1
    end
    if isTrue(info.supportsQualities) then S.t23.qualities = S.t23.qualities + 1 end   -- T23, ignored
    if isTrue(info.isSalvageRecipe) then S.t23.salvage = S.t23.salvage + 1 end         -- T23, ignored
    local enchant = isTrue(info.isEnchantingRecipe)

    local okS, sch = tsCall("GetRecipeSchematic", id, false) -- UNVERIFIED (T20)
    if okS and type(sch) == "table" then
        local enchantType = (Enum and Enum.TradeskillRecipeType and Enum.TradeskillRecipeType.Enchant) or 3
        if num(sch.recipeType) == enchantType then enchant = true end
        if isTrue(sch.hasCraftingOperationInfo) then S.t23.operation = S.t23.operation + 1 end -- T23
        if not row.icon then row.icon = num(sch.icon) end
        if not enchant then
            row.out = num(sch.outputItemID)
            local qMin = num(sch.quantityMin) or 1
            if qMin < 1 then qMin = 1 end
            local qMax = num(sch.quantityMax) or qMin
            if qMax < qMin then qMax = qMin end
            row.qMin, row.qMax = qMin, qMax
        end
        local reagents, unpriceable = readReagents(sch.reagentSlotSchematics)
        row.reagents = reagents
        if unpriceable then row.unpriceable = true end
    else
        row.reagents = {}
    end
    if enchant then
        row.enchant = true
        row.out = nil
    end

    -- UNVERIFIED (T22): cooldown, isDayCooldown, charges, maxCharges (seconds).
    local okC, cd, _, charges = tsCall("GetRecipeCooldown", id)
    if okC then
        cd, charges = num(cd), num(charges)
        if cd and cd > 0 and not (charges and charges > 0) then row.cdExpiry = time() + floor(cd + 0.5) end
    end

    if row.cat and cats then readCategory(row.cat, cats, 0) end
    return row, inSkillLine(id, line, child)
end

---------------------------------------------------------------------------
-- Scan
---------------------------------------------------------------------------

local function cancelScan()
    if S.scan then S.scan:Cancel() end
    S.scan = nil
    S.token = S.token + 1
end

local CD_TOLERANCE = 5 -- seconds; cdExpiry is time() + cooldown on every read

local function sameReagents(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    if #a ~= #b then return false end
    for i = 1, #a do
        local x, y = a[i], b[i]
        if type(x) ~= "table" or type(y) ~= "table" or x.qty ~= y.qty then return false end
        if type(x.ids) ~= "table" or type(y.ids) ~= "table" or #x.ids ~= #y.ids then return false end
        for j = 1, #x.ids do
            if x.ids[j] ~= y.ids[j] then return false end
        end
    end
    return true
end

local ROW_FIELDS = { "name", "icon", "cat", "fav", "difficulty", "out", "qMin", "qMax", "enchant", "unpriceable" }

local function sameRow(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for _, k in ipairs(ROW_FIELDS) do
        if a[k] ~= b[k] then return false end
    end
    if (a.cdExpiry == nil) ~= (b.cdExpiry == nil) then return false end
    if a.cdExpiry and math.abs(a.cdExpiry - b.cdExpiry) > CD_TOLERANCE then return false end
    return sameReagents(a.reagents, b.reagents)
end

-- True when a full scan found exactly what is saved already.
local function sameScan(p, rows, cats)
    if type(p.recipes) ~= "table" or type(p.categories) ~= "table" then return false end
    if countKeys(p.categories) ~= countKeys(cats) then return false end
    local n = 0
    for id, r in pairs(rows) do
        n = n + 1
        if not sameRow(r, p.recipes[id]) then return false end
    end
    return n == countKeys(p.recipes)
end

-- Puts a finished scan into this character's cache in one step. A full scan
-- that changed nothing only stamps scannedAt (no RecipesUpdated).
local function commit(line, rows, cats, merge)
    if not Data.CanWrite() then return end
    local profs = myProfs(true)
    if not profs then return end
    local p = profs[line]
    if type(p) ~= "table" then
        p = {}
        profs[line] = p
    end
    if not p.name then p.name = S.liveName end
    -- The rank this scan saw, so a later rank change asks for a new read
    -- (Takeover's quiet read); a recipe learned while closed is now in.
    -- RecipesScanned fires last, after everything is saved.
    p.scanSkill = p.skill
    p.needsRead = nil
    S.commits = S.commits + 1
    if merge then
        if type(p.recipes) ~= "table" then p.recipes = {} end
        if type(p.categories) ~= "table" then p.categories = {} end
        for id, r in pairs(rows) do p.recipes[id] = r end
        for id, c in pairs(cats) do p.categories[id] = c end
    else
        if sameScan(p, rows, cats) then
            p.scannedAt = time()
            ns.Fire("RecipesScanned", line)
            return
        end
        p.recipes = rows
        p.categories = cats
    end
    p.scannedAt = time()
    ns.Fire("RecipesUpdated", Data.CharKey(), line)
    ns.Fire("RecipesScanned", line)
end

local function startScan()
    if not S.ready or not S.live or not Data.CanWrite() then
        S.state = "idle"
        return
    end
    local ok, ids = tsCall("GetFilteredRecipeIDs") -- UNVERIFIED (T20): scope
    if not ok or type(ids) ~= "table" then
        S.state = "idle"
        return
    end
    cancelScan()
    local token = S.token
    local line, child = S.live, S.child
    local list = {}
    for i = 1, #ids do
        local id = num(ids[i])
        if id then list[#list + 1] = id end
    end
    local narrowed = filtersNarrowed()
    local inLine, other, cats = {}, {}, {}
    local stats = { at = time(), line = line, ids = #list, learned = 0, inLine = 0, narrowed = narrowed }
    S.state = "scanning"
    S.scan = ns.Spread(#list, SCAN_PER_FRAME, function(i)
        if token ~= S.token then return end
        local id = list[i]
        local row, isIn = readRecipe(id, line, child, cats)
        if row then
            stats.learned = stats.learned + 1
            if isIn then
                inLine[id] = row
                stats.inLine = stats.inLine + 1
            else
                other[id] = row
            end
        end
    end, function()
        if token ~= S.token then return end
        S.scan = nil
        S.state = "idle"
        local rows = inLine
        -- If the skill-line check kept nothing, the ids do not match on this
        -- client: keep every learned recipe instead (T20).
        if stats.inLine == 0 and stats.learned > 0 then
            rows = other
            stats.fallback = true
        end
        S.lastScan = stats
        -- An empty or filtered list never wipes what we saved before.
        commit(line, rows, cats, narrowed or stats.learned == 0)
    end, "recipe scan")
end

local function closeLive()
    local old = S.live
    cancelScan()
    S.live, S.child, S.liveName, S.ready, S.learnedForced = nil, nil, nil, false, false
    S.state = "idle"
    if old then ns.Fire("ProfessionClosed", old) end
end

local settleSoon

local function runActive()
    local Queue = ns.Craft.Queue
    local run = Queue and type(Queue.CurrentRun) == "function" and Queue.CurrentRun() or nil
    return type(run) == "table"
end

local function settle()
    if not S.open or isChanging() then return end
    if isForeign() then
        if S.live then closeLive() end
        S.foreign = true
        S.state = "idle"
        return
    end
    S.foreign = false
    local line, child, name = liveInfo()
    if not line then
        if S.live then closeLive() end
        S.state = "idle"
        return
    end
    if S.live ~= line then
        if S.live then closeLive() end
        S.live, S.ready, S.learnedForced = line, false, false
    end
    S.child = child
    local profs = myProfs(false)
    local p = profs and profs[line]
    S.liveName = (type(p) == "table" and p.name) or name
    -- Learned recipes first: switch the game's "show learned" filter on once
    -- per open, then wait for the list to rebuild.
    local okG, showLearned = tsCall("GetShowLearned")
    if okG and not ns.IsSecret(showLearned) and showLearned == false and not S.learnedForced then
        S.learnedForced = true
        tsCall("SetShowLearned", true)
        S.state = "waiting"
        ns.Debounce("recipes settle", LEARNED_WAIT, settle, "recipes settle")
        return
    end
    if not S.ready then
        S.ready = true
        refreshSkillBars()
        ns.Fire("ProfessionOpened", line)
    end
    -- Each craft updates the list; while our own run is going, wait for it
    -- to end and scan once.
    if runActive() then
        S.pendingScan = true
        S.state = "idle"
        return
    end
    S.pendingScan = false
    startScan()
end

settleSoon = function()
    if not S.open then return end
    if S.state ~= "scanning" then S.state = "waiting" end
    ns.Debounce("recipes settle", SETTLE_DELAY, settle, "recipes settle")
end

ns.On("TRADE_SKILL_SHOW", function()
    S.open = true
    S.foreign = false
    settleSoon()
end, "recipes show")

local function onListUpdate()
    if not S.open or isChanging() then return end
    settleSoon()
end
ns.On("TRADE_SKILL_LIST_UPDATE", onListUpdate, "recipes list")
ns.On("TRADE_SKILL_DATA_SOURCE_CHANGED", onListUpdate, "recipes source")

ns.On("TRADE_SKILL_CLOSE", function()
    S.open = false
    S.foreign = false
    S.pendingScan = false
    closeLive()
end, "recipes close")

ns.Listen("CraftStopped", function()
    if S.pendingScan then
        S.pendingScan = false
        settleSoon()
    end
end, "recipes after run")

ns.On("SKILL_LINES_CHANGED", function()
    ns.Debounce("recipes skills", 1, refreshSkillBars, "recipes skills")
end, "recipes skills")

ns.Listen("PlayerReady", function() refreshSkillBars() end, "recipes ready")
ns.Listen("SetupDone", function() refreshSkillBars() end, "recipes setup")

---------------------------------------------------------------------------
-- Single-row updates: favourites and newly learned recipes
---------------------------------------------------------------------------

-- This character's cached row and skill line for a recipe.
local function myRow(recipeID)
    local profs = myProfs(false)
    if not profs then return nil end
    for line, p in pairs(profs) do
        if type(p) == "table" and type(p.recipes) == "table" and p.recipes[recipeID] then
            return p.recipes[recipeID], line
        end
    end
    return nil
end

ns.On("TRADE_SKILL_FAVORITES_CHANGED", function(_, isFavorite, recipeID)
    recipeID = num(recipeID)
    if not recipeID or not Data.CanWrite() then return end
    local row, line = myRow(recipeID)
    if not row then return end
    local fav = isTrue(isFavorite)
    if row.fav ~= fav then
        row.fav = fav
        ns.Fire("RecipesUpdated", Data.CharKey(), line)
    end
end, "recipes favourite")

ns.On("NEW_RECIPE_LEARNED", function(_, recipeID)
    recipeID = num(recipeID)
    if not recipeID or not Data.CanWrite() then return end
    -- Which profession: the game's answer, else the open one. Learned at a
    -- trainer with the profession closed, the row may not read (T20); then
    -- the next scan picks it up.
    local line, child
    local ok, info = tsCall("GetProfessionInfoByRecipeID", recipeID)
    if ok and type(info) == "table" then
        child = num(info.professionID)
        line = num(info.parentProfessionID) or child
    end
    if not line or line == 0 then
        if not (S.ready and S.live) then return end
        line, child = S.live, S.child
    end
    local profs = myProfs(true)
    local p = profs and profs[line]
    if type(p) ~= "table" or type(p.recipes) ~= "table" then return end
    if type(p.categories) ~= "table" then p.categories = {} end
    local row, isIn = readRecipe(recipeID, line, child, p.categories)
    if not row or not isIn then
        -- Not readable with the profession closed: the next quiet read gets it.
        if not (S.ready and S.live == line) then p.needsRead = true end
        return
    end
    p.recipes[recipeID] = row
    ns.Fire("RecipesUpdated", Data.CharKey(), line)
end, "recipes learned")

---------------------------------------------------------------------------
-- Index over this market's cached recipes (outputs and reagents)
---------------------------------------------------------------------------

local index = nil -- { out = { [itemID] = { entries } }, used = { [itemID] = n } }

local function getIndex()
    if index then return index end
    local out, usedSet, used = {}, {}, {}
    local db = Data.db
    if not db or type(db.chars) ~= "table" then return { out = out, used = used } end -- not cached
    do
        for charKey, c in pairs(db.chars) do
            if type(c) == "table" and type(c.prof) == "table" and marketOK(c) then
                for line, p in pairs(c.prof) do
                    if type(p) == "table" and type(p.recipes) == "table" then
                        for rid, row in pairs(p.recipes) do
                            if type(row) == "table" then
                                if row.out and not row.enchant then
                                    local list = out[row.out]
                                    if not list then
                                        list = {}
                                        out[row.out] = list
                                    end
                                    list[#list + 1] = { charKey = charKey, skillLineID = line, recipeID = rid, row = row }
                                end
                                if type(row.reagents) == "table" then
                                    for _, slot in ipairs(row.reagents) do
                                        if type(slot) == "table" and type(slot.ids) == "table" then
                                            for _, iid in ipairs(slot.ids) do
                                                local set = usedSet[iid]
                                                if not set then
                                                    set = {}
                                                    usedSet[iid] = set
                                                end
                                                if not set[rid] then
                                                    set[rid] = true
                                                    used[iid] = (used[iid] or 0) + 1
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    index = { out = out, used = used }
    return index
end

---------------------------------------------------------------------------
-- Recipes API (read-only unless said)
---------------------------------------------------------------------------

function Recipes.Live()
    if not S.live then return nil end
    return { skillLineID = S.live, name = S.liveName, ready = S.ready }
end

function Recipes.LiveForeign()
    return S.open and S.foreign or false
end

function Recipes.IsLive(skillLineID)
    return S.ready and S.live ~= nil and S.live == skillLineID
end

function Recipes.ScanState()
    return S.state
end

-- A trade skill (any view) is open now.
function Recipes.TradeSkillOpen()
    return S.open and true or false
end

-- Scans saved this session.
function Recipes.ScanCount()
    return S.commits
end

-- Why this character's profession should be read again, or nil:
-- "new" (never saved), "learned" (a recipe learned while it was closed),
-- "rank" (its skill changed since the last read).
function Recipes.NeedsRead(skillLineID)
    local profs = myProfs(false)
    local p = profs and profs[skillLineID]
    if type(p) ~= "table" or not p.scannedAt then return "new" end
    if p.needsRead then return "learned" end
    if p.skill and p.scanSkill ~= p.skill then return "rank" end
    return nil
end

-- True when recipeID belongs to this character's live, settled trade skill.
local function isLiveRecipe(recipeID)
    if not S.ready or not S.live then return false end
    local profs = myProfs(false)
    local p = profs and profs[S.live]
    if type(p) == "table" and type(p.recipes) == "table" and p.recipes[recipeID] then return true end
    return inSkillLine(recipeID, S.live, S.child)
end

function Recipes.Characters()
    local out = {}
    local db = Data.db
    local me = Data.CharKey()
    local haveMe = false
    if db and type(db.chars) == "table" then
        for key, c in pairs(db.chars) do
            if type(c) == "table" and marketOK(c)
                and (key == me or (type(c.prof) == "table" and next(c.prof) ~= nil)) then
                out[#out + 1] = { charKey = key, name = c.name or key:match("^[^%-]+") or key,
                                  class = c.class, isMe = key == me }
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
        if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
        return a.charKey < b.charKey
    end)
    return out
end

function Recipes.Professions(charKey)
    local out = {}
    local c = charTable(charKey)
    if not c or type(c.prof) ~= "table" then return out end
    for line, p in pairs(c.prof) do
        if type(p) == "table" then
            out[#out + 1] = { skillLineID = line, name = p.name, icon = p.icon, skill = p.skill, max = p.max,
                              spellID = p.spellID, craftUI = p.craftUI, scannedAt = p.scannedAt,
                              count = countKeys(p.recipes) }
        end
    end
    table.sort(out, function(a, b)
        local ca, cb = a.craftUI ~= false, b.craftUI ~= false
        if ca ~= cb then return ca end
        local na, nb = tostring(a.name or ""), tostring(b.name or "")
        if na ~= nb then return na < nb end
        return a.skillLineID < b.skillLineID
    end)
    return out
end

function Recipes.Get(charKey, skillLineID)
    local c = charTable(charKey)
    local p = c and type(c.prof) == "table" and c.prof[skillLineID]
    return type(p) == "table" and p or nil
end

function Recipes.List(charKey, skillLineID)
    local out = {}
    local p = Recipes.Get(charKey, skillLineID)
    if not p or type(p.recipes) ~= "table" then return out end
    local cats = type(p.categories) == "table" and p.categories or {}
    for rid, row in pairs(p.recipes) do
        if type(row) == "table" then
            local cat = row.cat and cats[row.cat]
            out[#out + 1] = { recipeID = rid, row = row,
                              catName = type(cat) == "table" and cat.name or nil,
                              catOrder = type(cat) == "table" and cat.order or nil }
        end
    end
    table.sort(out, function(a, b)
        local oa, ob = a.catOrder or 1e9, b.catOrder or 1e9
        if oa ~= ob then return oa < ob end
        local ca, cb = a.catName or "", b.catName or ""
        if ca ~= cb then return ca < cb end
        local na, nb = a.row.name or "", b.row.name or ""
        if na ~= nb then return na < nb end
        return a.recipeID < b.recipeID
    end)
    return out
end

function Recipes.Recipe(charKey, recipeID)
    recipeID = tonumber(recipeID)
    local c = charTable(charKey)
    if not recipeID or not c or type(c.prof) ~= "table" then return nil end
    for line, p in pairs(c.prof) do
        if type(p) == "table" and type(p.recipes) == "table" then
            local row = p.recipes[recipeID]
            if type(row) == "table" then return row, line end
        end
    end
    return nil
end

function Recipes.FindByOutput(itemID)
    local list = getIndex().out[tonumber(itemID) or 0]
    local out = {}
    if list then for i = 1, #list do out[i] = list[i] end end
    return out
end

function Recipes.UsedIn(itemID)
    return getIndex().used[tonumber(itemID) or 0] or 0
end

function Recipes.CooldownLeft(row)
    if type(row) ~= "table" or not row.cdExpiry then return nil end
    return max(0, row.cdExpiry - time())
end

-- Colours from the game's own difficulty globals so they match its list.
local DIFF_GLOBALS = { [0] = "DIFFICULT_DIFFICULTY_COLOR", [1] = "FAIR_DIFFICULTY_COLOR",
                       [2] = "EASY_DIFFICULTY_COLOR", [3] = "TRIVIAL_DIFFICULTY_COLOR" }
local DIFF_FALLBACK = { [0] = { 1, 0.5, 0.25 }, [1] = { 1, 1, 0 }, [2] = { 0.25, 0.75, 0.25 }, [3] = { 0.5, 0.5, 0.5 } }

function Recipes.DifficultyColor(d)
    local name = d and DIFF_GLOBALS[d]
    if not name then
        local r, g, b = ns.Theme.Color("textDim")
        return r, g, b
    end
    local c = _G[name]
    if type(c) == "table" and type(c.r) == "number" then return c.r, c.g, c.b end
    local f = DIFF_FALLBACK[d]
    return f[1], f[2], f[3]
end

local DIFF_NOTES = {
    [0] = "Orange: every craft gives a skill point",
    [1] = "Yellow: good chance of a skill point",
    [2] = "Green: a small chance",
}
function Recipes.DifficultyNote(d)
    return d and DIFF_NOTES[d] or nil
end

function Recipes.CraftableNow(recipeID)
    recipeID = tonumber(recipeID)
    if not recipeID or not isLiveRecipe(recipeID) then return nil end
    local ok, n = tsCall("GetCraftableCount", recipeID)
    n = ok and num(n)
    if not n then return nil end
    return floor(n)
end

function Recipes.CanCreateMultiple(recipeID)
    recipeID = tonumber(recipeID)
    if not recipeID or not isLiveRecipe(recipeID) then return false end
    local ok, info = tsCall("GetRecipeInfo", recipeID)
    if not ok or type(info) ~= "table" or ns.IsSecret(info.canCreateMultiple) then return false end
    if info.canCreateMultiple == false then return false end
    local okN, none = tsCall("HasNoReagentCost", recipeID)
    if okN and isTrue(none) then return false end
    return true
end

-- Own character with that profession live only (T22).
function Recipes.SetFavorite(recipeID, on)
    recipeID = tonumber(recipeID)
    if not recipeID or not Data.CanWrite() then return false end
    local row, line = myRow(recipeID)
    if not row or not Recipes.IsLive(line) then return false end
    local ok = tsCall("SetRecipeFavorite", recipeID, on and true or false) -- UNVERIFIED (T22)
    if not ok then return false end
    local fav = on and true or false
    if row.fav ~= fav then
        row.fav = fav
        ns.Fire("RecipesUpdated", Data.CharKey(), line)
    end
    return true
end

function Recipes.ProfessionName(skillLineID)
    if not skillLineID then return nil end
    if skillLineID == S.live and S.liveName then return S.liveName end
    local db = Data.db
    if not db or type(db.chars) ~= "table" then return nil end
    for _, c in pairs(db.chars) do
        local p = type(c) == "table" and type(c.prof) == "table" and c.prof[skillLineID]
        if type(p) == "table" and p.name then return p.name end
    end
    return nil
end

---------------------------------------------------------------------------
-- Shared view (both craft pages and the compact window)
---------------------------------------------------------------------------

local view = { char = nil, prof = nil, checked = false }

local function pickProf(charKey, want)
    local list = Recipes.Professions(charKey)
    if want then
        for _, p in ipairs(list) do
            if p.skillLineID == want then return want end
        end
    end
    for _, p in ipairs(list) do
        if p.craftUI ~= false and p.count > 0 then return p.skillLineID end
    end
    for _, p in ipairs(list) do
        if p.craftUI ~= false then return p.skillLineID end
    end
    return nil
end

function Craft.ViewChar()
    return view.char or Data.CharKey()
end

function Craft.ViewProf()
    local c = Craft.ViewChar()
    if not c then return nil end
    if not view.checked then
        view.prof = pickProf(c, view.prof)
        view.checked = true
    end
    return view.prof
end

-- Either may be nil (= keep). Not saved.
function Craft.SetView(charKey, skillLineID)
    local oldC, oldP = Craft.ViewChar(), Craft.ViewProf()
    local c = charKey or oldC
    local p
    if skillLineID then
        p = skillLineID
    else
        p = c and pickProf(c, oldP) or nil
    end
    view.char, view.prof, view.checked = c, p, true
    if c ~= oldC or p ~= oldP then ns.Fire("CraftViewChanged", c, p) end
    return c, p
end

---------------------------------------------------------------------------
-- Vendor prices
---------------------------------------------------------------------------

local function merchantItemID(i)
    if type(GetMerchantItemID) == "function" then
        local ok, id = pcall(GetMerchantItemID, i)
        id = ok and num(id)
        if id and id > 0 then return id end
    end
    if type(GetMerchantItemLink) == "function" then
        local ok, link = pcall(GetMerchantItemLink, i)
        link = ok and str(link)
        local id = link and tonumber(link:match("item:(%d+)"))
        if id and id > 0 then return id end
    end
    return nil
end

local function captureMerchant()
    if not Data.CanWrite() or type(GetMerchantNumItems) ~= "function"
        or not C_MerchantFrame or type(C_MerchantFrame.GetItemInfo) ~= "function" then return end
    local okN, n = pcall(GetMerchantNumItems)
    n = okN and num(n)
    if not n or n <= 0 then return end
    local db = Data.db
    if type(db.vendor) ~= "table" then db.vendor = {} end
    local changed = false
    for i = 1, n do
        local ok, info = pcall(C_MerchantFrame.GetItemInfo, i)
        if ok and type(info) == "table" and not isTrue(info.hasExtendedCost) and not num(info.currencyID) then
            local price, stack = num(info.price), num(info.stackCount)
            local id = price and price > 0 and merchantItemID(i)
            if id then
                local each = floor(price / max(1, stack or 1))
                if each > 0 and db.vendor[id] ~= each then
                    db.vendor[id] = each
                    changed = true
                end
            end
        end
    end
    if changed then ns.Fire("VendorPricesUpdated") end
end

local function onMerchant()
    ns.Debounce("recipes vendor", 0.5, captureMerchant, "vendor prices")
end
ns.On("MERCHANT_SHOW", onMerchant, "vendor show")
ns.On("MERCHANT_UPDATE", onMerchant, "vendor update")

---------------------------------------------------------------------------
-- Cost model (ns.Craft.Cost)
---------------------------------------------------------------------------

local cache = { recipe = {}, rows = {}, est = {}, craft = {}, unit = {} }

local function dropCosts()
    cache.recipe, cache.rows, cache.est, cache.craft, cache.unit = {}, {}, {}, {}, {}
end

local function costsChanged()
    dropCosts()
    ns.Debounce("craft costs", 0.2, function() ns.Fire("CraftCostsChanged") end, "craft costs")
end

function Cost.Cut()
    return (tonumber(Data.Get("ahCutPct")) or 5) / 100
end

function Cost.CutMeasured()
    return Data.Get("ahCutMeasured") == true
end

function Cost.VendorPrice(itemID)
    local db = Data.db
    local v = db and type(db.vendor) == "table" and db.vendor[tonumber(itemID) or 0]
    if type(v) == "number" and v > 0 then return v end
    return nil
end

local function usual(itemID)
    local v = Prices.GetUsual and Prices.GetUsual(itemID)
    v = num(v)
    if v and v > 0 then return floor(v) end
    return nil
end

-- Lower of the AH usual price and the vendor price; ties go to the vendor.
function Cost.BasePrice(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local ah = usual(itemID)
    local v = Cost.VendorPrice(itemID)
    if v and (not ah or v <= ah) then return v, "vendor" end
    if ah then return ah, "ah" end
    return nil
end

local function yieldOf(row)
    local qMin = tonumber(row.qMin) or 1
    local qMax = tonumber(row.qMax) or qMin
    local y = (qMin + qMax) / 2
    if y <= 0 then y = 1 end
    return y
end

-- Cheapest base price among a slot's interchangeable ids.
local function slotBase(slot)
    local best
    for _, id in ipairs(slot.ids) do
        local p = Cost.BasePrice(id)
        if p and (not best or p < best) then best = p end
    end
    return best
end

-- Cheapest craft price over every cached recipe making itemID, using base
-- prices only (one level deep). copper each, recipeID, charKey.
function Cost.CraftPrice(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local c = cache.craft[itemID]
    if c == nil then
        c = false
        for _, e in ipairs(Recipes.FindByOutput(itemID)) do
            local row = e.row
            if not row.enchant and not row.unpriceable and type(row.reagents) == "table" and #row.reagents > 0 then
                local sum, priced = 0, true
                for _, slot in ipairs(row.reagents) do
                    local p = type(slot) == "table" and type(slot.ids) == "table" and slotBase(slot)
                    if not p then
                        priced = false
                        break
                    end
                    sum = sum + p * (tonumber(slot.qty) or 1)
                end
                if priced then
                    local each = floor(sum / yieldOf(row))
                    if not c or each < c[1] then c = { each, e.recipeID, e.charKey } end
                end
            end
        end
        cache.craft[itemID] = c
    end
    if c then return c[1], c[2], c[3] end
    return nil
end

-- Min of base and craft price. Ties prefer vendor, then ah, then craft.
function Cost.UnitPrice(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local u = cache.unit[itemID]
    if u == nil then
        u = false
        local base, src = Cost.BasePrice(itemID)
        local craft = Cost.CraftPrice(itemID)
        if craft and (not base or craft < base) then
            u = { craft, "craft" }
        elseif base then
            u = { base, src }
        end
        cache.unit[itemID] = u
    end
    if u then return u[1], u[2] end
    return nil
end

-- The cheapest priced id in a slot: itemID, unit, source (first id, nil, nil
-- when none is priced).
local function pickSlot(slot)
    local bestID, bestP, bestSrc
    for _, id in ipairs(slot.ids) do
        local p, src = Cost.UnitPrice(id)
        if p and (not bestP or p < bestP) then bestID, bestP, bestSrc = id, p, src end
    end
    if bestID then return bestID, bestP, bestSrc end
    return slot.ids[1], nil, nil
end

-- Crafter's own count: this character live (bags + bank), an alt from its
-- saved inventory (bags + bank).
function Cost.Have(itemID, charKey)
    itemID = tonumber(itemID)
    if not itemID then return 0 end
    if not charKey or Craft.IsMe(charKey) then
        if type(Inv.GetOwned) ~= "function" then return 0 end
        local _, d = Inv.GetOwned(itemID)
        if type(d) ~= "table" then return 0 end
        return (tonumber(d.bags) or 0) + (tonumber(d.bank) or 0)
    end
    local c = charTable(charKey)
    local inv = c and c.inv
    if type(inv) ~= "table" then return 0 end
    local n = 0
    if type(inv.bags) == "table" then n = n + (tonumber(inv.bags[itemID]) or 0) end
    if type(inv.bank) == "table" then n = n + (tonumber(inv.bank[itemID]) or 0) end
    return n
end

-- Everything on this market: bags, banks and alts.
function Cost.HaveAll(itemID)
    if type(Inv.GetOwned) ~= "function" then return 0 end
    local total = Inv.GetOwned(itemID)
    return tonumber(total) or 0
end

local function estimateCanMake(charKey, row)
    if row.unpriceable or type(row.reagents) ~= "table" or #row.reagents == 0 then return nil end
    local best
    for _, slot in ipairs(row.reagents) do
        if type(slot) == "table" and type(slot.ids) == "table" then
            local have = 0
            for _, id in ipairs(slot.ids) do have = have + Cost.Have(id, charKey) end
            local n = floor(have / max(1, tonumber(slot.qty) or 1))
            if not best or n < best then best = n end
        end
    end
    return best
end

-- n, estimated. Live (own character, profession open): GetCraftableCount.
-- Otherwise from the crafter's bags and bank ("~"). 0 while on cooldown.
function Cost.CanMake(charKey, recipeID)
    recipeID = tonumber(recipeID)
    local row = Recipes.Recipe(charKey, recipeID)
    if not row then return nil end
    local live = Craft.IsMe(charKey) and isLiveRecipe(recipeID)
    local left = Recipes.CooldownLeft(row)
    if left and left > 0 then return 0, not live end
    if live then
        local n = Recipes.CraftableNow(recipeID)
        if n then return n, false end
    end
    return estimateCanMake(charKey, row), true
end

local function buildRecipe(charKey, recipeID)
    local row, line = Recipes.Recipe(charKey, recipeID)
    if not row then return nil end
    local t = { recipeID = recipeID, charKey = charKey, skillLineID = line, name = row.name,
                enchant = row.enchant and true or false, reagents = {}, unpriced = {} }
    -- A consumed slot we cannot price (currency, no item ids): cost unknown.
    local cost, priced = 0, not row.unpriceable
    if type(row.reagents) == "table" then
        for _, slot in ipairs(row.reagents) do
            if type(slot) == "table" and type(slot.ids) == "table" and #slot.ids > 0 then
                local qty = tonumber(slot.qty) or 1
                local id, unit, src = pickSlot(slot)
                local have = 0
                for _, iid in ipairs(slot.ids) do have = have + Cost.Have(iid, charKey) end
                local r = { itemID = id, ids = slot.ids, qty = qty, unit = unit, source = src,
                            total = unit and unit * qty or nil, have = have, need = qty }
                if r.total then
                    cost = cost + r.total
                else
                    priced = false
                    t.unpriced[#t.unpriced + 1] = id
                end
                t.reagents[#t.reagents + 1] = r
            end
        end
    end
    t.cost = priced and cost or nil
    t.yield = yieldOf(row)
    if row.out and not row.enchant then
        t.out = row.out
        local u = usual(row.out)
        if u then
            t.sell = floor(u * t.yield)
            t.cut = floor(t.sell * Cost.Cut())
            t.net = t.sell - t.cut
        end
        local okD, perDay = pcall(Prices.GetPerDay, row.out)
        if okD then t.perDay = num(perDay) end
    end
    if t.net and t.cost then
        t.profit = t.net - t.cost
        if t.cost > 0 then t.margin = t.profit / t.cost end
    end
    return t, row
end

-- The full cost table for one recipe (see the contract, 6.5). Cached per
-- character and recipe until CraftCostsChanged; count scales `need` only.
-- Read-only: do not modify the result.
function Cost.Recipe(charKey, recipeID, count)
    recipeID = tonumber(recipeID)
    if not charKey or not recipeID then return nil end
    local key = charKey .. "#" .. recipeID
    local t = cache.recipe[key]
    if t == nil then
        local row
        t, row = buildRecipe(charKey, recipeID)
        t = t or false
        cache.recipe[key] = t
        if t then
            cache.rows[key] = row
            cache.est[key] = estimateCanMake(charKey, row)
        end
    end
    if not t then return nil end
    -- Time and live-count fields are refreshed on every call.
    local row = cache.rows[key]
    local live = Craft.IsMe(charKey) and isLiveRecipe(recipeID)
    local left = Recipes.CooldownLeft(row)
    t.cdLeft = left
    if left and left > 0 then
        t.canMake, t.estimated = 0, not live
    else
        local n = live and Recipes.CraftableNow(recipeID) or nil
        if n then
            t.canMake, t.estimated = n, false
        else
            t.canMake, t.estimated = cache.est[key], true
        end
    end
    count = floor(tonumber(count) or 1)
    if count <= 1 then return t end
    local copy = {}
    for k, v in pairs(t) do copy[k] = v end
    copy.reagents = {}
    for i, r in ipairs(t.reagents) do
        local rc = {}
        for k, v in pairs(r) do rc[k] = v end
        rc.need = r.qty * count
        copy.reagents[i] = rc
    end
    return copy
end

-- Big professions: the first Cost.Recipe for every recipe of a skill line
-- is too much for one frame. Cost.Warm(charKey, skillLineID, onDone)
-- returns true when (nearly) all of them are in the cost cache, so a page
-- can build its list now. Otherwise it fills the cache over frames (once
-- per character and skill line, however often it is asked), returns false
-- and calls every onDone given meanwhile (each function once) when it is
-- finished; the page shows its loading state until then and asks again.
local WARM_INLINE = 40       -- fewer uncached recipes than this: build now
local WARM_PER_FRAME = 15
local warming = {}           -- "charKey|skillLineID" -> { waiters = { [fn] = true } }

function Cost.Warm(charKey, skillLineID, onDone)
    if not charKey or not skillLineID then return true end
    local wkey = tostring(charKey) .. "|" .. tostring(skillLineID)
    local job = warming[wkey]
    if not job then
        local todo = {}
        for _, e in ipairs(Recipes.List(charKey, skillLineID)) do
            local rid = tonumber(e.recipeID)
            if rid and cache.recipe[charKey .. "#" .. rid] == nil then todo[#todo + 1] = rid end
        end
        if #todo < WARM_INLINE then return true end
        job = { waiters = {} }
        warming[wkey] = job
        job.handle = ns.Spread(#todo, WARM_PER_FRAME, function(i)
            Cost.Recipe(charKey, todo[i])
        end, function()
            warming[wkey] = nil
            for fn in pairs(job.waiters) do ns.Call(fn, "craft cost warm done") end
        end, "craft cost warm")
    end
    if type(onDone) == "function" then job.waiters[onDone] = true end
    return false
end

-- True while Cost.Warm is filling the cache for this skill line.
function Cost.Warming(charKey, skillLineID)
    return warming[tostring(charKey) .. "|" .. tostring(skillLineID)] ~= nil
end

-- Reagents still to get for `count` crafts, counting bags, banks and alts.
function Cost.Missing(charKey, recipeID, count)
    count = max(1, floor(tonumber(count) or 1))
    local out = { rows = {}, total = 0 }
    local row = Recipes.Recipe(charKey, recipeID)
    if not row or type(row.reagents) ~= "table" then return out end
    for _, slot in ipairs(row.reagents) do
        if type(slot) == "table" and type(slot.ids) == "table" and #slot.ids > 0 then
            local id, unit = pickSlot(slot)
            local have = 0
            for _, iid in ipairs(slot.ids) do have = have + Cost.HaveAll(iid) end
            local need = (tonumber(slot.qty) or 1) * count
            local missing = need - have
            if missing > 0 then
                local cost = unit and unit * missing or nil
                out.rows[#out.rows + 1] = { itemID = id, need = need, have = have, missing = missing,
                                            unit = unit, cost = cost }
                if cost then out.total = out.total + cost end
            end
        end
    end
    table.sort(out.rows, function(a, b)
        local ca, cb = a.cost or -1, b.cost or -1
        if ca ~= cb then return ca > cb end
        return a.itemID < b.itemID
    end)
    return out
end

-- Sell's "cost" floor: the cost basis (AH buys and crafted output), else
-- the craft price.
function Cost.FloorCost(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local basis = Prices.GetCost and Prices.GetCost(itemID)
    basis = num(basis)
    if basis and basis > 0 then return basis, "basis" end
    local craft = Cost.CraftPrice(itemID)
    if craft then return craft, "craft" end
    return nil
end

local SOURCE_LABELS = { ah = "AH", vendor = "Vendor", craft = "Craft" }
function Cost.SourceLabel(source, haveEnough)
    if haveEnough then return "Yours" end
    return source and SOURCE_LABELS[source] or nil
end

ns.Listen("PricesUpdated", costsChanged, "craft costs prices")
ns.Listen("VendorPricesUpdated", costsChanged, "craft costs vendor")
ns.Listen("InventoryChanged", costsChanged, "craft costs inventory")
-- Re-picks the shared view now (not on the next ViewProf call) so pages that
-- follow CraftViewChanged see a profession that appeared or went away.
local function recheckView(dropOtherMarket)
    local oldC, oldP = view.char, view.prof
    if dropOtherMarket and view.char then
        local c = charTable(view.char)
        if not c or not marketOK(c) then view.char = nil end
    end
    local c = Craft.ViewChar()
    if c then
        view.prof = pickProf(c, view.prof)
        view.checked = true
    else
        view.checked = false
    end
    if view.char ~= oldC or view.prof ~= oldP then return true end
    return false
end

ns.Listen("RecipesUpdated", function()
    index = nil
    local changed = recheckView(false)
    costsChanged()
    if changed then ns.Fire("CraftViewChanged", Craft.ViewChar(), view.prof) end
end, "craft costs recipes")
ns.Listen("MarketChanged", function()
    index = nil
    local changed = recheckView(true)
    costsChanged()
    if changed then ns.Fire("CraftViewChanged", Craft.ViewChar(), view.prof) end
end, "craft costs market")
ns.Listen("SettingsChanged", function(path)
    if path == "ahCutPct" then costsChanged() end
end, "craft costs cut")

---------------------------------------------------------------------------
-- Crafted output to cost basis
---------------------------------------------------------------------------

-- copper = the cost of the one craft that made qty items. Prices owns the
-- cost-basis table; AddCraftedCost adds without the own-buy mark.
local function bookCrafted(itemID, qty, copper)
    if type(Prices.AddCraftedCost) == "function" then
        return Prices.AddCraftedCost(itemID, qty, copper)
    end
    return false
end

local function keysOf(t, limit)
    local keys = {}
    for k in pairs(t) do
        if type(k) == "string" then keys[#keys + 1] = k end
    end
    table.sort(keys)
    if limit and #keys > limit then
        local n = #keys
        for i = n, limit + 1, -1 do keys[i] = nil end
        keys[#keys + 1] = "+" .. (n - limit)
    end
    return table.concat(keys, ",")
end

ns.On("TRADE_SKILL_ITEM_CRAFTED_RESULT", function(_, data)
    if type(data) ~= "table" then return end
    local itemID, qty = num(data.itemID), num(data.quantity)
    S.lastCrafted = { at = time(), keys = keysOf(data, 24), itemID = itemID, quantity = qty,
                      isEnchant = isTrue(data.isEnchant) } -- UNVERIFIED (T22): fields
    if not itemID or itemID <= 0 or not qty or qty <= 0 or isTrue(data.isEnchant) then return end
    if not Data.CanWrite() then return end
    local me = Data.CharKey()
    local recipeID
    local Queue = ns.Craft.Queue
    local run = Queue and type(Queue.CurrentRun) == "function" and Queue.CurrentRun() or nil
    if type(run) == "table" and run.recipeID then
        local row = Recipes.Recipe(me, run.recipeID)
        if row and row.out == itemID then recipeID = tonumber(run.recipeID) end
    end
    if not recipeID then
        local found, many = nil, false
        for _, e in ipairs(Recipes.FindByOutput(itemID)) do
            if e.charKey == me then
                if found and found ~= e.recipeID then many = true end
                found = found or e.recipeID
            end
        end
        if not many then recipeID = found end
    end
    local t = recipeID and Cost.Recipe(me, recipeID)
    local cost = t and t.cost
    if not cost or cost <= 0 then return end
    bookCrafted(itemID, qty, cost)
end, "crafted cost")

---------------------------------------------------------------------------
-- Tooltip line and prune keep-check
---------------------------------------------------------------------------

if ns.Tooltip and type(ns.Tooltip.AddLineProvider) == "function" then
    ns.Tooltip.AddLineProvider("usedIn", function(itemID)
        local n = Recipes.UsedIn(itemID)
        if n and n > 0 then return "Used in", n .. " of your recipes" end
        return nil
    end)
end

Data.AddKeepCheck(function(itemID)
    local idx = getIndex()
    return idx.out[itemID] ~= nil or idx.used[itemID] ~= nil
end)

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

local function yesno(v) return v and "yes" or "no" end

local function shape(ok, v, ...)
    if not ok then return "error " .. tostring(v) end
    local parts = {}
    local vals = { v, ... }
    for i = 1, select("#", ...) + 1 do
        local x = vals[i]
        if ns.IsSecret(x) then
            parts[#parts + 1] = "secret"
        elseif type(x) == "table" then
            parts[#parts + 1] = "{" .. keysOf(x, 16) .. "}"
        else
            parts[#parts + 1] = type(x) .. ":" .. tostring(x)
        end
    end
    return table.concat(parts, " ")
end

ns.Probe.Register("recipes", function(add)
    local me = Data.CharKey()
    add("live %s (%s), ready %s, foreign view %s, open %s, scan %s",
        tostring(S.live), tostring(S.liveName), yesno(S.ready), yesno(S.foreign), yesno(S.open), S.state)

    -- Professions as the game reports them now (T19, T24).
    local idx = professionIndices()
    add("GetProfessions: %s", idx and table.concat(idx, ",") or "unavailable")
    for _, i in ipairs(idx or {}) do
        local ok, name, _, rank, maxRank, _, offset, line = pcall(GetProfessionInfo, i)
        if ok then
            local e = readProfession(i) or {}
            add("prof %s [line %s]: skill %s/%s, spellID %s, craftUI %s (T19); secret name/rank/line %s/%s/%s (T24)",
                tostring(e.name), tostring(e.id), tostring(e.skill), tostring(e.max), tostring(e.spellID),
                tostring(e.craftUI), yesno(ns.IsSecret(name)), yesno(ns.IsSecret(rank) or ns.IsSecret(maxRank)),
                yesno(ns.IsSecret(line) or ns.IsSecret(offset)))
        else
            add("GetProfessionInfo(%s) error: %s", tostring(i), tostring(name))
        end
    end

    -- Saved cache for this character.
    local profs = myProfs(false)
    local sampleID
    if profs then
        for line, p in pairs(profs) do
            if type(p) == "table" then
                local n = countKeys(p.recipes)
                add("saved %s [%s]: %s recipes, %s categories, scanned %s, skill %s (at scan %s), read needed %s",
                    tostring(p.name), tostring(line), n, countKeys(p.categories),
                    p.scannedAt and (tostring(time() - p.scannedAt) .. " s ago") or "never",
                    tostring(p.skill), tostring(p.scanSkill), tostring(Recipes.NeedsRead(line) or "no"))
                if not sampleID and type(p.recipes) == "table" then sampleID = next(p.recipes) end
            end
        end
    else
        add("no saved professions for %s", tostring(me))
    end

    -- Scan facts (T20).
    local ls = S.lastScan
    if ls then
        add("last scan line %s: %d ids, %d learned, %d in line%s%s (T20)", tostring(ls.line), ls.ids, ls.learned,
            ls.inLine, ls.narrowed and ", filters on (merged)" or "", ls.fallback and ", skill-line check kept none" or "")
    end
    for line, name in pairs(S.idKept) do
        add("kept saved %s [%s]: id not on the skill bars, name is (T20)", tostring(name), tostring(line))
    end
    add("GetAllRecipeIDs present: %s (T20)", yesno(C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs))
    if S.open then
        local ok, ids = tsCall("GetFilteredRecipeIDs")
        add("GetFilteredRecipeIDs now: %s; show learned %s, unlearned %s, other filters %s (T20)",
            (ok and type(ids) == "table") and tostring(#ids) or "n/a",
            shape(tsCall("GetShowLearned")), shape(tsCall("GetShowUnlearned")), yesno(filtersNarrowed()))
    end

    -- One cached recipe read now, open or closed (T20, T22).
    if sampleID then
        local okI, info = tsCall("GetRecipeInfo", sampleID)
        add("GetRecipeInfo(%s) with profession %s: %s (T20)", tostring(sampleID), S.open and "open" or "closed",
            (okI and type(info) == "table") and ("name " .. tostring(str(info.name)) .. ", learned " .. tostring(isTrue(info.learned))
                .. ", difficulty " .. tostring(num(info.relativeDifficulty))) or shape(okI, info))
        local okS, sch = tsCall("GetRecipeSchematic", sampleID, false)
        add("GetRecipeSchematic: %s (T20)", (okS and type(sch) == "table")
            and ("output " .. tostring(num(sch.outputItemID)) .. ", slots " .. tostring(type(sch.reagentSlotSchematics) == "table"
                and #sch.reagentSlotSchematics or "?") .. ", type " .. tostring(num(sch.recipeType))) or shape(okS, sch))
        local row = Recipes.Recipe(me, sampleID)
        if row and row.cat then add("GetCategoryInfo(%s): %s (T22)", tostring(row.cat), shape(tsCall("GetCategoryInfo", row.cat))) end
        add("GetRecipeCooldown: %s (T22)", shape(tsCall("GetRecipeCooldown", sampleID)))
        add("GetRecipeLink: %s (T22)", shape(tsCall("GetRecipeLink", sampleID)))
        local t = Cost.Recipe(me, sampleID)
        if t then
            add("cost of %s: cost %s, sell %s, cut %s, profit %s, can make %s%s, unpriced %d",
                tostring(t.name), tostring(t.cost), tostring(t.sell), tostring(t.cut), tostring(t.profit),
                tostring(t.canMake), t.estimated and " (estimate)" or "", #t.unpriced)
        end
    end

    local lc = S.lastCrafted
    add("last crafted result: %s (T22)", lc and string.format("item %s x%s, enchant %s, fields %s",
        tostring(lc.itemID), tostring(lc.quantity), yesno(lc.isEnchant), lc.keys) or "none this session")
    local diffs = {}
    for d, n in pairs(S.diffSeen) do diffs[#diffs + 1] = tostring(d) .. "=" .. n end
    table.sort(diffs)
    add("relativeDifficulty values seen: %s (T22)", #diffs > 0 and table.concat(diffs, " ") or "none")
    add("quality / salvage / operation-info recipes seen: %d / %d / %d (T23, ignored)",
        S.t23.qualities, S.t23.salvage, S.t23.operation)

    local db = Data.db
    add("vendor prices stored: %d; AddCraftedCost in Prices: %s", countKeys(db and db.vendor),
        yesno(type(Prices.AddCraftedCost) == "function"))
    add("view: %s / %s; cut %s%%%s", tostring(Craft.ViewChar()), tostring(Craft.ViewProf()),
        tostring(Cost.Cut() * 100), Cost.CutMeasured() and "" or " (estimated)")
end)
