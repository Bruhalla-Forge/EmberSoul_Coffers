-- EmberSoul Coffers: the craft queue and Craft next (GPL-3.0, see Core.lua).
--
-- The queue lives in EmberSoulCoffersDB.shopping.queue as an ordered list of
-- { recipeID, charKey, count }. It spans professions and characters; only
-- the logged-in character's entries can be crafted here.
--
-- Crafting is a restricted action. CraftRecipe / CraftEnchant are only ever
-- called from Queue.CraftClick, and Queue.CraftClick is only ever called
-- directly inside a button's OnClick (our pages' Create buttons, the visible
-- Craft next buttons, or the Craft next key button). One call per press.
-- Nothing here crafts from an event, a timer or a signal: when a run ends,
-- the next item is lit and waits for the next press.
--
-- Run tracking (no UNIT_SPELLCAST_* events):
--   * TRADE_SKILL_ITEM_CRAFTED_RESULT counts one made (capped at the total).
--   * UPDATE_TRADESKILL_CAST_STOPPED ends the run once GetRemainingRecasts()
--     is 0 (or everything was made). A short grace lets a late result count.
--   * A run started by Craft next then takes `done` off its queue entry
--     (removed at 0). With no crafted-result event, done stays 0 and the
--     entry stays (T22).
--   * A watchdog ends a run that hears nothing (the game refused the cast).
--
-- The Craft next key button (EmberSoulCoffersCraftNextButton) is a hidden
-- SecureActionButtonTemplate button with no attributes: our OnClick hook
-- crafts, or, when the next item needs a profession that is not open, opens
-- it with ns.Craft.Takeover.Open (C_TradeSkillUI.OpenTradeSkill, inside the
-- press only). Only if that direct call failed this session, or the game
-- blocked it on this client build (Takeover.DirectOpenBroken), do its
-- attributes cast the profession's spell instead (set out of combat through
-- Takeover.SetSpellAttributes), and visible Craft next buttons get Takeover's
-- secure "Open <profession>" overlay in the same case.
--
-- API (contract 7.1-7.5): Queue.Add, Remove, SetCount, Clear, Get, Summary,
-- CraftClick, CreateAllCount, EnchantTargets, NextState, CraftNextClick,
-- CurrentRun, BuildNextButton, BuildCard, BuildBar.
-- Extras: Queue.SetTarget / GetTarget / OpenBagPicker (the enchant "Put it
-- on" choice), Queue.STOP_HINT / STOP_HINT_COMPACT, Queue.LastRun().
-- Signals: CraftQueueChanged, CraftNextChanged(state), CraftStarted(recipeID,
-- total), CraftProgress(recipeID, done, total), CraftStopped(recipeID, done, total).

local ADDON, ns = ...
local Data, UI, Theme = ns.Data, ns.UI, ns.Theme

ns.Craft.Queue = ns.Craft.Queue or {}
local Queue = ns.Craft.Queue

local KEY_BUTTON = "EmberSoulCoffersCraftNextButton"
local KEY_CONFIRM = "craft next key"   -- the key binding's two-press confirm key
local MIDDOT = " \194\183 "
local TIMES = " \195\151 "
local ELLIPSIS = "\226\128\166"
local APOS = "\226\128\153"
local MAX_COUNT = 999
local GRACE = 0.5            -- seconds a late crafted result may still count
local WATCH_FIRST = 15       -- seconds to hear anything after a press
local WATCH_NEXT = 30        -- seconds between events during a run

Queue.STOP_HINT = "Moving or Escape stops it"
Queue.STOP_HINT_COMPACT = "Moving stops it"

-- Other groups' modules, looked up at call time (they load after us or not at all).
local function R() return ns.Craft.Recipes end
local function C() return ns.Craft.Cost end
local function TK() return ns.Craft.Takeover end
local function SH() return ns.Shopping end
local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local run              -- the active run, or nil
local lastRun          -- the last finished run (probe, pages)
local watchdog         -- timer handle
local inCombat = false -- PLAYER_REGEN_DISABLED fires before lockdown starts
local nextState        -- last computed NextState
local nextSig          -- its signature (CraftNextChanged only on change)
local summaryCache     -- Queue.Summary() until something changes
local targets = {}     -- recipeID -> chosen enchant target GUID (session only)
local nextButtons = {} -- visible Craft next buttons
local cards = {}       -- built cards and bars (refreshed while shown)
local keyButton
local probe = { lastCall = nil, blocked = nil, events = {} }

local function isCombat() return inCombat or InCombatLockdown() end

local function me() return Data.CharKey() end

local function list()
    local db = Data.db
    local s = db and db.shopping
    if type(s) ~= "table" or type(s.queue) ~= "table" then return nil end
    return s.queue
end

local function charName(charKey)
    local db = Data.db
    local c = db and db.chars and db.chars[charKey]
    if c and type(c.name) == "string" then return c.name end
    return type(charKey) == "string" and (charKey:match("^([^%-]+)") or charKey) or "?"
end

local function classColor(charKey)
    local db = Data.db
    local c = db and db.chars and db.chars[charKey]
    if c and c.class and C_ClassColor and C_ClassColor.GetClassColor then
        local col = C_ClassColor.GetClassColor(c.class)
        if col and col.r then return { r = col.r, g = col.g, b = col.b, a = 1 } end
    end
    return "textDim"
end

local function recipeOf(charKey, recipeID)
    return call(R(), "Recipe", charKey, recipeID)   -- row, skillLineID
end

local function profName(skillLineID, charKey)
    local name = call(R(), "ProfessionName", skillLineID)
    if not name then
        local p = call(R(), "Get", charKey or me(), skillLineID)
        name = p and p.name
    end
    return name or "the profession"
end

local function spellOf(charKey, skillLineID)
    -- The live spellbook first (Takeover), then the saved scan.
    local id = call(TK(), "SpellFor", skillLineID)
    if id then return id end
    local p = call(R(), "Get", charKey, skillLineID)
    return p and p.spellID or nil
end

local function cooldownLeft(row)
    local left = call(R(), "CooldownLeft", row)
    return type(left) == "number" and left or 0
end

local function logEvent(text)
    local ev = probe.events
    if #ev >= 30 then table.remove(ev, 1) end
    ev[#ev + 1] = string.format("%.1f %s", GetTime(), text)
end

---------------------------------------------------------------------------
-- Queue data
---------------------------------------------------------------------------

local requestNext -- defined below

local function changed()
    summaryCache = nil
    ns.Fire("CraftQueueChanged")
    requestNext()
end

-- Adds count of a recipe for a character; merges with an existing entry.
-- Returns ok, toastText ("Queued 2 × Flask of the Titans").
function Queue.Add(charKey, recipeID, count)
    local q = list()
    if not q or not Data.CanWrite() then return false, "Finish setup first" end
    recipeID = tonumber(recipeID)
    count = math.floor(tonumber(count) or 1)
    if type(charKey) ~= "string" or not recipeID or count < 1 then return false end
    local entry
    for _, e in ipairs(q) do
        if e.charKey == charKey and e.recipeID == recipeID then entry = e break end
    end
    if entry then
        entry.count = math.min(MAX_COUNT, (tonumber(entry.count) or 0) + count)
    else
        q[#q + 1] = { recipeID = recipeID, charKey = charKey, count = math.min(MAX_COUNT, count) }
    end
    local row = recipeOf(charKey, recipeID)
    changed()
    return true, "Queued " .. count .. TIMES .. (row and row.name or "unknown recipe")
end

function Queue.Remove(index)
    local q = list()
    if not q or not Data.CanWrite() or not q[index] then return false end
    table.remove(q, index)
    changed()
    return true
end

-- n < 1 removes the entry.
function Queue.SetCount(index, n)
    local q = list()
    if not q or not Data.CanWrite() or not q[index] then return false end
    n = math.floor(tonumber(n) or 0)
    if n < 1 then return Queue.Remove(index) end
    q[index].count = math.min(MAX_COUNT, n)
    changed()
    return true
end

function Queue.Clear()
    local q = list()
    if not q or not Data.CanWrite() or #q == 0 then return false end
    for i = #q, 1, -1 do q[i] = nil end
    changed()
    return true
end

-- The live list (read-only for callers).
function Queue.Get()
    return list() or {}
end

local function plural(n, word)
    return n .. " " .. word .. (n == 1 and "" or "s")
end

-- { recipes, missingCount, missingCost, text, missText }. Reagents needed by
-- every entry are added up per item; what you have is counted once, across
-- bags, banks and alts (Cost.HaveAll), as the shopping list does.
function Queue.Summary()
    if summaryCache then return summaryCache end
    local q = list() or {}
    local s = { recipes = #q, missingCount = 0, missingCost = 0, text = "", missText = "" }
    if #q > 0 then
        s.text = plural(#q, "recipe")
        local Cost = C()
        local need, unit, order = {}, {}, {}
        for _, e in ipairs(q) do
            local info = Cost and call(Cost, "Recipe", e.charKey, e.recipeID, e.count)
            if info and type(info.reagents) == "table" then
                for _, rg in ipairs(info.reagents) do
                    local id = rg.itemID
                    if id and type(rg.need) == "number" then
                        if not need[id] then order[#order + 1] = id end
                        need[id] = (need[id] or 0) + rg.need
                        if rg.unit and not unit[id] then unit[id] = rg.unit end
                    end
                end
            end
        end
        for _, id in ipairs(order) do
            local have = tonumber(call(Cost, "HaveAll", id)) or 0
            local miss = need[id] - have
            if miss > 0 then
                s.missingCount = s.missingCount + 1
                if unit[id] then s.missingCost = s.missingCost + math.floor(miss * unit[id]) end
            end
        end
        if s.missingCount > 0 then
            s.missText = plural(s.missingCount, "reagent") .. " missing"
            if s.missingCost > 0 then
                s.missText = s.missText .. MIDDOT .. UI.FormatMoney(s.missingCost, { style = "plain", goldOnly = true })
            end
        else
            s.missText = "You have everything"
        end
    end
    summaryCache = s
    return s
end

---------------------------------------------------------------------------
-- Enchant targets ("Put it on")
---------------------------------------------------------------------------

-- Plain slot names by INVSLOT number (Blizzard_FrameXMLBase/Constants.lua).
local SLOT_NAMES = {
    [1] = "head", [2] = "neck", [3] = "shoulders", [4] = "shirt", [5] = "chest",
    [6] = "waist", [7] = "legs", [8] = "boots", [9] = "bracers", [10] = "gloves",
    [11] = "ring", [12] = "ring", [13] = "trinket", [14] = "trinket", [15] = "cloak",
    [16] = "main hand", [17] = "off hand", [18] = "ranged", [19] = "tabard",
}

local function locationOf(guid)
    if type(guid) ~= "string" or ns.IsSecret(guid) then return nil end
    if not (C_Item and C_Item.GetItemLocation) then return nil end
    local ok, loc = pcall(C_Item.GetItemLocation, guid)
    if not ok or type(loc) ~= "table" then return nil end
    if loc.IsValid and not loc:IsValid() then return nil end
    if C_Item.DoesItemExist then
        local ok2, exists = pcall(C_Item.DoesItemExist, loc)
        if ok2 and not exists then return nil end
    end
    return loc
end

-- Items this enchant can go on: { location, guid, equipped, slot, slotName,
-- name, icon, link }, equipped first (by slot), then bag items by name.
-- UNVERIFIED (T25): GetEnchantItems' list on Forever, the ItemLocation route.
function Queue.EnchantTargets(recipeID)
    local out = {}
    if not (C_TradeSkillUI and C_TradeSkillUI.GetEnchantItems) or not recipeID then return out end
    local ok, guids = pcall(C_TradeSkillUI.GetEnchantItems, recipeID)
    if not ok or type(guids) ~= "table" then return out end
    for _, guid in ipairs(guids) do
        local loc = locationOf(guid)
        if loc then
            local t = { location = loc, guid = guid }
            t.equipped = loc.IsEquipmentSlot and loc:IsEquipmentSlot() or false
            if t.equipped then
                t.slot = loc:GetEquipmentSlot()
                t.slotName = SLOT_NAMES[t.slot]
            end
            local okN, name = pcall(C_Item.GetItemName, loc)
            local okI, icon = pcall(C_Item.GetItemIcon, loc)
            local okL, link = pcall(C_Item.GetItemLink, loc)
            t.name = okN and not ns.IsSecret(name) and name or nil
            t.icon = okI and icon or nil
            t.link = okL and not ns.IsSecret(link) and link or nil
            out[#out + 1] = t
        end
    end
    table.sort(out, function(a, b)
        if a.equipped ~= b.equipped then return a.equipped end
        if a.equipped then return (a.slot or 99) < (b.slot or 99) end
        return (a.name or "") < (b.name or "")
    end)
    return out
end

-- The "Put it on" choice per recipe (this session). target: an entry from
-- EnchantTargets, a GUID, or nil (back to the default).
function Queue.SetTarget(recipeID, target)
    if not recipeID then return end
    if type(target) == "table" then target = target.guid end
    targets[recipeID] = type(target) == "string" and target or nil
    requestNext()
end

-- The chosen target for a recipe (an EnchantTargets entry), else the first
-- equipped one, else nil (the game's targeting cursor).
function Queue.GetTarget(recipeID)
    local list2 = Queue.EnchantTargets(recipeID)
    local want = targets[recipeID]
    if want then
        for _, t in ipairs(list2) do
            if t.guid == want then return t end
        end
    end
    for _, t in ipairs(list2) do
        if t.equipped then return t end
    end
    return nil
end

-- "From your bags": a popover of bag items this enchant can go on.
-- onPick(target) after the choice is stored. onClose() when the menu is
-- dismissed without a pick (so the page can re-sync its segment).
function Queue.OpenBagPicker(anchor, recipeID, onPick, onClose)
    local items = {}
    for _, t in ipairs(Queue.EnchantTargets(recipeID)) do
        if not t.equipped then
            items[#items + 1] = { value = t.guid, label = t.name or "?", checked = (targets[recipeID] == t.guid), target = t }
        end
    end
    if #items == 0 then
        items[1] = { value = false, label = "Nothing in your bags it can go on", disabled = true }
    end
    UI.OpenPopover(anchor, items, function(value, item)
        if not value then return end
        Queue.SetTarget(recipeID, value)
        if onPick then onPick(item.target) end
    end, { width = 240, onClose = function(picked)
        if not picked and onClose then onClose() end
    end })
end

-- An ItemLocation for CraftEnchant from a page's target (an EnchantTargets
-- entry, an ItemLocation or a GUID). Fresh from the GUID when we have one.
-- Returns loc (nil = no target), or false when the item is gone.
local function resolveTarget(target)
    if target == nil then return nil end
    if type(target) == "string" then return locationOf(target) or false end
    if type(target) ~= "table" then return nil end
    if target.guid then return locationOf(target.guid) or false end
    local loc = target.location or target
    if type(loc) == "table" and loc.IsValid then
        if not loc:IsValid() then return false end
        if C_Item and C_Item.DoesItemExist then
            local ok, exists = pcall(C_Item.DoesItemExist, loc)
            if ok and not exists then return false end
        end
        return loc
    end
    return nil
end

---------------------------------------------------------------------------
-- Run tracking
---------------------------------------------------------------------------

local function stopWatch()
    if watchdog then watchdog:Cancel() watchdog = nil end
end

local endRun -- defined below

local function watch(seconds)
    stopWatch()
    local r = run
    watchdog = ns.NewTimer(seconds, function()
        watchdog = nil
        if run and run == r then
            logEvent("watchdog")
            endRun("no word from the game")
        end
    end, "craft watchdog")
end

local onItemUpdate -- enchant runs only

function endRun(reason)
    local r = run
    if not r then return end
    run = nil
    stopWatch()
    if r.itemUpdateOn then ns.Off("TRADE_SKILL_ITEM_UPDATE", onItemUpdate) end
    r.endedAt = GetTime()
    r.reason = reason
    lastRun = r
    local popped = false
    if r.fromQueue and r.done > 0 and r.entry and Data.CanWrite() then
        local q = list()
        if q then
            for i, e in ipairs(q) do
                if e == r.entry then
                    r.queueIndex = i
                    local left = (tonumber(e.count) or 0) - r.done
                    if left > 0 then e.count = left else table.remove(q, i) end
                    popped = true
                    break
                end
            end
        end
    end
    ns.Fire("CraftStopped", r.recipeID, r.done, r.total)
    if popped then
        summaryCache = nil
        ns.Fire("CraftQueueChanged")
    end
    requestNext(true)
end

-- Ends the run after a short grace, so a crafted result that arrives just
-- after the stop still counts.
local function endSoon(reason)
    local r = run
    if not r or r.ending then return end
    r.ending = true
    ns.After(GRACE, function()
        if run == r then endRun(reason) end
    end, "craft run end")
end

local function countOne(source)
    local r = run
    if not r or r.done >= r.total then return end
    r.done = r.done + 1
    logEvent(source .. " " .. r.done .. "/" .. r.total)
    ns.Fire("CraftProgress", r.recipeID, r.done, r.total)
    if r.done >= r.total then
        -- CAST_STOPPED should follow; this only covers a missing one.
        ns.After(1.5, function() if run == r then endRun("all made") end end, "craft run done")
    end
end

onItemUpdate = function(_, guid)
    -- UNVERIFIED (T21, T25): an enchant on our chosen item fires this.
    local r = run
    if not r or not r.targetGUID or r.sawResult or ns.IsSecret(guid) then return end
    if guid == r.targetGUID then
        watch(WATCH_NEXT)
        countOne("item update")
    end
end

ns.On("TRADE_SKILL_ITEM_CRAFTED_RESULT", function(_, data)
    if type(data) ~= "table" then return end
    local itemID = data.itemID
    if ns.IsSecret(itemID) then itemID = nil end
    probe.lastResult = { itemID = itemID, quantity = (not ns.IsSecret(data.quantity)) and data.quantity or nil }
    local r = run
    if not r then return end
    if r.out and itemID and itemID ~= 0 and itemID ~= r.out then
        logEvent("result for another item " .. tostring(itemID))
        return
    end
    r.sawResult = true
    watch(WATCH_NEXT)
    countOne("result")
end, "craft result")

ns.On("TRADE_SKILL_CRAFT_BEGIN", function(_, recipeID)
    if not run then return end
    logEvent("begin " .. tostring(ns.IsSecret(recipeID) and "?" or recipeID))
    watch(WATCH_NEXT)
end, "craft begin")

ns.On("UPDATE_TRADESKILL_CAST_STOPPED", function(_, isScrapping)
    if isScrapping == true then return end
    local remaining
    if C_TradeSkillUI and C_TradeSkillUI.GetRemainingRecasts then
        local ok, n = pcall(C_TradeSkillUI.GetRemainingRecasts)
        if ok and type(n) == "number" and not ns.IsSecret(n) then remaining = n end
    end
    probe.lastRemaining = remaining
    if not run then return end
    logEvent("cast stopped, remaining " .. tostring(remaining))
    -- UNVERIFIED (T21): fires once per ending and GetRemainingRecasts is 0 then.
    if remaining == nil or remaining == 0 or run.done >= run.total then
        endSoon("stopped")
    else
        watch(WATCH_NEXT)
    end
end, "craft cast stopped")

ns.On("TRADE_SKILL_CLOSE", function()
    if run then
        logEvent("trade skill closed")
        endSoon("profession closed")
    end
end, "craft close")

-- Set while our craft call runs; the block event is synchronous (fires inside it).
local craftCalling, craftBlocked = false, nil

local function isCraftFn(fn)
    local s = tostring(fn)
    return s:find("CraftRecipe", 1, true) or s:find("CraftEnchant", 1, true)
end

-- ADDON_ACTION_BLOCKED and ADDON_ACTION_FORBIDDEN (both synchronous, payload
-- addon name, function: RestrictedActionsDocumentation.lua) are handled the
-- same: a craft call the game refused never starts a run.
local function onActionRefused(event, addon, fn)
    if addon ~= ADDON then return end
    local how = (event == "ADDON_ACTION_FORBIDDEN") and "forbidden" or "blocked"
    probe.blocked = tostring(fn) .. " (" .. how .. ") at " .. date("%H:%M:%S")
    -- During our call any refusal counts: Forever names the function
    -- "UNKNOWN()". Afterwards only a named craft function ends a run.
    if craftCalling then
        craftBlocked = how .. ": " .. tostring(fn)
    elseif run and run.done == 0 and isCraftFn(fn) then
        logEvent(how .. " " .. tostring(fn))
        endRun(how)
    end
end
ns.On("ADDON_ACTION_BLOCKED", onActionRefused, "craft blocked")
ns.On("ADDON_ACTION_FORBIDDEN", onActionRefused, "craft forbidden")

function Queue.CurrentRun() return run end
function Queue.LastRun() return lastRun end

---------------------------------------------------------------------------
-- Crafting (restricted: only from a press)
---------------------------------------------------------------------------

-- The one place that crafts. `from` and `entry` are internal (Craft next).
local function craft(recipeID, n, target, from, entry)
    recipeID = tonumber(recipeID)
    n = math.floor(tonumber(n) or 0)
    if not recipeID or n < 1 then return false, "Nothing to make" end
    if isCombat() then return false, "After combat" end
    if run then return false, "Already crafting" end
    if UnitIsDeadOrGhost("player") then return false, "You can't craft while dead" end
    local charKey = me()
    local row, skillLineID = recipeOf(charKey, recipeID)
    if not row then return false, "Unknown recipe" end
    if not call(R(), "IsLive", skillLineID) then
        return false, "Open " .. profName(skillLineID, charKey) .. " first"
    end
    if cooldownLeft(row) > 0 then return false, "On cooldown" end
    local loc
    if row.enchant then
        loc = resolveTarget(target)
        if loc == false then return false, "That item is no longer there" end
    end

    -- The restricted call, first thing after the checks (no UI change before it).
    local ok, err
    craftCalling, craftBlocked = true, nil
    if row.enchant then
        -- UNVERIFIED (T25): an equipped vs a bag ItemLocation; nil = the targeting cursor.
        ok, err = pcall(C_TradeSkillUI.CraftEnchant, recipeID, n, nil, loc)
    else
        -- UNVERIFIED (T17): one press per call, the live profession only.
        ok, err = pcall(C_TradeSkillUI.CraftRecipe, recipeID, n)
    end
    craftCalling = false
    if ok and craftBlocked then
        -- The game blocked or forbade it (ADDON_ACTION_BLOCKED /
        -- ADDON_ACTION_FORBIDDEN) without a Lua error: no run starts.
        ok, err = false, craftBlocked
    end
    craftBlocked = nil
    probe.lastCall = { fn = row.enchant and "CraftEnchant" or "CraftRecipe", from = from or "click",
        recipeID = recipeID, n = n, ok = ok, err = (not ok) and tostring(err) or nil,
        target = loc and (loc.IsEquipmentSlot and loc:IsEquipmentSlot() and "equipped" or "bag") or "none",
        at = date("%H:%M:%S") }
    if not ok then return false, "The game didn't start it" end

    probe.events = {}
    run = { recipeID = recipeID, total = n, done = 0, fromQueue = entry ~= nil, entry = entry,
            charKey = charKey, skillLineID = skillLineID, name = row.name, out = row.out,
            enchant = row.enchant and true or false, startedAt = GetTime() }
    if entry then
        local q = list()
        for i, e in ipairs(q or {}) do
            if e == entry then run.queueIndex = i break end
        end
    end
    if row.enchant and loc and C_Item.GetItemGUID then
        local okG, guid = pcall(C_Item.GetItemGUID, loc)
        if okG and type(guid) == "string" and not ns.IsSecret(guid) then
            run.targetGUID = guid
            run.itemUpdateOn = ns.On("TRADE_SKILL_ITEM_UPDATE", onItemUpdate, "craft enchant update")
        end
    end
    logEvent("start " .. n .. " from " .. (from or "click"))
    watch(WATCH_FIRST)
    ns.Fire("CraftStarted", recipeID, n)
    requestNext(true)
    return true
end

-- Call directly inside a button's OnClick. target: for enchants, an entry
-- from Queue.EnchantTargets / Queue.GetTarget, an ItemLocation, or nil.
-- Returns ok, reasonText.
function Queue.CraftClick(recipeID, n, target)
    return craft(recipeID, n, target, "click")
end

-- "Create all (N)": n, or nil when it can't be used (enchants: "One at a time").
function Queue.CreateAllCount(recipeID)
    local row = recipeOf(me(), recipeID)
    if not row or row.enchant then return nil end
    if not call(R(), "CanCreateMultiple", recipeID) then return nil end
    local n = call(R(), "CraftableNow", recipeID)
    if type(n) == "number" and n >= 1 then return n end
    return nil
end

---------------------------------------------------------------------------
-- Craft next
---------------------------------------------------------------------------

local function computeNext()
    local s = { kind = "empty", label = "Queue is empty" }
    local q = list()
    if not q or #q == 0 then return s end
    if run then
        s.kind, s.label, s.recipeID, s.count = "crafting", "Crafting" .. ELLIPSIS, run.recipeID, run.total
        return s
    end
    local mine = me()
    local entry, index, row, skillLineID
    for i, e in ipairs(q) do
        if mine and e.charKey == mine then
            local r2, sl = recipeOf(mine, e.recipeID)
            if r2 then entry, index, row, skillLineID = e, i, r2, sl break end
        end
    end
    if not entry then
        for _, e in ipairs(q) do
            if e.charKey ~= mine then
                s.kind, s.label, s.charKey = "alt", "Next is " .. charName(e.charKey) .. APOS .. "s", e.charKey
                return s
            end
        end
        s.kind, s.label = "unknown", "Next one is an unknown recipe"
        return s
    end
    s.entry, s.index, s.recipeID, s.charKey = entry, index, entry.recipeID, mine
    s.skillLineID, s.name, s.enchant = skillLineID, row.name, row.enchant and true or false
    s.spellID = spellOf(mine, skillLineID)
    s.count = tonumber(entry.count) or 1
    if isCombat() then
        s.kind, s.label = "combat", "After combat"
        return s
    end
    if not call(R(), "IsLive", skillLineID) then
        s.kind, s.label = "open", "Open " .. profName(skillLineID, mine) .. " for the next one"
        return s
    end
    if cooldownLeft(row) > 0 then
        s.kind, s.label = "cooldown", "Next one is on cooldown"
        return s
    end
    local can = call(R(), "CraftableNow", entry.recipeID)
    if type(can) ~= "number" then can = call(C(), "CanMake", mine, entry.recipeID) end
    can = tonumber(can) or 0
    if can < 1 then
        s.kind, s.label = "missing", "Missing reagents for the next one"
        return s
    end
    local k = math.min(s.count, can)
    if s.enchant or not call(R(), "CanCreateMultiple", entry.recipeID) then k = 1 end
    s.count = k
    s.kind, s.label = "ready", "Craft next: " .. k .. TIMES .. (row.name or "?")
    return s
end

function Queue.NextState()
    return computeNext()
end

-- One press. Crafts when the next item is ready; "open" opens its profession
-- (Takeover.Open, the direct call; in the secure fallback the overlay / key
-- spell takes the press instead). While the Auction House is open, "open"
-- asks twice (Takeover's confirm, keyed on the button, or KEY_CONFIRM for
-- the key binding). Returns ok, reasonText.
function Queue.CraftNextClick(from, button)
    local s = computeNext()
    if s.kind == "open" and s.skillLineID and not isCombat() then
        local key = button or (from == "key" and KEY_CONFIRM) or nil
        local ok, why = call(TK(), "Open", s.skillLineID, nil, key)
        if ok then return true end
        return false, (type(why) == "string" and why ~= "") and why or s.label
    end
    if s.kind ~= "ready" then return false, s.label end
    local target
    if s.enchant then target = Queue.GetTarget(s.recipeID) end
    return craft(s.recipeID, s.count, target, from or "click", s.entry)
end

-- The key button's spell: only in the secure fallback, when "open". While
-- the Auction House is open, only once the key's first press armed it.
local function keySpell(state)
    if not (state and state.kind == "open") then return nil end
    if not call(TK(), "DirectOpenBroken") then return nil end
    -- A quiet read is running: the press goes to Takeover.Open, which stops
    -- the read and asks for another press (a spell now would join the read).
    local rs = call(TK(), "ReadState")
    if type(rs) == "table" and rs.active then return nil end
    if call(TK(), "NeedsConfirm") and not call(TK(), "IsArmed", KEY_CONFIRM, state.skillLineID) then return nil end
    return state.spellID
end

-- Armed by a first press (Auction House open) for this state's profession.
local function armedFor(b, s)
    return s and s.kind == "open" and call(TK(), "IsArmed", b, s.skillLineID) and true or false
end

-- Key button attributes: the profession spell in the fallback, cleared otherwise.
local function applyKeyAttributes(state)
    if not keyButton then return end
    local spellID = keySpell(state)
    if keyButton.esSpell == spellID then return end
    ns.AfterCombat(function()
        if not keyButton then return end
        local want = keySpell(nextState)
        local done = call(TK(), "SetSpellAttributes", keyButton, want)
        if done == nil then
            -- Takeover not loaded: set the same two attributes ourselves.
            if want then
                keyButton:SetAttribute("type", "spell")
                keyButton:SetAttribute("spell", want)
            else
                keyButton:SetAttribute("type", nil)
                keyButton:SetAttribute("spell", nil)
            end
            done = true
        end
        if done then keyButton.esSpell = want end
    end, "craft next attrs")
end

-- Repaints one visible Craft next button for the state.
local function paintNext(b, s)
    s = s or nextState or computeNext()
    b:SetLabel(s.label)
    if s.kind == "ready" then
        b:SetKind("primary")
        b:Enable()
    elseif s.kind == "open" then
        if armedFor(b, s) then
            -- Pressed once with the Auction House open: the warning look.
            b:SetLabel("Press again to open " .. profName(s.skillLineID))
            b:SetKind("danger")
        else
            b:SetKind("normal")
        end
        -- CanOpen asks for the spell only in the secure fallback.
        b:SetEnabled(call(TK(), "CanOpen", s.skillLineID) and true or false)
    else
        b:SetKind("normal")
        b:Disable()
    end
    -- Secure overlay: out of combat only. Track the wish (kept by Takeover
    -- across hide / show and combat), not whether it is attached right now;
    -- AttachOpen is idempotent and follows the button's visibility itself.
    if isCombat() then return end
    local want = (s.kind == "open" and b:IsEnabled()) and s.skillLineID or nil
    if want then
        call(TK(), "AttachOpen", b, want)
    elseif b.esWish then
        local enabled = b:IsEnabled()
        call(TK(), "DetachOpen", b)
        -- DetachOpen may restore a pre-combat Enable; keep this state's.
        b:SetEnabled(enabled)
    end
    b.esWish = want
end

local function paintAllNext()
    for _, b in ipairs(nextButtons) do paintNext(b, nextState) end
end

local function refreshNext(force)
    local s = computeNext()
    local sig = table.concat({ s.kind, s.label, tostring(s.recipeID), tostring(s.count),
        tostring(s.index), tostring(s.spellID) }, "|")
    nextState = s
    applyKeyAttributes(s)
    if force or sig ~= nextSig then
        nextSig = sig
        paintAllNext()
        ns.Fire("CraftNextChanged", s)
    end
end

-- Recompute soon (bursts of signals collapse); now = recompute at once.
function requestNext(now)
    if now then
        refreshNext()
    else
        ns.Debounce("craft next", 0.1, refreshNext, "craft next")
    end
end

---------------------------------------------------------------------------
-- The key button (EmberSoulCoffersCraftNextButton)
---------------------------------------------------------------------------

local function createKeyButton()
    if keyButton or ns.dead then return end
    keyButton = _G[KEY_BUTTON]
    if not keyButton then
        -- UNVERIFIED (T10, T16): a CLICK binding on a hidden secure button, and
        -- a key press counting as the press for CraftRecipe.
        keyButton = CreateFrame("Button", KEY_BUTTON, UIParent, "SecureActionButtonTemplate")
    end
    keyButton:RegisterForClicks("AnyUp")
    keyButton:SetAttribute("useOnKeyDown", false)   -- the secure action fires on release, like our hook
    keyButton:Hide()
    ns.HookScript(keyButton, "OnClick", function(self)
        -- With a spell set, this press opens a profession (the secure part did
        -- it); a confirmed press (Auction House open) is now used.
        if self:GetAttribute("type") == "spell" then
            if nextState and call(TK(), "IsArmed", KEY_CONFIRM, nextState.skillLineID) then
                call(TK(), "ClearConfirm")
            end
            return
        end
        local ok, reason = Queue.CraftNextClick("key")
        if not ok and type(reason) == "string" and reason ~= "" then
            -- A key press gets no button to look at, so say why once per press.
            if reason:sub(-#ELLIPSIS) == ELLIPSIS then reason = reason:sub(1, -#ELLIPSIS - 1) end
            reason = reason:gsub("%.+$", "")
            ns.Print("%s.", reason)
        end
    end, "craft next key")
    ns.AddUndo("clear craft next key", function()
        if keyButton then
            keyButton:SetAttribute("type", nil)
            keyButton:SetAttribute("spell", nil)
        end
    end, true)
    keyButton.esSpell = nil
    refreshNext(true)
end

---------------------------------------------------------------------------
-- Visible pieces
---------------------------------------------------------------------------

local function capWidth(b)
    local measure = b.esMeasure
    function b:esMeasure()
        local w = measure(self)
        if self.esMaxW and w > self.esMaxW then w = self.esMaxW end
        return w
    end
end

local function nextTooltip(b)
    local s = nextState or computeNext()
    return s.label
end

local function nextTooltipBody(b)
    local s = nextState or computeNext()
    local key = GetBindingKey("CLICK " .. KEY_BUTTON .. ":LeftButton")
    local keyLine = key and ("Key: " .. key .. ".") or "Bind a key in Key Bindings > EmberSoul Coffers."
    if s.kind == "ready" then
        return "One press crafts " .. s.count .. TIMES .. (s.name or "it") .. ". " .. keyLine
    elseif s.kind == "open" then
        if armedFor(b, s) then
            return call(TK(), "ConfirmText", s.skillLineID) .. " " .. keyLine
        end
        if call(TK(), "NeedsConfirm") then
            return "This closes the auction house: press twice to open " .. profName(s.skillLineID)
                .. "; the next press crafts. " .. keyLine
        end
        return "This press opens " .. profName(s.skillLineID) .. "; the next press crafts. " .. keyLine
    elseif s.kind == "combat" then
        return "Crafting waits until the fight is over."
    elseif s.kind == "alt" then
        return "Log in to " .. charName(s.charKey) .. " to craft it. You can still buy the reagents here."
    elseif s.kind == "missing" then
        return "Buy the missing reagents, or remove it from the queue."
    elseif s.kind == "crafting" then
        return Queue.STOP_HINT .. "."
    end
    return keyLine
end

-- A Craft next button: primary when ready, normal when it opens a
-- profession (secure overlay from Takeover), disabled otherwise.
-- opts: { height, maxWidth }.
function Queue.BuildNextButton(parent, opts)
    opts = opts or {}
    local b = UI.Button(parent, "Queue is empty", function(self)
        -- The craft call runs inside this click. A first "open" press with the
        -- Auction House open only asks; its line goes to the tooltip / label.
        Queue.CraftNextClick("click", self)
    end, { height = opts.height })
    capWidth(b)
    b.esMaxW = opts.maxWidth
    UI.AttachTooltip(b, nextTooltip, nextTooltipBody)
    -- After the secure overlay opened a profession, show the new state at once.
    b.esAfterOpen = function() requestNext() end
    ns.HookScript(b, "OnShow", function(self)
        paintNext(self, nextState)
    end, "craft next show")
    nextButtons[#nextButtons + 1] = b
    paintNext(b, nextState or computeNext())
    return b
end

-- Shared by the card and the bar: summary texts and the Shopping list button.
local function shopToggle(anchor, compact)
    local Shopping = SH()
    if Shopping and type(Shopping.TogglePopover) == "function" then
        Shopping.TogglePopover(anchor, { compact = compact })
    else
        ns.Print("the shopping list isn't available.")
    end
end

local function paintSummary(f)
    local s = Queue.Summary()
    f.esSummary:SetText(s.text)
    f.esMiss:SetText(s.missText)
    UI.SetTextStyle(f.esMiss, nil, s.missingCount > 0 and "warn" or "good")
end

-- Queue chips (the mockups' .qchip): class dot, "N × Recipe", remove ×.
local function makeChip(card)
    local c = CreateFrame("Frame", nil, card.esChips)
    c:SetHeight(26)
    c:EnableMouse(true)
    UI.Backdrop(c, "pill")
    Theme.Register(c, function(self) UI.PaintBackdrop(self, "raised", nil, "border", nil) end)
    c.esDot = UI.Dot(c, 7, "textDim", "OVERLAY")
    c.esDot:SetPoint("LEFT", c, "LEFT", 9, 0)
    c.esText = UI.Text(c, "small", "text")
    c.esText:SetPoint("LEFT", c.esDot, "RIGHT", 6, 0)
    c.esX = UI.IconButton(c, "close", "Remove from queue", function(self)
        local i = self:GetParent().esIndex
        if i then Queue.Remove(i) end
    end, { glyph = true, size = 18, iconSize = 12 })
    c.esX:SetPoint("RIGHT", c, "RIGHT", -4, 0)
    UI.AttachTooltip(c, function(self) return self.esTipTitle2 end, function(self) return self.esTipBody2 end)
    return c
end

local function layoutChips(card)
    local q = list() or {}
    local row = card.esChips
    local width = row:GetWidth() or 0
    card.esEmpty:SetShown(#q == 0)
    local x, shown = 0, 0
    -- Room kept for "+N more" whenever something might not fit.
    card.esMore:SetText("+" .. #q .. " more")
    local reserve = card.esMore:GetUnboundedStringWidth() + 8
    for i, e in ipairs(q) do
        local c = card.esChipPool[i]
        if not c then
            c = makeChip(card)
            card.esChipPool[i] = c
        end
        local r, p = recipeOf(e.charKey, e.recipeID)
        local name = r and r.name or "unknown recipe"
        c.esText:SetText((tonumber(e.count) or 0) .. TIMES .. name)
        c.esDot.esColor = classColor(e.charKey)
        c.esDot:SetVertexColor(Theme.Color(c.esDot.esColor))
        c.esIndex = i
        c.esTipTitle2 = (tonumber(e.count) or 0) .. TIMES .. name
        c.esTipBody2 = charName(e.charKey) .. (p and (MIDDOT .. profName(p, e.charKey)) or "")
        local w = math.floor(c.esText:GetUnboundedStringWidth() + 9 + 7 + 6 + 4 + 18 + 4)
        c:SetWidth(w)
        local last = (i == #q)
        local limit = width - (last and 0 or reserve)
        if x + w <= limit then
            c:ClearAllPoints()
            c:SetPoint("LEFT", row, "LEFT", x, 0)
            c:Show()
            x = x + w + 6
            shown = i
        else
            c:Hide()
        end
        if shown < i then
            -- Once one is hidden, hide the rest (keep the queue order).
            for j = i + 1, #card.esChipPool do card.esChipPool[j]:Hide() end
            break
        end
    end
    for j = #q + 1, #card.esChipPool do card.esChipPool[j]:Hide() end
    local more = #q - shown
    card.esMore:SetShown(more > 0)
    if more > 0 then
        card.esMore:SetText("+" .. more .. " more")
        card.esMore:ClearAllPoints()
        card.esMore:SetPoint("LEFT", row, "LEFT", x, 0)
    end
end

local function refreshCard(card)
    if not card:IsVisible() then card.esDirty = true return end
    card.esDirty = false
    paintSummary(card)
    if card.esChips then
        layoutChips(card)
        card.esBuy:SetEnabled(Queue.Summary().missingCount > 0)
    end
    local w = card:GetWidth() or 0
    if card.esNext and w > 0 then
        card.esNext.esMaxW = math.floor(w * (card.esChips and 0.5 or 0.42))
        card.esNext:SetLabel(card.esNext.esText:GetText())
    end
end

local function refreshCards()
    for _, card in ipairs(cards) do refreshCard(card) end
end

local function cardsSoon()
    summaryCache = nil
    ns.Debounce("craft queue cards", 0.1, refreshCards, "craft queue cards")
end

local function hookCard(card)
    ns.HookScript(card, "OnShow", function(self) refreshCard(self) end, "queue card show")
    UI.Script(card, "OnSizeChanged", function(self) if self:IsVisible() then refreshCard(self) end end, "queue card size")
    cards[#cards + 1] = card
end

-- The Recipes page queue card (mockup Professions.dc.html). D anchors its
-- top, left and right; its height is :GetDesiredHeight().
function Queue.BuildCard(parent)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    local PADX, PADY, GAP = 12, 11, 9

    local title = UI.Text(card, "head", "text", { text = "Queue" })
    title:SetPoint("LEFT", card, "TOPLEFT", PADX, -PADY - 13)   -- centred on the 26-high header row
    local shop = UI.Button(card, "Shopping list", function(self) shopToggle(self, false) end,
        { height = 26, role = "small", tooltip = "Shopping list", tooltipBody = "Everything the queue still needs, and what it costs." })
    shop:SetPoint("TOPRIGHT", card, "TOPRIGHT", -PADX, -PADY)
    card.esMiss = UI.Text(card, "small", "warn", { justify = "RIGHT" })
    card.esMiss:SetPoint("RIGHT", shop, "LEFT", -10, 0)
    card.esSummary = UI.Text(card, "small", "textDim")
    card.esSummary:SetPoint("LEFT", title, "RIGHT", 10, 0)
    card.esSummary:SetPoint("RIGHT", card.esMiss, "LEFT", -10, 0)

    local chips = CreateFrame("Frame", nil, card)
    chips:SetHeight(28)
    chips:SetPoint("TOPLEFT", card, "TOPLEFT", PADX, -PADY - 26 - GAP)
    chips:SetPoint("TOPRIGHT", card, "TOPRIGHT", -PADX, -PADY - 26 - GAP)
    card.esChips = chips
    card.esChipPool = {}
    card.esMore = UI.Text(chips, "small", "textDim")
    card.esEmpty = UI.Text(chips, "small", "textDim", { text = "Nothing queued. Pick a recipe and press Add to queue." })
    card.esEmpty:SetPoint("LEFT", chips, "LEFT", 0, 0)
    card.esEmpty:SetPoint("RIGHT", chips, "RIGHT", 0, 0)

    card.esBuy = UI.Button(card, "Buy missing", function()
        call(SH(), "ShopAtAH")
    end, { tooltip = "Buy missing", tooltipBody = "Opens the shopping list on the auction house pages. Each buy is one press." })
    card.esBuy:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PADX, PADY)
    card.esNext = Queue.BuildNextButton(card, { height = 34 })
    card.esNext:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -PADX, PADY)
    local hint = UI.Text(card, "small", "textDim", { text = "One press each. Bind a key in Key Bindings." })
    hint:SetPoint("LEFT", card.esBuy, "RIGHT", 8, 0)
    hint:SetPoint("RIGHT", card.esNext, "LEFT", -8, 0)

    function card:GetDesiredHeight()
        return PADY + 26 + GAP + 28 + GAP + 34 + PADY
    end
    card:SetHeight(card:GetDesiredHeight())
    hookCard(card)
    return card
end

-- The compact window's footer (mockup ProfessionWindow.dc.html), 44 high.
-- D anchors it to the window's bottom edge.
function Queue.BuildBar(parent)
    local bar = CreateFrame("Frame", nil, parent)
    bar:SetHeight(44)
    UI.Backdrop(bar, "fit")
    Theme.Register(bar, function(self) UI.PaintBackdrop(self, "sunk", nil, nil, nil) end)
    local rule = UI.Divider(bar, false, "line")
    rule:SetPoint("TOPLEFT", bar, "TOPLEFT", 0, 0)
    rule:SetPoint("TOPRIGHT", bar, "TOPRIGHT", 0, 0)

    local title = UI.Text(bar, "head", "text", { text = "Queue" })
    title:SetPoint("LEFT", bar, "LEFT", 12, 0)
    bar.esNext = Queue.BuildNextButton(bar, { height = 32 })
    bar.esNext:SetPoint("RIGHT", bar, "RIGHT", -12, 0)
    local shop = UI.Button(bar, "Shopping list", function(self) shopToggle(self, true) end,
        { tooltip = "Shopping list", tooltipBody = "Everything the queue still needs, and what it costs." })
    shop:SetPoint("RIGHT", bar.esNext, "LEFT", -10, 0)
    bar.esSummary = UI.Text(bar, "small", "textDim")
    bar.esSummary:SetPoint("LEFT", title, "RIGHT", 10, 0)
    bar.esMiss = UI.Text(bar, "small", "warn")
    bar.esMiss:SetPoint("LEFT", bar.esSummary, "RIGHT", 10, 0)
    bar.esMiss:SetPoint("RIGHT", shop, "LEFT", -10, 0)
    hookCard(bar)
    return bar
end

---------------------------------------------------------------------------
-- Signals and events
---------------------------------------------------------------------------

ns.Listen("PlayerReady", function()
    ns.AfterCombat(createKeyButton, "craft next button")
    requestNext()
end, "craft queue ready")
ns.Listen("SetupDone", function() cardsSoon() requestNext() end, "craft queue setup")

ns.Listen("CraftQueueChanged", cardsSoon, "craft queue cards")
ns.Listen("CraftCostsChanged", function() cardsSoon() requestNext() end, "craft queue costs")
ns.Listen("InventoryChanged", function() cardsSoon() requestNext() end, "craft queue bags")
ns.Listen("RecipesUpdated", function() cardsSoon() requestNext() end, "craft queue recipes")
ns.Listen("ProfessionOpened", function() requestNext() end, "craft queue opened")
ns.Listen("ProfessionClosed", function()
    if run then endSoon("profession closed") end
    requestNext()
end, "craft queue closed")
ns.Listen("MarketChanged", function() cardsSoon() requestNext() end, "craft queue market")
-- The direct open failed: the key's spell and the buttons' overlays take over.
ns.Listen("ProfessionOpenFallback", function() refreshNext(true) end, "craft queue open fallback")
-- The key's spell is off while a quiet read runs (keySpell).
ns.Listen("ProfessionReadChanged", function() requestNext() end, "craft queue read changed")
-- Two presses while the Auction House is open: the armed look, the key's
-- spell (fallback) and the tooltip follow the confirm and the AH.
local function confirmChanged()
    refreshNext(true)
    for _, b in ipairs(nextButtons) do
        if b:IsVisible() and GameTooltip:GetOwner() == b then ExecuteFrameScript(b, "OnEnter") end
    end
end
ns.Listen("ProfessionOpenConfirm", confirmChanged, "craft queue open confirm")
ns.Listen("AHOpened", confirmChanged, "craft queue ah opened")
ns.Listen("AHClosed", confirmChanged, "craft queue ah closed")
ns.Listen("ThemeChanged", cardsSoon, "craft queue theme")   -- chip widths follow the font

ns.On("PLAYER_REGEN_DISABLED", function()
    inCombat = true
    refreshNext(true)
end, "craft queue combat")
ns.On("PLAYER_REGEN_ENABLED", function()
    inCombat = false
    -- Takeover put back the overlays it still wants; repaint drops stale wishes.
    refreshNext(true)
end, "craft queue combat end")

---------------------------------------------------------------------------
-- Probe (read-only: never crafts)
---------------------------------------------------------------------------

ns.Probe.Register("craft", function(add)
    local q = list()
    add("queue: %d entries; next: %s (%s)", q and #q or 0, nextState and nextState.kind or "?",
        nextState and nextState.label or "-")
    if run then
        add("run: recipe %s, %d/%d, from queue %s, ending %s", tostring(run.recipeID), run.done, run.total,
            tostring(run.fromQueue), tostring(run.ending == true))
    else
        add("run: none")
    end
    if lastRun then
        add("last run: recipe %s, %d/%d, ended: %s (T21)", tostring(lastRun.recipeID), lastRun.done,
            lastRun.total, tostring(lastRun.reason))
    end
    local c = probe.lastCall
    if c then
        add("last %s(%s, %d) from %s at %s, target %s: %s (T17, T25)", c.fn, tostring(c.recipeID), c.n,
            c.from, c.at, c.target, c.ok and "ok" or ("error " .. tostring(c.err)))
    else
        add("no craft call yet this session (T17)")
    end
    add("ADDON_ACTION_BLOCKED/FORBIDDEN for us: %s (T17)", probe.blocked or "never")
    local remaining
    if C_TradeSkillUI and C_TradeSkillUI.GetRemainingRecasts then
        local ok, n = pcall(C_TradeSkillUI.GetRemainingRecasts)
        remaining = ok and n or "error"
    end
    add("GetRemainingRecasts now: %s, at the last stop: %s (T21)", tostring(remaining), tostring(probe.lastRemaining))
    add("events in the last run: %s (T21)", #probe.events > 0 and table.concat(probe.events, "; ") or "none")
    if probe.lastResult then
        add("last crafted result: itemID %s, quantity %s (T22)", tostring(probe.lastResult.itemID),
            tostring(probe.lastResult.quantity))
    end
    add("combat: %s", tostring(isCombat()))
    local kb = _G[KEY_BUTTON]
    local key = GetBindingKey("CLICK " .. KEY_BUTTON .. ":LeftButton")
    add("key button: %s, bound key: %s, type: %s, spell: %s (T10, T16)", tostring(kb ~= nil), tostring(key),
        tostring(kb and kb:GetAttribute("type")), tostring(kb and kb:GetAttribute("spell")))
    local rid = (run and run.recipeID) or (nextState and nextState.enchant and nextState.recipeID)
    if not rid then
        for id in pairs(targets) do rid = id break end
    end
    if rid then
        local row = recipeOf(me(), rid)
        if row and row.enchant then
            local list2 = Queue.EnchantTargets(rid)
            local eq = 0
            for _, t in ipairs(list2) do if t.equipped then eq = eq + 1 end end
            add("enchant targets for %s: %d (%d equipped) (T25)", tostring(row.name), #list2, eq)
        end
    else
        add("no enchant recipe in view for the target count (T25)")
    end
    add("visible Craft next buttons: %d, cards: %d", #nextButtons, #cards)
end)
