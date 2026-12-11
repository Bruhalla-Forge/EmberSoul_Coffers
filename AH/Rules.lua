-- EmberSoul Coffers: sell rules (GPL-3.0, see Core.lua).
--
-- The rule engine behind the Sell page. A rule turns what we know about an
-- item (its usual price and the cheapest listing right now) into the price
-- we would post at, or says to hold it. Rules are saved per account:
--
--   db.rules[id] = {
--     name,          -- shown in the Sell list ("Potions", "My rule 1")
--     mode,          -- "pct" (percent under the cheapest) | "amt" (fixed copper under) | "match" (usual price)
--     pct,           -- 0-50, used when mode = "pct"
--     amt,           -- copper, used when mode = "amt"
--     floor,         -- "none" | "usual" (floorPct % of usual) | "fixed" (floorFixed) | "cost" (crafting cost + floorPct %)
--     floorPct,      -- 0-200 (% of usual) or, for "cost", 0-500 % over the crafting cost
--     floorFixed,    -- copper, used when floor = "fixed"
--     below,         -- "hold" (keep it in the bags) | "floor" (post at the floor)
--     empty,         -- nobody else selling: "usual" | "usual120" (usual + 20%)
--     dur,           -- 1-3, the auction duration index (luaIndex, as PostItem takes it)
--   }
--   db.ruleGroups = { { name, ruleID, items = { itemID, ... } }, ... }
--
-- Items belong to at most one group; an item in no group uses its usual price.
-- Nothing here touches the Auction House. Prices are integer copper.

local ADDON, ns = ...
local Data = ns.Data

ns.AH.Rules = ns.AH.Rules or {}
local Rules = ns.AH.Rules

local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

-- Cheapest listing more than this far above the usual price: "Check price"
-- (someone may have bought out the market). Mockup: "14% above" example.
Rules.CHECK_OVER = 1.10

---------------------------------------------------------------------------
-- Defaults and ready-made rules
---------------------------------------------------------------------------

local BASE = {
    name = "",
    mode = "pct", pct = 2, amt = 1,
    floor = "none", floorPct = 90, floorFixed = 0,
    below = "hold", empty = "usual", dur = 2,
}
Rules.BASE = BASE

-- Ready-made rules (mockup "Start from a ready-made rule"). `line` is built
-- at runtime because the duration labels come from the game's strings.
local TEMPLATES = {
    { key = "quick", name = "Quick sale",
      fields = { mode = "pct", pct = 5, floor = "none", dur = 2 } },
    { key = "copper", name = "Copper under",
      fields = { mode = "amt", amt = 1, floor = "usual", floorPct = 80, below = "hold", dur = 3 } },
    { key = "match", name = "Match the market",
      fields = { mode = "match", floor = "none", dur = 3 } },
    { key = "patient", name = "Patient seller",
      fields = { mode = "amt", amt = 1, floor = "usual", floorPct = 100, below = "hold", empty = "usual120", dur = 3 } },
    -- The floor is the crafting cost (Sell passes ns.Craft.Cost.FloorCost).
    { key = "crafter", name = "Crafter's margin",
      fields = { mode = "pct", pct = 2, floor = "cost", floorPct = 10, below = "floor", dur = 2 } },
    { key = "clear", name = "Clear out",
      fields = { mode = "pct", pct = 10, floor = "none", dur = 2 } },
}
Rules.TEMPLATES = TEMPLATES

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function clamp(v, lo, hi)
    v = tonumber(v) or lo
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Plain money text for sentences ("2s", "38g 50s").
local function plain(copper)
    if ns.UI.FormatMoney then
        return ns.UI.FormatMoney(copper, { style = "plain" })
    end
    return tostring(copper) .. "c"
end
Rules.Plain = plain

-- A rule with every field present and in range (never changes `r`).
function Rules.Normalize(r)
    local out = {}
    for k, v in pairs(BASE) do out[k] = v end
    if type(r) == "table" then
        for k, v in pairs(r) do
            if BASE[k] ~= nil and type(v) == type(BASE[k]) then out[k] = v end
        end
    end
    if out.mode ~= "pct" and out.mode ~= "amt" and out.mode ~= "match" then out.mode = "pct" end
    if out.floor ~= "none" and out.floor ~= "usual" and out.floor ~= "fixed" and out.floor ~= "cost" then out.floor = "none" end
    if out.below ~= "hold" and out.below ~= "floor" then out.below = "hold" end
    if out.empty ~= "usual" and out.empty ~= "usual120" then out.empty = "usual" end
    out.pct = floor(clamp(out.pct, 0, 50))
    out.amt = floor(clamp(out.amt, 0, 99999999))
    out.floorPct = floor(clamp(out.floorPct, 0, 500))
    out.floorFixed = floor(clamp(out.floorFixed, 0, 99999999))
    out.dur = floor(clamp(out.dur, 1, 3))
    return out
