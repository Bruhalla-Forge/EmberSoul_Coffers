-- EmberSoul Coffers: saved variables (GPL-3.0, see Core.lua).
--
-- One account-wide table, EmberSoulCoffersDB, with per-character parts inside
-- (plan section 5). This file:
--   * fills defaults without overwriting saved values,
--   * migrates old versions in order, and runs read-only when the saved
--     table comes from a newer version of the addon,
--   * owns the market and character keys. Keys are fixed before any data is
--     written: price, inventory and scan writes stay off (ns.Data.CanWrite)
--     until Welcome has chosen the market,
--   * prunes old price history, spread across frames.
--
-- Lifecycle signals: "DataReady" (db) at ADDON_LOADED, "PlayerReady" (me)
-- at PLAYER_LOGIN, "SetupDone" (marketKey), "MarketChanged" (new, old),
-- "LookChanged" (lookName), "SettingsChanged" (path, value).

local ADDON, ns = ...
local Data = ns.Data

Data.SCHEMA = 1        -- bump when the saved shape changes, and add a migration
Data.ready = false     -- true after ADDON_LOADED
Data.readOnly = false  -- true when the saved table is newer than this code
Data.db = nil

local db               -- local alias of Data.db
local me = {}          -- who is logged in: name, realm, class, classFile, faction, region

local DAY = 86400
Data.KEEP_DAYS = 90      -- daily price points kept this long, then folded into weeks
Data.KEEP_WEEKS = 104    -- weekly points kept this long
Data.EXPIRE_DAYS = 180   -- items unseen this long are dropped (unless kept)

---------------------------------------------------------------------------
-- Defaults (plan section 5). Each chunk creates only what it uses.
-- Chunk 2 (professions) adds:
--   settings.craft = { filters, make, compact, autoRead }  page filters, compact window spot, read on Crafting click
--   client = { directOpenBlocked = buildNumber }   OpenTradeSkill blocked on this client build (Craft/Takeover.lua)
--   client.readClosesAH = "build@width"  opening a profession closed the AH on this build and screen width (Craft/Takeover.lua)
--   vendor = { [itemID] = copperEach }              merchant buy prices seen
--   shopping = { items = { [itemID] = qty },        added by hand
--                queue = { { recipeID, charKey, count }, ... } }   the craft queue (named fields)
--   chars[charKey].prof = { [skillLineID] = {...} } recipe cache, made on demand by Craft/Recipes.lua
--   chars[charKey].lastProf = skillLineID           last profession opened on this character (Craft/Takeover.lua), set on use, nil until then
-- All additive: Data.Fill creates them on old saved tables, so no migration.
-- Reserved for chunk 3, not created yet: chars[charKey].money, .ledger, .mailWaiting.
---------------------------------------------------------------------------

