-- EmberSoul Coffers: what an item disenchants into (GPL-3.0, see Core.lua).
--
-- Data only, no UI. Our own table, written fresh from the well-known rules
-- of the level-60 game (plan decision 14): what a disenchant gives depends on
-- the item's quality (2 uncommon, 3 rare, 4 epic), its item level band and,
-- for uncommon items, whether it is armour or a weapon:
--   * uncommon armour: mostly dust, some essence, a small chance of a shard;
--   * uncommon weapons: the same materials, essence and dust chances swapped;
--   * rare: one shard (a tiny chance of a Nexus Crystal at the top);
--   * epic: several shards, or Nexus Crystals from item level 56.
-- The Enchanting skill needed goes by item level. Forever may differ from
-- the original game (plan T33, T34): every outcome says estimated = true and
-- the tooltip shows its numbers with "~". UNVERIFIED (T33)
--
-- Item data comes from C_Item.GetItemInfo (ItemDocumentation.lua:626-650:
-- quality 3rd, itemLevel 4th, equipLoc 9th, classID 12th, subclassID 13th).
-- When it is not loaded yet, C_Item.RequestLoadItemDataByID asks for it and
-- the call returns nil (the next hover has it).
--
-- Enchanting is skill line 333 (Blizzard_GlueXML/Mainline/CharacterServices.lua
-- lists it with Tailoring 197 as the cloth classes' professions). The skill
-- per character is the one Craft/Recipes.lua saves in chars[k].prof[333].
--
-- Public (contract 3.4): Disenchant.Outcomes(itemID), Disenchant.Value(itemID),
-- Disenchant.SkillOf(charKey), Disenchant.WhoCan(skill, meOnly),
-- Disenchant.MATERIALS. Extras: Disenchant.MaterialName(itemID),
-- Disenchant.ENCHANTING (333), Disenchant.UsualOf(itemID),
-- Disenchant.PctText(chance). Probe: "disenchant".

local ADDON, ns = ...
ns.Disenchant = ns.Disenchant or {}
local Disenchant = ns.Disenchant
local Data = ns.Data

local floor = math.floor
local HUGE = math.huge

Disenchant.ENCHANTING = 333   -- Enchanting skill line

local CLASS_WEAPON, CLASS_ARMOUR = 2, 4
local SUBCLASS_FISHING_POLE = 20       -- weapon subclass: fishing poles do not disenchant
local NOT_DISENCHANTABLE_SLOTS = { INVTYPE_BODY = true, INVTYPE_TABARD = true } -- shirts, tabards

---------------------------------------------------------------------------
-- Materials. Item ids from the level-60 game; the English name is only a
-- fallback until the game's own (localised) name has loaded. The probe
-- checks every id against the client's item data (T33).
---------------------------------------------------------------------------

local M = {
    STRANGE_DUST = 10940, SOUL_DUST = 11083, VISION_DUST = 11137,
    DREAM_DUST = 11176, ILLUSION_DUST = 16204,
    LESSER_MAGIC = 10938, GREATER_MAGIC = 10939,
    LESSER_ASTRAL = 10998, GREATER_ASTRAL = 11082,
    LESSER_MYSTIC = 11134, GREATER_MYSTIC = 11135,
    LESSER_NETHER = 11174, GREATER_NETHER = 11175,
    LESSER_ETERNAL = 16202, GREATER_ETERNAL = 16203,
    SMALL_GLIMMERING = 10978, LARGE_GLIMMERING = 11084,
    SMALL_GLOWING = 11138, LARGE_GLOWING = 11139,
    SMALL_RADIANT = 11177, LARGE_RADIANT = 11178,
    SMALL_BRILLIANT = 14343, LARGE_BRILLIANT = 14344,
    NEXUS = 20725,
}

local NAMES = {
    [M.STRANGE_DUST] = "Strange Dust", [M.SOUL_DUST] = "Soul Dust", [M.VISION_DUST] = "Vision Dust",
    [M.DREAM_DUST] = "Dream Dust", [M.ILLUSION_DUST] = "Illusion Dust",
    [M.LESSER_MAGIC] = "Lesser Magic Essence", [M.GREATER_MAGIC] = "Greater Magic Essence",
    [M.LESSER_ASTRAL] = "Lesser Astral Essence", [M.GREATER_ASTRAL] = "Greater Astral Essence",
    [M.LESSER_MYSTIC] = "Lesser Mystic Essence", [M.GREATER_MYSTIC] = "Greater Mystic Essence",
    [M.LESSER_NETHER] = "Lesser Nether Essence", [M.GREATER_NETHER] = "Greater Nether Essence",
    [M.LESSER_ETERNAL] = "Lesser Eternal Essence", [M.GREATER_ETERNAL] = "Greater Eternal Essence",
    [M.SMALL_GLIMMERING] = "Small Glimmering Shard", [M.LARGE_GLIMMERING] = "Large Glimmering Shard",
    [M.SMALL_GLOWING] = "Small Glowing Shard", [M.LARGE_GLOWING] = "Large Glowing Shard",
    [M.SMALL_RADIANT] = "Small Radiant Shard", [M.LARGE_RADIANT] = "Large Radiant Shard",
    [M.SMALL_BRILLIANT] = "Small Brilliant Shard", [M.LARGE_BRILLIANT] = "Large Brilliant Shard",
    [M.NEXUS] = "Nexus Crystal",
}

Disenchant.MATERIALS = {}
for _, id in pairs(M) do Disenchant.MATERIALS[id] = true end

-- Keep the materials' prices through pruning: the disenchant value needs them.
Data.AddKeepCheck(function(itemID) return Disenchant.MATERIALS[itemID] == true end)

---------------------------------------------------------------------------
-- The table. Each band: lo..hi item level, and its outcomes as
-- { itemID, chance (0-1), min, max }. Uncommon bands list armour and weapon
-- separately; rare and epic outcomes are the same for both.
---------------------------------------------------------------------------

-- An uncommon band: dust, essence and (from item level 16) a shard. Armour
-- gives dust 75% / essence 20% / shard 5%; weapons swap dust and essence.
-- The first band has no shard: 80% / 20%.
local function uncommon(lo, hi, dust, dMin, dMax, ess, eMin, eMax, shard)
    local main, side = 0.75, 0.20
    if not shard then main, side = 0.80, 0.20 end
    local armour = { { dust, main, dMin, dMax }, { ess, side, eMin, eMax } }
    local weapon = { { ess, main, eMin, eMax }, { dust, side, dMin, dMax } }
    if shard then
        armour[3] = { shard, 0.05, 1, 1 }
        weapon[3] = { shard, 0.05, 1, 1 }
    end
    return { lo = lo, hi = hi, armour = armour, weapon = weapon }
end

local function same(lo, hi, list)
    return { lo = lo, hi = hi, armour = list, weapon = list }
end

local BANDS = {
    [2] = {
        uncommon(1, 15, M.STRANGE_DUST, 1, 2, M.LESSER_MAGIC, 1, 2, nil),
        uncommon(16, 20, M.STRANGE_DUST, 2, 3, M.GREATER_MAGIC, 1, 2, M.SMALL_GLIMMERING),
        uncommon(21, 25, M.STRANGE_DUST, 4, 6, M.LESSER_ASTRAL, 1, 2, M.SMALL_GLIMMERING),
        uncommon(26, 30, M.SOUL_DUST, 1, 2, M.GREATER_ASTRAL, 1, 2, M.LARGE_GLIMMERING),
        uncommon(31, 35, M.SOUL_DUST, 2, 5, M.LESSER_MYSTIC, 1, 2, M.SMALL_GLOWING),
        uncommon(36, 40, M.VISION_DUST, 1, 2, M.GREATER_MYSTIC, 1, 2, M.LARGE_GLOWING),
        uncommon(41, 45, M.VISION_DUST, 2, 5, M.LESSER_NETHER, 1, 2, M.SMALL_RADIANT),
        uncommon(46, 50, M.DREAM_DUST, 1, 2, M.GREATER_NETHER, 1, 2, M.LARGE_RADIANT),
        uncommon(51, 55, M.DREAM_DUST, 2, 5, M.LESSER_ETERNAL, 1, 2, M.SMALL_BRILLIANT),
        uncommon(56, 60, M.ILLUSION_DUST, 1, 2, M.GREATER_ETERNAL, 1, 2, M.LARGE_BRILLIANT),
        uncommon(61, HUGE, M.ILLUSION_DUST, 2, 5, M.GREATER_ETERNAL, 2, 3, M.LARGE_BRILLIANT),
    },
    [3] = {
        same(1, 25, { { M.SMALL_GLIMMERING, 1, 1, 1 } }),
        same(26, 30, { { M.LARGE_GLIMMERING, 1, 1, 1 } }),
        same(31, 35, { { M.SMALL_GLOWING, 1, 1, 1 } }),
        same(36, 40, { { M.LARGE_GLOWING, 1, 1, 1 } }),
        same(41, 45, { { M.SMALL_RADIANT, 1, 1, 1 } }),
        same(46, 50, { { M.LARGE_RADIANT, 1, 1, 1 } }),
        same(51, 55, { { M.SMALL_BRILLIANT, 0.995, 1, 1 }, { M.NEXUS, 0.005, 1, 1 } }),
        same(56, HUGE, { { M.LARGE_BRILLIANT, 0.995, 1, 1 }, { M.NEXUS, 0.005, 1, 1 } }),
    },
    [4] = {
        same(1, 45, { { M.SMALL_RADIANT, 1, 2, 4 } }),
        same(46, 50, { { M.LARGE_RADIANT, 1, 2, 4 } }),
        same(51, 55, { { M.SMALL_BRILLIANT, 1, 2, 4 } }),
        same(56, 60, { { M.NEXUS, 1, 1, 1 } }),
        same(61, HUGE, { { M.NEXUS, 1, 1, 2 } }),
    },
}

-- Enchanting skill needed, by the item's level (the same scale for every
-- quality). { highest item level, skill }.
local SKILL = {
    { 20, 1 }, { 25, 25 }, { 30, 50 }, { 35, 75 }, { 40, 100 },
    { 45, 125 }, { 50, 150 }, { 55, 175 }, { 60, 200 }, { HUGE, 225 },
}