end

function Rules.FromTemplate(key)
    for _, t in ipairs(TEMPLATES) do
        if t.key == key then
            local r = Rules.Normalize(t.fields)
            r.name = t.name
            return r
        end
    end
    return Rules.Normalize(nil)
end

function Rules.GetTemplate(key)
    for _, t in ipairs(TEMPLATES) do
        if t.key == key then return t end
    end
end

-- The template whose settings this rule has (for the "From ..." badge), or nil.
function Rules.MatchTemplate(r)
    r = Rules.Normalize(r)
    for _, t in ipairs(TEMPLATES) do
        local x = Rules.Normalize(t.fields)
        local same = x.mode == r.mode and x.floor == r.floor and x.empty == r.empty and x.dur == r.dur
        if same and r.mode == "pct" then same = x.pct == r.pct end
        if same and r.mode == "amt" then same = x.amt == r.amt end
        if same and (r.floor == "usual" or r.floor == "cost") then same = x.floorPct == r.floorPct end
        if same and r.floor == "fixed" then same = x.floorFixed == r.floorFixed end
        if same and r.floor ~= "none" then same = x.below == r.below end
        if same then return t.key end
    end
    return nil
end

---------------------------------------------------------------------------
-- Durations. Labels come from the game's own strings; the hours behind
-- them are UNVERIFIED (T7), so we never assume them.
---------------------------------------------------------------------------

local DUR_FALLBACK = { "Short", "Medium", "Long" }