local LOOK_DEFAULTS = {
    scheme = "embersoul",       -- "embersoul" | "class" | "custom"
    buttons = "ember",          -- "ember" | "class" (class colour, or stop a in custom)
    a = { 0.95, 0.42, 0.14 },   -- custom stop a (r, g, b)
    b = { 0.58, 0.38, 0.76 },   -- custom stop b
    dir = "HORIZONTAL",         -- gradient direction
    strength = 60,              -- gradient strength, 0-100
    opacity = 95,               -- window background opacity, 0-100
    corner = "soft",            -- "sharp" | "soft" | "round"
    motion = "full",            -- "off" | "subtle" | "full"
    fontHead = "brand",         -- headings: "brand" (Cinzel) | "game" (the game's font)
    fontBody = "brand",         -- text: "brand" (Inter) | "game"
    fontSize = 13,
    scale = 1,
}
Data.LOOK_DEFAULTS = LOOK_DEFAULTS

local DEFAULTS = {
    setup = { done = false },   -- market = nil until Welcome picks it
    settings = {
        owners = { ah = "coffers", prof = "coffers" },   -- "coffers" | "daylight" | "blizzard"
        -- owners.ahChosen / owners.profChosen: true once the player picked that
        -- owner themselves (Settings, Welcome's visible choice, the swap icon).
        -- Not in DEFAULTS: fixOwners (below) reads nil as "never recorded".
        tooltip = { usual = true, lowest = true, perDay = true, usedIn = true, own = true, age = true },
        alerts = { undercut = true },
        ahCutPct = 5,
        ahCutMeasured = false,
        window = { point = "CENTER", x = 0, y = 0, page = "overview", w = 1200, h = 760 },
        craft = {
            -- Recipes page and compact window chips: Can make, Skill-ups, Profitable, Favourites.
            filters = { can = false, skillUp = false, profit = false, fav = false },
            -- What to make chips: Profitable only, I can craft now, Sells at least 10 a day.
            make = { profit = false, now = false, busy = false },
            -- The compact profession window's spot once moved: { point, x, y }.
            compact = {},
            -- Read an unread profession quietly when a click opens Crafting (Takeover).
            autoRead = true,
        },
        ah = {
            -- Browse's level range: min / max (nil = no limit), mine = "Up to my level".
            level = { mine = false },
        },
    },
    looks = { Default = LOOK_DEFAULTS },
    lookByChar = {},
    markets = {},
    chars = {},
    costBasis = {},
    rules = {},
    ruleGroups = {},
    vendor = {},
    shopping = { items = {}, queue = {} },
    client = {},   -- facts about this game client (account-wide), e.g. directOpenBlocked
}
Data.DEFAULTS = DEFAULTS

---------------------------------------------------------------------------
-- Table helpers
---------------------------------------------------------------------------

function Data.CopyTable(t)
    if type(t) ~= "table" then return t end
    local out = {}
    for k, v in pairs(t) do out[k] = Data.CopyTable(v) end
    return out
end

-- Fills missing keys of saved from defaults, recursively. Never overwrites a
-- saved value, except a non-table where the default is a table (corrupt data
-- our code could not read).
function Data.Fill(saved, defaults)
    for k, v in pairs(defaults) do
        local cur = saved[k]
        if cur == nil then
            saved[k] = Data.CopyTable(v)
        elseif type(v) == "table" then
            if type(cur) ~= "table" then
                saved[k] = Data.CopyTable(v)
            else
                Data.Fill(cur, v)
            end
        end
    end
    return saved
end

---------------------------------------------------------------------------
-- Migrations: migrations[n] turns a version n-1 table into version n.
-- Move old keys to new ones; never drop the player's settings.
---------------------------------------------------------------------------

local migrations = {
    -- [2] = function(t) ... end,
}

local function migrate(t)
    local v = tonumber(t.version)
    if not v then
        t.version = Data.SCHEMA      -- a fresh table
        return
    end
    for n = v + 1, Data.SCHEMA do
        if migrations[n] then migrations[n](t) end
        t.version = n
    end
end

-- One-time owner repair (0.2.4). Up to 0.2.3 nothing recorded whether the
-- player chose the profession window's owner, and one click on a swap icon
-- saved "blizzard" for good. A saved table that has never recorded a choice
-- (profChosen == nil) gets EmberSoul Coffers back once; profChosen is then
-- set false, so this never runs again and later picks are kept. "daylight"
-- can only come from a visible pick, so it stays. The AH owner has no
-- one-click switch (only Settings and Welcome write it), so it is left alone.
local function fixOwners(t)
    local s = type(t.settings) == "table" and t.settings or nil
    local o = s and type(s.owners) == "table" and s.owners or nil
    if not o or o.profChosen ~= nil then return end
    if o.prof == "blizzard" then
        o.prof = "coffers"
        Data.ownerReset = true   -- session only: one chat line once the player is in
    end
    o.profChosen = false
end

---------------------------------------------------------------------------
-- Load
---------------------------------------------------------------------------

local function init()
    local saved = EmberSoulCoffersDB
    if type(saved) ~= "table" then
        saved = {}
        EmberSoulCoffersDB = saved
    end
    local v = tonumber(saved.version)
    if v and v > Data.SCHEMA then
        -- Newer than this code: work on a copy so nothing we do is saved.
        Data.readOnly = true
        db = Data.CopyTable(saved)
        ns.Print("your saved data comes from a newer version (%d). Running read-only this session: nothing new is saved.", v)
    else
        db = saved
        migrate(db)
    end
    Data.Fill(db, DEFAULTS)
    if not Data.readOnly then fixOwners(db) end   -- after Fill: a fresh table gets profChosen = false too
    for name, look in pairs(db.looks) do
        if type(look) == "table" then
            Data.Fill(look, LOOK_DEFAULTS)
        else
            db.looks[name] = nil
        end
    end
    Data.db = db
    ns.db = db
    Data.ready = true
    ns.Fire("DataReady", db)
end

local function onAddonLoaded(_, name)
    if name ~= ADDON then return end
    ns.Off("ADDON_LOADED", onAddonLoaded)
    init()
end
ns.On("ADDON_LOADED", onAddonLoaded, "Data load")

---------------------------------------------------------------------------
-- Who is logged in
---------------------------------------------------------------------------

local function clean(v)
    -- Secret check first: comparing a secret value can error.
    if ns.IsSecret(v) or v == nil then return nil end
    if type(v) == "string" and v == "" then return nil end
    return v
end

local function readIdentity()
    me.name = clean(UnitName("player"))
    me.realm = clean(GetNormalizedRealmName and GetNormalizedRealmName())
    local className, classFile = UnitClass("player")
    me.class = clean(className)
    me.classFile = clean(classFile)
    me.faction = clean(UnitFactionGroup("player"))
    me.region = clean(GetCurrentRegionName and GetCurrentRegionName())
end

-- The logged-in character: { name, realm, class, classFile, faction, region }.
-- Fields may be nil (Forever returns empty realms). Do not modify.
function Data.Me()
    return me
end

---------------------------------------------------------------------------
-- Keys
---------------------------------------------------------------------------

-- Rulesets offered in Welcome's market step. key is stored, label is shown.
-- UNVERIFIED (T1): there is no verified API for the realm's ruleset, so Welcome asks.
Data.RULESETS = {
    { key = "PvE", label = "PvE" },
    { key = "PvP", label = "PvP" },
    { key = "RP", label = "RP" },
    { key = "RPPvP", label = "RP-PvP" },
}

local function keyPart(s)
    s = tostring(s or "")
    s = s:gsub("[%s%-]", "")
    return s
end

-- "US-PvE", or "US-PvE-Alliance" when faction is given (if T1 shows a
-- per-faction auction house).
function Data.MakeMarketKey(region, ruleset, faction)
    local key = keyPart(region ~= nil and region or "??") .. "-" .. keyPart(ruleset or "PvE")
    if faction and faction ~= "" then key = key .. "-" .. keyPart(faction) end
    return key
end

-- "US-PvE" -> "US · PvE" (for the sidebar and Welcome).
function Data.MarketLabel(key)
    if not key then return "not set" end
    local label = key:gsub("%-", " \194\183 ")
    return label
end

-- What Welcome pre-fills: { region, ruleset (nil = unknown), faction }.
function Data.SuggestMarket()
    return { region = me.region or "??", ruleset = nil, faction = me.faction }
end

-- The chosen market key, or nil before Welcome.
function Data.MarketKey()
    return db and db.setup.market or nil
end

-- name-realm, or name-marketKey when the realm comes back empty (Forever).
-- nil until it can be fixed for good (no name yet, or empty realm and no market).
function Data.CharKey()
    if not me.name then return nil end
    if me.realm then return me.name .. "-" .. me.realm end
    local market = Data.MarketKey()
    if market then return me.name .. "-" .. market end
    return nil
end

-- Price, inventory, scan and ledger writers check this before writing.
function Data.CanWrite()
    return Data.ready and not Data.readOnly and not ns.dead
        and db.setup.done == true and db.setup.market ~= nil
        and Data.CharKey() ~= nil
end

-- Sets (or changes) the market. When the character key depends on the
-- market, the character's data and look move to the new key.
function Data.SetMarket(key)
    if not db or type(key) ~= "string" or key == "" then return false end
    local old = db.setup.market
    if old == key then return true end
    local oldChar = Data.CharKey()
    db.setup.market = key
    local newChar = Data.CharKey()
    if oldChar and newChar and oldChar ~= newChar then
        if db.chars[oldChar] and not db.chars[newChar] then
            db.chars[newChar] = db.chars[oldChar]
            db.chars[oldChar] = nil
        end
        if db.lookByChar[oldChar] and not db.lookByChar[newChar] then
            local lookName = db.lookByChar[oldChar]
            if lookName == oldChar and db.looks[oldChar] and not db.looks[newChar] then
                db.looks[newChar] = db.looks[oldChar]
                db.looks[oldChar] = nil
                lookName = newChar
            end
            db.lookByChar[newChar] = lookName
            db.lookByChar[oldChar] = nil
        end
    end
    if newChar and db.chars[newChar] then db.chars[newChar].market = key end
    ns.Fire("MarketChanged", key, old)
    return true
end

-- Welcome calls this last (after SetMarket, owners and the look).
function Data.FinishSetup()
    if not db or not db.setup.market then return false end
    db.setup.done = true
    Data.TouchChar()
    ns.Fire("SetupDone", db.setup.market)
    return true
end

---------------------------------------------------------------------------
-- Per-character and per-market tables
---------------------------------------------------------------------------

-- This character's table, or nil. create = true makes it (only if CanWrite).
function Data.Char(create)
    local key = Data.CharKey()
    if not db or not key then return nil end
    local c = db.chars[key]
    if not c and create and Data.CanWrite() then
        c = {}
        db.chars[key] = c
    end
    return c
end

-- Refreshes this character's identity fields (login, setup).
function Data.TouchChar()
    if not Data.CanWrite() then return end
    local c = Data.Char(true)
    c.name = me.name
    c.realm = me.realm
    c.class = me.classFile
    c.faction = me.faction
    c.market = db.setup.market
    c.lastSeen = time()
end

-- The current market's table { lastFullScan, items }, or nil.
-- create = true makes it (only if CanWrite).
function Data.Market(create)
    local key = Data.MarketKey()
    if not db or not key then return nil end
    local m = db.markets[key]
    if not m and create and Data.CanWrite() then
        m = { lastFullScan = 0, items = {} }
        db.markets[key] = m
    end
    return m
end

---------------------------------------------------------------------------
-- Settings: dotted paths into db.settings, e.g. "tooltip.usual".
---------------------------------------------------------------------------

function Data.Get(path)
    local t = db and db.settings
    for part in string.gmatch(path, "[^%.]+") do
        if type(t) ~= "table" then return nil end
        t = t[part]
    end
    return t
end

function Data.Set(path, value)
    if not db then return false end
    local t = db.settings
    local parts = {}
    for part in string.gmatch(path, "[^%.]+") do parts[#parts + 1] = part end
    for i = 1, #parts - 1 do
        if type(t[parts[i]]) ~= "table" then t[parts[i]] = {} end
        t = t[parts[i]]
    end
    t[parts[#parts]] = value
    ns.Fire("SettingsChanged", path, value)
    return true
end

---------------------------------------------------------------------------
-- Looks (colour scheme, motion, font size, scale). Theme.lua reads them.
---------------------------------------------------------------------------

-- Name of this character's look profile ("Default" unless it has its own).
function Data.LookName()
    if not db then return "Default" end
    local key = Data.CharKey()
    local name = key and db.lookByChar[key]
    if name and db.looks[name] then return name end
    return "Default"
end

-- This character's look table (live; use Data.SaveLook to change it).
function Data.Look()
    if not db then return LOOK_DEFAULTS end
    return db.looks[Data.LookName()] or db.looks.Default
end

-- Applies fields to a look. scope "all": the Default look, and this
-- character follows Default. scope "char": this character's own look
-- (made from its current one). Returns false if the character key is not
-- fixed yet (call SetMarket first when the realm is empty).
function Data.SaveLook(fields, scope)
    if not db then return false end
    local name
    if scope == "char" then
        local key = Data.CharKey()
        if not key then return false end
        if not db.looks[key] then
            db.looks[key] = Data.CopyTable(Data.Look())
        end
        db.lookByChar[key] = key
        name = key
    else
        name = "Default"
        local key = Data.CharKey()
        if key then db.lookByChar[key] = nil end
    end
    local look = db.looks[name]
    for k, v in pairs(fields or {}) do
        look[k] = Data.CopyTable(v)
    end
    Data.Fill(look, LOOK_DEFAULTS)
    ns.Fire("LookChanged", name)
    return true
end

---------------------------------------------------------------------------
-- Time
---------------------------------------------------------------------------

function Data.Day(t)
    return math.floor((t or time()) / DAY)
end

function Data.Week(day)
    return math.floor((day or Data.Day()) / 7)
end

---------------------------------------------------------------------------
-- Pruning (plan section 5): daily points older than KEEP_DAYS fold into
-- weeks (lowest min, highest qty); weeks older than KEEP_WEEKS are dropped;
-- items unseen for EXPIRE_DAYS are dropped unless a keep check says no.
---------------------------------------------------------------------------

local keepChecks = {}

-- fn(itemID) -> true to keep the item's prices (owned, in a sell rule, a
-- cached reagent). Inventory and Rules register one each.
function Data.AddKeepCheck(fn)
    keepChecks[#keepChecks + 1] = fn
end

function Data.IsKept(itemID)
    for i = 1, #keepChecks do
        if keepChecks[i](itemID) then return true end
    end
    return false
end

local function pruneItem(items, itemID, row, today, thisWeek, now)
    if type(row) ~= "table" then
        items[itemID] = nil
        return
    end
    if row.d then
        for day, p in pairs(row.d) do
            if today - day > Data.KEEP_DAYS then
                row.d[day] = nil
                local wk = Data.Week(day)
                row.w = row.w or {}
                local w = row.w[wk]
                if w then
                    if p[1] and (not w[1] or p[1] < w[1]) then w[1] = p[1] end
                    if p[2] and (not w[2] or p[2] > w[2]) then w[2] = p[2] end
                else
                    row.w[wk] = { p[1], p[2] }
                end
            end
        end
    end
    if row.w then
        for wk in pairs(row.w) do
            if thisWeek - wk > Data.KEEP_WEEKS then row.w[wk] = nil end
        end
    end
    local seenAt = row.cur and row.cur[3]
    if (not seenAt or now - seenAt > Data.EXPIRE_DAYS * DAY) and not Data.IsKept(itemID) then
        items[itemID] = nil
    end
end

-- Prunes one market's history across frames. done() runs at the end.
function Data.PruneMarket(marketKey, done)
    if not Data.CanWrite() then return end
    local m = db.markets[marketKey or Data.MarketKey()]
    if not m or type(m.items) ~= "table" then return end
    local today, now = Data.Day(), time()
    local thisWeek = Data.Week(today)
    return ns.SpreadPairs(m.items, 200, function(itemID, row)
        pruneItem(m.items, itemID, row, today, thisWeek, now)
    end, done, "Prune")
end

---------------------------------------------------------------------------
-- Login
---------------------------------------------------------------------------

ns.On("PLAYER_LOGIN", function()
    readIdentity()
    Data.TouchChar()
    ns.Fire("PlayerReady", me)
    -- Prune a little after login, when nothing else is busy.
    ns.After(20, function() Data.PruneMarket() end, "Prune start")
    if Data.ownerReset then
        Data.ownerReset = nil
        ns.After(6, function()
            ns.Print("professions open in the EmberSoul Coffers window again. Prefer the game's window? Pick it in Settings, or with the swap icon.")
        end, "owner reset notice")
    end
end, "Data login")

---------------------------------------------------------------------------
-- Probe
---------------------------------------------------------------------------

ns.Probe.Register("data", function(add)
    if not db then return add("saved variables not loaded yet") end
    add("schema %s (code %d), read-only: %s, setup done: %s",
        tostring(db.version), Data.SCHEMA, tostring(Data.readOnly), tostring(db.setup.done))
    add("market: %s, char key: %s, can write: %s",
        tostring(Data.MarketKey()), tostring(Data.CharKey()), tostring(Data.CanWrite()))
    local markets, items = 0, 0
    for _, m in pairs(db.markets) do
        markets = markets + 1
        if type(m.items) == "table" then
            for _ in pairs(m.items) do items = items + 1 end
        end
    end
    local chars = 0
    for _ in pairs(db.chars) do chars = chars + 1 end
    add("markets: %d, priced items: %d, characters: %d, look: %s", markets, items, chars, Data.LookName())
end)