local function skillFor(ilvl)
    for _, s in ipairs(SKILL) do
        if ilvl <= s[1] then return s[2] end
    end
    return SKILL[#SKILL][2]
end

local function bandFor(quality, ilvl)
    local list = BANDS[quality]
    if not list then return nil end
    for _, b in ipairs(list) do
        if ilvl >= b.lo and ilvl <= b.hi then return b end
    end
    return nil
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function num(v)
    if ns.IsSecret(v) or type(v) ~= "number" or v ~= v then return nil end
    return v
end

local function requestLoad(itemID)
    if C_Item and type(C_Item.RequestLoadItemDataByID) == "function" then
        pcall(C_Item.RequestLoadItemDataByID, itemID)
    end
end

-- The game's name for a material, else our English fallback.
function Disenchant.MaterialName(itemID)
    local ok, name = pcall(C_Item.GetItemInfo, itemID)
    if ok and type(name) == "string" and not ns.IsSecret(name) and name ~= "" then return name end
    requestLoad(itemID)
    return NAMES[itemID] or ("Item " .. tostring(itemID))
end

-- "75%", "5%", "0.5%": a chance for display.
function Disenchant.PctText(chance)
    local p = floor((tonumber(chance) or 0) * 1000 + 0.5) / 10
    if p == floor(p) then return string.format("%d%%", p) end
    return string.format("%.1f%%", p)
end

---------------------------------------------------------------------------
-- Outcomes and value
---------------------------------------------------------------------------

-- [itemID] = { list, info } or false (not disenchantable). Item data does not
-- change, so a result is kept for the session; unloaded items are not cached.
local outcomeCache = {}

local function build(itemID)
    local ok, name, _, quality, ilvl, _, _, _, _, equipLoc, _, _, classID, subclassID =
        pcall(C_Item.GetItemInfo, itemID)
    if not ok or name == nil then
        requestLoad(itemID)
        return nil, true -- not loaded yet: try again later
    end
    if ns.AnySecret(name, quality, ilvl, equipLoc, classID, subclassID) then return nil, true end
    quality, ilvl, classID = num(quality), num(ilvl), num(classID)
    if not quality or not ilvl or not classID then return false end
    if quality < 2 or quality > 4 then return false end
    if classID ~= CLASS_WEAPON and classID ~= CLASS_ARMOUR then return false end
    if classID == CLASS_WEAPON and subclassID == SUBCLASS_FISHING_POLE then return false end
    if type(equipLoc) ~= "string" or equipLoc == "" or NOT_DISENCHANTABLE_SLOTS[equipLoc] then return false end

    local band = bandFor(quality, ilvl)
    if not band then return false end
    local kind = (classID == CLASS_WEAPON) and "weapon" or "armour"
    local list = {}
    for _, o in ipairs(band[kind]) do
        list[#list + 1] = { itemID = o[1], chance = o[2], min = o[3], max = o[4], avg = (o[3] + o[4]) / 2 }
    end
    table.sort(list, function(a, b) return a.chance > b.chance end)
    local info = { skill = skillFor(ilvl), quality = quality, ilvl = ilvl, kind = kind, estimated = true }
    return { list = list, info = info }
end

-- list, info or nil. list = { { itemID, chance (0-1), avg, min, max }, ... }
-- by chance, highest first; info = { skill, quality, ilvl, kind, estimated }.
-- nil when the item does not disenchant, or its data is still loading.
-- The tables returned are shared: read them, do not change them.
function Disenchant.Outcomes(itemID)
    itemID = tonumber(itemID)
    if not itemID or ns.IsSecret(itemID) then return nil end
    local cached = outcomeCache[itemID]
    if cached == nil then
        local r, retry = build(itemID)
        if r == nil and retry then return nil end
        cached = r or false
        outcomeCache[itemID] = cached
    end
    if not cached then return nil end
    return cached.list, cached.info
end

-- A material's usual AH price, or nil.
local function usualOf(itemID)
    local P = ns.Prices
    local v = P and P.GetUsual and P.GetUsual(itemID)
    v = num(v)
    if v and v > 0 then return v end
    return nil
end
Disenchant.UsualOf = usualOf

-- copper, allPriced: expected value of one disenchant at usual AH prices
-- (before the AH cut). nil when no material has a price.
function Disenchant.Value(itemID)
    local list = Disenchant.Outcomes(itemID)
    if not list then return nil end
    local total, priced, all = 0, 0, true
    for _, o in ipairs(list) do
        local u = usualOf(o.itemID)
        if u then
            total = total + o.chance * o.avg * u
            priced = priced + 1
        else
            all = false
        end
    end
    if priced == 0 then return nil end
    return floor(total + 0.5), all
end

---------------------------------------------------------------------------
-- Who can disenchant
---------------------------------------------------------------------------

-- Tooltips ask often: liveSkill and WhoCan answers are kept until skills,
-- recipes or the market change. liveCache: false = asked, none found.
local liveCache = nil
local whoCache = {} -- skill .. "m" (me only) -> { charKey, name } or false

local function clearWho()
    whoCache = {}
end
local function clearSkills()
    liveCache = nil
    whoCache = {}
end
ns.Listen("RecipesUpdated", clearSkills, "disenchant skills")
ns.Listen("MarketChanged", clearWho, "disenchant who")
ns.Listen("DataReady", clearSkills, "disenchant data")
ns.Listen("PlayerReady", clearSkills, "disenchant ready")
ns.On("SKILL_LINES_CHANGED", clearSkills, "disenchant skill lines")

-- Live Enchanting skill of this character from the skill bars (used only
-- when nothing is saved yet, e.g. before setup). UNVERIFIED (T34)
local readLiveSkill
local function liveSkill()
    if liveCache == nil then liveCache = readLiveSkill() or false end
    return liveCache or nil
end

readLiveSkill = function()
    if type(GetProfessions) ~= "function" or type(GetProfessionInfo) ~= "function" then return nil end
    -- Up to five indices (two professions, then secondary skills); any may be nil.
    local ok, a, b, c, d, e = pcall(GetProfessions)
    if not ok then return nil end
    local indices = { a, b, c, d, e }
    for i = 1, 5 do
        local idx = num(indices[i])
        if idx then
            local okI, _, _, rank, _, _, _, skillLine = pcall(GetProfessionInfo, idx)
            if okI and num(skillLine) == Disenchant.ENCHANTING then return num(rank) end
        end
    end
    return nil
end

-- Enchanting skill of a character, or nil. Saved per character by
-- Craft/Recipes.lua (chars[k].prof[333].skill); a profession saved under
-- another id but named "Enchanting" also counts. UNVERIFIED (T34)
function Disenchant.SkillOf(charKey)
    local db = Data.db
    local c = db and type(db.chars) == "table" and charKey and db.chars[charKey]
    local prof = type(c) == "table" and type(c.prof) == "table" and c.prof or nil
    if prof then
        local p = prof[Disenchant.ENCHANTING]
        if type(p) == "table" and num(p.skill) then return p.skill end
        for _, q in pairs(prof) do
            if type(q) == "table" and q.name == "Enchanting" and num(q.skill) then return q.skill end
        end
    end
    if charKey ~= nil and charKey == Data.CharKey() then return liveSkill() end
    return nil
end

-- Characters on this market, me first: { { charKey, name, isMe }, ... }.
-- Uses Data.CharsOnMarket when it exists (added in chunk 3), else reads
-- the saved characters directly.
local function charsOnMarket()
    if type(Data.CharsOnMarket) == "function" then
        local ok, list = pcall(Data.CharsOnMarket)
        if ok and type(list) == "table" then return list end
    end
    local out = {}
    local me = Data.CharKey()
    local mk = Data.MarketKey()
    local db = Data.db
    if me then
        local c = db and db.chars and db.chars[me]
        out[1] = { charKey = me, name = (type(c) == "table" and c.name) or UnitName("player"), isMe = true }
    end
    local others = {}
    if db and type(db.chars) == "table" then
        for key, c in pairs(db.chars) do
            if key ~= me and type(c) == "table" and (c.market == nil or c.market == mk) then
                others[#others + 1] = { charKey = key, name = c.name or key, isMe = false }
            end
        end
    end
    table.sort(others, function(x, y) return tostring(x.name) < tostring(y.name) end)
    for _, o in ipairs(others) do out[#out + 1] = o end
    return out
end

-- charKey, name of the first character (me first) with Enchanting >= skill,
-- or nil. meOnly: only this character counts (soulbound items cannot be
-- passed to an alt).
local function findWho(skill, meOnly)
    for _, ch in ipairs(charsOnMarket()) do
        if ch.isMe or not meOnly then
            local s = Disenchant.SkillOf(ch.charKey)
            if s and s >= skill then return ch.charKey, ch.name end
        end
        if meOnly and ch.isMe then break end
    end
    return nil
end

function Disenchant.WhoCan(skill, meOnly)
    skill = num(skill)
    if not skill then return nil end
    local key = skill .. (meOnly and "m" or "")
    local hit = whoCache[key]
    if hit == nil then
        local charKey, name = findWho(skill, meOnly)
        hit = charKey and { charKey, name } or false
        -- Before the character key is known there is nothing worth keeping.
        if Data.CharKey() then whoCache[key] = hit end
    end
    if not hit then return nil end
    return hit[1], hit[2]
end

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

local QUALITY_NAME = { [2] = "uncommon", [3] = "rare", [4] = "epic" }

ns.Probe.Register("disenchant", function(add)
    local parts = {}
    for q = 2, 4 do parts[#parts + 1] = QUALITY_NAME[q] .. " " .. #BANDS[q] end
    add("table bands: %s (estimated, T33)", table.concat(parts, ", "))

    -- Material ids against the client's item data, and their prices.
    local priced, total, wrong, loading = 0, 0, {}, 0
    local ids = {}
    for id in pairs(Disenchant.MATERIALS) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        total = total + 1
        if usualOf(id) then priced = priced + 1 end
        local ok, name = pcall(C_Item.GetItemInfo, id)
        if ok and type(name) == "string" and not ns.IsSecret(name) then
            if name ~= NAMES[id] then wrong[#wrong + 1] = id .. "=" .. name end
        else
            loading = loading + 1
            requestLoad(id)
        end
    end
    add("materials: %d, priced %d, still loading %d (run again)", total, priced, loading)
    if #wrong > 0 then
        add("names differ from our table (other language, or a wrong id): %s", table.concat(wrong, "; "))
    else
        add("every loaded material id has the expected name")
    end

    -- Enchanting skill per character (T34).
    local chars = {}
    for _, ch in ipairs(charsOnMarket()) do
        chars[#chars + 1] = tostring(ch.name) .. " " .. tostring(Disenchant.SkillOf(ch.charKey) or "-")
    end
    add("Enchanting (skill line %d): %s (T34)", Disenchant.ENCHANTING,
        #chars > 0 and table.concat(chars, ", ") or "no characters yet")

    -- The item in GameTooltip (T33).
    local ok, name, link = pcall(GameTooltip.GetItem, GameTooltip)
    local id = ok and not ns.AnySecret(name, link) and type(link) == "string" and tonumber(link:match("item:(%d+)"))
    if not id then
        add("hover a green, blue or purple weapon or armour piece, then run this again (T33)")
        return
    end
    local list, info = Disenchant.Outcomes(id)
    if not list then
        add("%s: does not disenchant, or its data is loading", tostring(link))
        return
    end
    add("%s: %s %s, item level %d, skill %d", tostring(link), QUALITY_NAME[info.quality] or "?",
        info.kind, info.ilvl, info.skill)
    for _, o in ipairs(list) do
        add("  %s %s x%s-%s (id %d), usual %s", Disenchant.PctText(o.chance),
            Disenchant.MaterialName(o.itemID), o.min, o.max, o.itemID, tostring(usualOf(o.itemID) or "-"))
    end
    local v, all = Disenchant.Value(id)
    local who = Disenchant.WhoCan(info.skill)
    add("value %s copper (all priced: %s), who can: %s", tostring(v), tostring(all), tostring(who or "nobody"))
end)