-- Long label, e.g. "12 Hours" (the game's string) or "Short".
function Rules.DurationLabel(i)
    local s = ({ AUCTION_DURATION_ONE, AUCTION_DURATION_TWO, AUCTION_DURATION_THREE })[i]
    if type(s) ~= "string" or s == "" then s = DUR_FALLBACK[i] or "?" end
    return s
end

-- Short label for buttons, e.g. "12 h".
function Rules.DurationShort(i)
    local s = Rules.DurationLabel(i)
    local n = s:match("(%d+)")
    if n then return n .. " h" end
    return s
end

-- For sentences: "for 12 hours" or "with the short duration".
local function durationPhrase(i)
    local s = Rules.DurationLabel(i)
    local n = s:match("(%d+)")
    if n then return "for " .. n .. " hours" end
    return "with the " .. string.lower(s) .. " duration"
end

---------------------------------------------------------------------------
-- Price rounding. When the AH takes no copper values, prices are whole
-- silver (Blizzard rounds up, AuctionHouseUtil.SanitizeAuctionHousePrice).
-- Undercuts round down, so they stay under the cheapest.
---------------------------------------------------------------------------

local function copperAllowed()
    if C_AuctionHouse and C_AuctionHouse.SupportsCopperValues then
        return C_AuctionHouse.SupportsCopperValues() and true or false
    end
    return true
end
Rules.CopperAllowed = copperAllowed

-- dir: "up" (floors, usual prices, typed prices) or "down" (undercuts).
function Rules.RoundPrice(copper, dir)
    if not copper then return nil end
    copper = floor(copper + 0.5)
    if not copperAllowed() then
        if dir == "down" then
            copper = floor(copper / 100) * 100
        else
            copper = ceil(copper / 100) * 100
        end
        return max(100, copper)
    end
    return max(1, copper)
end

---------------------------------------------------------------------------
-- The engine
---------------------------------------------------------------------------

-- Floor in copper: 0 = no floor, nil = cannot be worked out (no usual price,
-- or a crafting-cost floor with no cost known for the item).
function Rules.FloorOf(r, usual, cost)
    if r.floor == "none" then return 0 end
    if r.floor == "usual" then
        if not usual then return nil end
        return Rules.RoundPrice(ceil(usual * r.floorPct / 100), "up")
    end
    if r.floor == "fixed" then
        if r.floorFixed <= 0 then return 0 end
        return Rules.RoundPrice(r.floorFixed, "up")
    end
    if r.floor == "cost" then
        if not cost then return nil end
        return Rules.RoundPrice(ceil(cost * (100 + r.floorPct) / 100), "up")
    end
    return 0
end

-- info = { usual = copper|nil, lowest = copper|0|nil (0 = nobody else
-- selling, nil = unknown), cost = copper|nil (crafting cost: the cost basis
-- of AH buys and crafts, else the recipe's reagent price; Cost.FloorCost) }.
-- rule = a rule table or nil (no rule: the usual price).
-- Returns { status = "ready"|"hold"|"check"|"none", price, base, floor,
--           atFloor, hold, empty, noUsual, noFloorData, over }.
function Rules.Price(rule, info)
    info = info or {}
    local usual = info.usual
    if usual and usual <= 0 then usual = nil end
    local low = info.lowest
    local hasLow = low and low > 0
    local res = {}

    if not rule then
        if not usual then
            if hasLow then
                res.price = Rules.RoundPrice(low, "up")
                res.status = "check"
                res.noUsual = true
            else
                res.status = "none"
            end
            return res
        end
        res.price = Rules.RoundPrice(usual, "up")
        res.base = res.price
        res.status = "ready"
        if hasLow and low > usual * Rules.CHECK_OVER then
            res.status = "check"
            res.over = floor((low / usual - 1) * 100 + 0.5)
        end
        return res
    end

    local r = Rules.Normalize(rule)
    if not usual and not hasLow then
        res.status = "none"
        return res
    end

    local base
    if not hasLow then
        -- Nobody else is selling: the usual price, or 20% over it.
        res.empty = true
        if r.empty == "usual120" then
            base = Rules.RoundPrice(ceil(usual * 1.2), "up")
        else
            base = Rules.RoundPrice(usual, "up")
        end
    elseif r.mode == "pct" then
        base = Rules.RoundPrice(floor(low * (100 - r.pct) / 100), "down")
    elseif r.mode == "amt" then
        base = Rules.RoundPrice(low - r.amt, "down")
    else -- match
        if usual then
            base = Rules.RoundPrice(usual, "up")
        else
            base = Rules.RoundPrice(low, "up")
            res.noUsual = true
        end
    end
    res.base = base

    local fl = Rules.FloorOf(r, usual, info.cost)
    if fl == nil then
        res.noFloorData = true
        fl = 0
    end
    if fl > 0 then res.floor = fl end

    if fl > 0 and base < fl then
        if r.below == "floor" then
            res.price = fl
            res.atFloor = true
        else
            res.price = base
            res.hold = true
        end
    else
        res.price = base
    end

    if res.hold then
        res.status = "hold"
    elseif res.noFloorData or res.noUsual then
        res.status = "check"
    elseif hasLow and usual and low > usual * Rules.CHECK_OVER then
        res.status = "check"
        res.over = floor((low / usual - 1) * 100 + 0.5)
    else
        res.status = "ready"
    end
    return res
end

---------------------------------------------------------------------------
-- Plain words
---------------------------------------------------------------------------

function Rules.UnderText(r)
    if r.mode == "pct" then return "Go " .. r.pct .. "% under the cheapest" end
    if r.mode == "amt" then return "Go " .. plain(r.amt) .. " under the cheapest" end
    return "Match the usual price"
end

local function floorText(r)
    if r.floor == "cost" then return "crafting cost + " .. r.floorPct .. "%" end
    if r.floor == "usual" then
        if r.floorPct == 100 then return "the usual price" end
        return r.floorPct .. "% of the usual price"
    end
    if r.floor == "fixed" and r.floorFixed > 0 then return plain(r.floorFixed) end
    return nil
end

-- One line for the group header: "Go 2% under the cheapest. Never below ..."
function Rules.Short(rule)
    if not rule then return "Uses the usual price until you give it a rule." end
    local r = Rules.Normalize(rule)
    local f = floorText(r)
    local s = Rules.UnderText(r) .. "."
    if f then
        if r.below == "hold" then
            s = s .. " Never below " .. f .. ", hold if it would."
        else
            s = s .. " Never below " .. f .. ", post at that floor if it would."
        end
    else
        s = s .. " No floor."
    end
    return s
end

-- The full sentence for the rule editor.
function Rules.Sentence(rule)
    local r = Rules.Normalize(rule)
    local s = Rules.Short(r)
    if r.empty == "usual120" then
        s = s .. " If nobody else is selling, ask 20% over the usual price."
    else
        s = s .. " If nobody else is selling, use the usual price."
    end
    return s .. " Post " .. durationPhrase(r.dur) .. "."
end

-- Card line for a ready-made rule ("5% under the cheapest, 12 h").
function Rules.TemplateLine(t)
    local r = Rules.Normalize(t.fields)
    local d = Rules.DurationShort(r.dur)
    if t.key == "match" then return "Post at the usual price, " .. d end
    if t.key == "patient" then return "Hold if under the usual price" end
    if t.key == "crafter" then return r.pct .. "% under, keep cost + " .. r.floorPct .. "%" end
    if t.key == "copper" then return plain(r.amt) .. " under the cheapest, " .. d end
    if r.floor == "none" and r.mode == "pct" then
        if t.key == "clear" then return r.pct .. "% under, no floor, " .. d end
        return r.pct .. "% under the cheapest, " .. d
    end
    return Rules.Short(r)
end

-- Why this price? (the detail pane's explanation)
function Rules.Why(rule, info, res)
    info = info or {}
    local usual = info.usual
    if res.status == "none" then
        return "No scan has seen this item yet. Type a price, or run a full scan and it will fill in."
    end
    if not rule then
        if res.noUsual then
            return "No usual price yet. The cheapest right now is " .. plain(info.lowest) ..
                ". Check the price, or give it a rule."
        end
        local s = "No rule yet, so it uses the usual price of " .. plain(usual) .. "."
        if res.over then
            s = s .. " The cheapest listing is " .. res.over .. "% above that, so someone may have bought out the market."
        end
        return s .. " Give it a rule to undercut."
    end
    local r = Rules.Normalize(rule)
    if res.hold then
        return Rules.UnderText(r) .. " would be " .. plain(res.price) .. ", under your floor of " ..
            plain(res.floor) .. ". Holding it in your bags until the market recovers."
    end
    if res.noFloorData then
        if r.floor == "cost" then
            return "No crafting cost known yet for this item, so the floor can't be checked. It would post at " ..
                plain(res.price) .. ". Take a look first."
        end
        return "There is no usual price yet, so your floor can't be checked. Your rule would post at " ..
            plain(res.price) .. ". Take a look first."
    end
    if res.noUsual then
        return "No usual price yet, so it matches the cheapest listing: " .. plain(res.price) .. ". Take a look first."
    end
    if res.over then
        return "The cheapest listing is " .. res.over .. "% above the usual price, so someone may have bought out the market. Your rule would post at " ..
            plain(res.price) .. ". Take a look first."
    end
    if res.empty then
        if r.empty == "usual120" then
            return "Nobody else is selling this right now, so it asks 20% over the usual price: " .. plain(res.price) .. "."
        end
        return "Nobody else is selling this right now, so it asks the usual price of " .. plain(res.price) .. "."
    end
    if res.atFloor then
        return Rules.UnderText(r) .. " would go under your floor, so posting at the floor of " .. plain(res.floor) .. "."
    end
    if r.mode == "match" then
        return "Matching the usual price of " .. plain(res.price) .. ". The cheapest right now is " .. plain(info.lowest) .. "."
    end
    local s = "Cheapest is " .. plain(info.lowest) .. ". " .. Rules.UnderText(r):gsub("^Go ", "Going ") ..
        " gives " .. plain(res.price) .. "."
    if res.floor then s = s .. " Your floor is " .. plain(res.floor) .. "." end
    return s
end

-- The editor's live example. sample = { name, usual, lowest, cost } or nil.
function Rules.Example(rule, sample)
    local costFloor = type(rule) == "table" and rule.floor == "cost"
    if not sample or not (sample.usual or (sample.lowest and sample.lowest > 0)) then
        sample = { usual = 120000, lowest = 100000, cost = 95000 }
    end
    local res = Rules.Price(rule, sample)
    local start
    if sample.name then
        start = "Today on " .. sample.name .. ": cheapest is " ..
            ((sample.lowest and sample.lowest > 0) and plain(sample.lowest) or "nobody")
        if costFloor then
            start = start .. (sample.cost and (", crafting cost " .. plain(sample.cost)) or ", no crafting cost known")
        end
        start = start .. ", so this rule "
    elseif costFloor then
        start = "For example, with the cheapest at " .. plain(sample.lowest) .. " and a crafting cost of " ..
            plain(sample.cost) .. ", this rule "
    else
        start = "For example, with the cheapest at " .. plain(sample.lowest) .. " and a usual price of " ..
            plain(sample.usual) .. ", this rule "
    end
    if res.status == "none" then return start .. "has no price yet." end
    if res.hold then return start .. "holds it (it would be " .. plain(res.price) .. ")." end
    return start .. "posts at " .. plain(res.price) .. "."
end

---------------------------------------------------------------------------
-- Saved rules and groups
---------------------------------------------------------------------------

local function db() return Data.db end

local groupOf -- itemID -> group index (cache, rebuilt on change)

local function invalidate()
    groupOf = nil
    ns.Fire("RulesChanged")
end

local function buildIndex()
    groupOf = {}
    local d = db()
    if not d or type(d.ruleGroups) ~= "table" then return end
    for gi, g in ipairs(d.ruleGroups) do
        if type(g.items) == "table" then
            for _, id in ipairs(g.items) do
                if groupOf[id] == nil then groupOf[id] = gi end
            end
        end
    end
end

-- True once the saved table is loaded (rules are settings: no market needed).
function Rules.CanEdit()
    return Data.ready and db() ~= nil and not ns.dead
end

function Rules.Groups()
    local d = db()
    return d and d.ruleGroups or {}
end

function Rules.Get(id)
    local d = db()
    return d and id and d.rules[id] or nil
end

-- Group index (or nil) for an item.
function Rules.GroupIndexOf(itemID)
    if not groupOf then buildIndex() end
    return groupOf[itemID]
end

-- The rule (normalized copy) and group for an item; nil, nil when it has none.
function Rules.RuleFor(itemID)
    local gi = Rules.GroupIndexOf(itemID)
    if not gi then return nil, nil end
    local g = Rules.Groups()[gi]
    local r = g and Rules.Get(g.ruleID)
    if not r then return nil, g end
    return Rules.Normalize(r), g, gi
end

local function newID(rules)
    local n = 1
    while rules["r" .. n] do n = n + 1 end
    return "r" .. n
end

local function store(rule, name)
    local r = Rules.Normalize(rule)
    r.name = name
    return r
end

-- A name for a new group: "My rule N".
function Rules.NextName()
    local used = {}
    for _, g in ipairs(Rules.Groups()) do used[g.name] = true end
    local n = 1
    while used["My rule " .. n] do n = n + 1 end
    return "My rule " .. n
end

-- Creates a group with its own rule. Returns its index.
function Rules.CreateGroup(name, rule)
    if not Rules.CanEdit() then return nil end
    local d = db()
    name = (type(name) == "string" and name:match("^%s*(.-)%s*$") ~= "") and name:match("^%s*(.-)%s*$") or Rules.NextName()
    local id = newID(d.rules)
    d.rules[id] = store(rule, name)
    d.ruleGroups[#d.ruleGroups + 1] = { name = name, ruleID = id, items = {} }
    invalidate()
    return #d.ruleGroups
end

-- Saves a group's name and rule.
function Rules.SaveGroup(gi, name, rule)
    if not Rules.CanEdit() then return false end
    local d = db()
    local g = d.ruleGroups[gi]
    if not g then return false end
    name = (type(name) == "string" and name:match("^%s*(.-)%s*$") ~= "") and name:match("^%s*(.-)%s*$") or g.name
    g.name = name
    if not g.ruleID or not d.rules[g.ruleID] then g.ruleID = newID(d.rules) end
    d.rules[g.ruleID] = store(rule, name)
    invalidate()
    return true
end

-- Deletes a group; its items go back to "No rule yet". The rule goes too
-- unless another group still uses it.
function Rules.DeleteGroup(gi)
    if not Rules.CanEdit() then return false end
    local d = db()
    local g = d.ruleGroups[gi]
    if not g then return false end
    table.remove(d.ruleGroups, gi)
    local used = false
    for _, other in ipairs(d.ruleGroups) do
        if other.ruleID == g.ruleID then used = true break end
    end
    if not used and g.ruleID then d.rules[g.ruleID] = nil end
    invalidate()
    return true
end

-- Moves an item into group gi (nil = no rule).
function Rules.SetItemGroup(itemID, gi)
    if not Rules.CanEdit() or not itemID then return false end
    local d = db()
    for _, g in ipairs(d.ruleGroups) do
        if type(g.items) == "table" then
            for i = #g.items, 1, -1 do
                if g.items[i] == itemID then table.remove(g.items, i) end
            end
        end
    end
    local g = gi and d.ruleGroups[gi]
    if g then
        g.items = g.items or {}
        g.items[#g.items + 1] = itemID
    end
    invalidate()
    return true
end

-- Keep the prices of items in a rule group when pruning (contract 4).
Data.AddKeepCheck(function(itemID)
    return Rules.GroupIndexOf(itemID) ~= nil
end)

ns.Listen("DataReady", function() groupOf = nil end, "rules data")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("rules", function(add)
    local d = db()
    local nRules, nGroups = 0, 0
    if d then
        for _ in pairs(d.rules) do nRules = nRules + 1 end
        nGroups = #d.ruleGroups
    end
    add("rules %d, groups %d", nRules, nGroups)
    add("durations: %s / %s / %s (T7)", Rules.DurationLabel(1), Rules.DurationLabel(2), Rules.DurationLabel(3))
    if C_AuctionHouse and C_AuctionHouse.SupportsCopperValues then
        add("SupportsCopperValues: %s (T7)", tostring(C_AuctionHouse.SupportsCopperValues()))
    end
end)
