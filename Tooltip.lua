-- EmberSoul Coffers: price lines on item tooltips (GPL-3.0, see Core.lua).
--
-- One TooltipDataProcessor post-call for items (TooltipDataHandler.lua:199)
-- adds: usual price, lowest now, ~sells per day, you own (bags, bank, alts)
-- and the scan age. Settings > Tooltip lines picks which show
-- (settings.tooltip.*). The post-call is:
--   * guarded (ns.Guard): an error turns the addon off, never the tooltip;
--   * read-only: it reads our saved prices and inventory, never queries;
--   * idempotent: a second call for the same build adds nothing;
--   * skipped in combat and whenever the item link or ID is secret.
-- Post-calls cannot be removed, so the fail-safe undo just switches it off.
--
-- Extension point: Tooltip.AddLineProvider(setting, fn, order) adds lines.
-- fn(itemID, ctx) returns label, valueText (one line), a list of rows
-- { { left, right, colorToken }, ... }, or nil for nothing. order places
-- the provider: below 10 goes above the usual price, 10 and up after
-- ~sells per day (default 50), in order. One provider per setting key: a
-- later one with the same key replaces the earlier one, so a line is never
-- added twice. ctx = { link, stack, maxStack, shift } (stack is what the
-- price lines multiply by: a full stack while Shift is held, else 1).
-- Built in (chunk 2): "Used in" / "N of your recipes" (setting "usedIn"),
-- counted by ns.Craft.Recipes.UsedIn (looked up at hover time).
--
-- Tooltip advisor (chunk 3, plan decision 14), each line its own setting,
-- all on by default:
--   advice     "Suggestion": Vendor this / Sell on the AH / Disenchant /
--              Keep for crafting / Hold, with a short reason (Tooltip.Advice);
--   vendor     what a vendor pays (one and a full stack) and, when a
--              merchant we have seen sells it, what it costs there (read
--              from Craft/Recipes.lua's merchant recorder, Cost.VendorPrice);
--   disenchant expected value at usual AH prices, the skill needed, and one
--              line per material (ns.Disenchant, an estimate);
--   seen       the usual price line also says how many times we saw the
--              item (Prices.GetSeen, when present);
--   deposit    the 24-hour deposit for one and a full stack (Tooltip.Deposit)
--              and the stack size.
-- Settings card: Tooltip.BuildSettingsCard(parent) (all 11 lines and the
-- sell-or-vendor margin, settings.advisor). Probes "tooltip" and "advisor".
--
-- Public: Tooltip.AddLineProvider, Tooltip.LINES, Tooltip.Advice(itemID,
-- count), Tooltip.Deposit(itemID, qty, dur), Tooltip.BuildSettingsCard(parent).
-- Saved: client.deposit[dur] = { rate, at } (learned deposit rates).

local ADDON, ns = ...
local Tooltip, Theme, UI, Data = ns.Tooltip, ns.Theme, ns.UI, ns.Data

Tooltip.enabled = true
Tooltip.hooked = false

local floor, max, min = math.floor, math.max, math.min

local FRESH_LOWEST = 3600   -- "Lowest now" when seen within an hour, else "Lowest seen"
local MAX_ALTS = 3          -- alts named in "You own"; the rest are counted
local DEFAULT_ORDER = 50    -- providers without an order sit after ~sells per day
local TOP_ORDER = 10        -- providers ordered below this sit above the usual price

local providers = {}        -- { setting, fn(itemID, ctx), order, n }
local done = setmetatable({}, { __mode = "k" }) -- tooltip -> { link, lines } after our lines

-- fn(itemID, ctx) returns label, valueText, or a list of rows, or nil (no
-- line). setting is the key under settings.tooltip that turns the line on
-- and off; a provider for a key that already has one replaces it (in the
-- same place). order: see the header.
function Tooltip.AddLineProvider(setting, fn, order)
    if type(fn) ~= "function" then return end
    if setting ~= nil then
        for _, p in ipairs(providers) do
            if p.setting == setting then
                p.fn = fn
                return
            end
        end
    end
    providers[#providers + 1] = { setting = setting, fn = fn,
        order = tonumber(order) or DEFAULT_ORDER, n = #providers + 1 }
    table.sort(providers, function(a, b)
        if a.order ~= b.order then return a.order < b.order end
        return a.n < b.n
    end)
end

-- "Used in" / "2 of your recipes": how many saved recipes of this market's
-- characters take the item as a reagent. Nothing until the recipe cache
-- (Craft/Recipes.lua) is loaded and knows the item.
Tooltip.AddLineProvider("usedIn", function(itemID)
    local R = ns.Craft and ns.Craft.Recipes
    if not R or type(R.UsedIn) ~= "function" then return nil end
    local n = tonumber(R.UsedIn(itemID))
    if not n or n <= 0 then return nil end
    return "Used in", n .. " of your recipes"
end)

local function lineOn(key)
    return Data.Get("tooltip." .. key) ~= false
end

local function ago(seconds)
    seconds = math.max(0, math.floor(seconds))
    if seconds < 60 then return "just now" end
    if seconds < 3600 then return math.floor(seconds / 60) .. " min ago" end
    if seconds < 86400 then return math.floor(seconds / 3600) .. " h ago" end
    local days = math.floor(seconds / 86400)
    return days == 1 and "1 day ago" or (days .. " days ago")
end

local function perDayText(v)
    if v >= 10 then return "~" .. math.floor(v + 0.5) end
    return "~" .. string.format("%.1f", v)
end

-- 1024 -> "1,024".
local function countText(n)
    local s = tostring(floor(n))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    if out:sub(1, 1) == "," then out = out:sub(2) end
    return out
end

-- "5 · bags 2, bank 1, Brannoc 2"
local function ownText(itemID)
    if not ns.Inv.GetOwned then return nil end
    local total, detail = ns.Inv.GetOwned(itemID)
    if not total or total <= 0 or type(detail) ~= "table" then return nil end
    local parts = {}
    if (detail.bags or 0) > 0 then parts[#parts + 1] = "bags " .. detail.bags end
    if (detail.bank or 0) > 0 then parts[#parts + 1] = "bank " .. detail.bank end
    local alts = {}
    local chars = Data.db and Data.db.chars or {}
    for key, n in pairs(detail.alts or {}) do
        local c = chars[key]
        alts[#alts + 1] = { name = (type(c) == "table" and c.name) or key, n = n }
    end
    table.sort(alts, function(a, b) return a.n > b.n end)
    for i, alt in ipairs(alts) do
        if i > MAX_ALTS then
            parts[#parts + 1] = "+" .. (#alts - MAX_ALTS) .. " more"
            break
        end
        parts[#parts + 1] = alt.name .. " " .. alt.n
    end
    return total .. " · " .. table.concat(parts, ", ")
end

local function stackSize(itemID)
    local ok, _, _, _, _, _, _, _, stack = pcall(C_Item.GetItemInfo, itemID)
    if ok and not ns.IsSecret(stack) and tonumber(stack) then return tonumber(stack) end
    return 1
end

-- Runs one provider and appends its rows to lines.
local function runProvider(p, itemID, ctx, lines)
    if p.setting and not lineOn(p.setting) then return end
    local okP, label, text = pcall(p.fn, itemID, ctx)
    if not okP then return end
    if type(label) == "table" then
        for _, row in ipairs(label) do
            if type(row) == "table" and row[1] and row[2] then
                lines[#lines + 1] = { tostring(row[1]), tostring(row[2]), row[3] or "text" }
            end
        end
    elseif label and text then
        lines[#lines + 1] = { tostring(label), tostring(text), "text" }
    end
end

-- Built lines, reused for a moment: a hovered bag item rebuilds its
-- tooltip every 0.2 s (ContainerFrame's UpdateTooltip), and the advisor
-- is not cheap. Key: link, stack, AH open. Cleared by the signals below.
local MEMO_TIME = 2
local MEMO_MAX = 64              -- entries kept before the memo starts over
local memo = {} -- key -> { at, lines, foot }
local memoCount = 0

local function clearMemo()
    memo = {}
    memoCount = 0
end
for _, signal in ipairs({ "InventoryChanged", "PricesUpdated", "SettingsChanged", "RecipesUpdated",
    "VendorPricesUpdated", "AHOpened", "AHClosed", "MarketChanged", "MailChanged" }) do
    ns.Listen(signal, clearMemo, "tooltip memo")
end

local function buildLines(itemID, link, stack, maxStack, shift)
    local Prices = ns.Prices
    local now = time()
    local suffix = stack > 1 and (" (x" .. stack .. ")") or ""
    local ctx = { link = link, stack = stack, maxStack = maxStack, shift = shift }

    local lines = {} -- { left, right, rightColor }
    local pi = 1
    while providers[pi] and providers[pi].order < TOP_ORDER do
        runProvider(providers[pi], itemID, ctx, lines)
        pi = pi + 1
    end

    local usual = Prices.GetUsual and Prices.GetUsual(itemID) or nil
    local seen = nil
    if lineOn("seen") and type(Prices.GetSeen) == "function" then
        local okS, n = pcall(Prices.GetSeen, itemID)
        if okS and type(n) == "number" and n > 0 then seen = n end
    end
    if lineOn("usual") and usual then
        local value = UI.FormatMoney(usual * stack)
        if seen then value = value .. " · seen " .. countText(seen) end
        lines[#lines + 1] = { "Usual price" .. suffix, value, "text" }
    elseif seen then
        lines[#lines + 1] = { "Seen", countText(seen) .. " times", "text" }
    end
    if lineOn("lowest") and Prices.GetLowest then
        local low, seenAt = Prices.GetLowest(itemID)
        if low then
            local label = (seenAt and now - seenAt <= FRESH_LOWEST) and "Lowest now" or "Lowest seen"
            lines[#lines + 1] = { label .. suffix, UI.FormatMoney(low * stack),
                (usual and low < usual) and "good" or "text" }
        end
    end
    if lineOn("perDay") and Prices.GetPerDay then
        local v = Prices.GetPerDay(itemID)
        if v then lines[#lines + 1] = { "Sells per day", perDayText(v), "text" } end
    end
    while providers[pi] do
        runProvider(providers[pi], itemID, ctx, lines)
        pi = pi + 1
    end
    if lineOn("own") then
        local own = ownText(itemID)
        if own then lines[#lines + 1] = { "You own", own, "text" } end
    end
    if #lines == 0 then return lines, nil end

    -- Footer: how old the prices are, and the Shift hint.
    local foot
    if lineOn("age") then
        local age = Prices.ScanAge and Prices.ScanAge()
        if age then
            foot = "Scanned " .. ago(age)
        else
            -- Two values wanted: call outside an and/or so seenAt is kept.
            local seenAt
            if Prices.GetLowest then
                local _, s = Prices.GetLowest(itemID)
                seenAt = s
            end
            foot = seenAt and ("Price seen " .. ago(now - seenAt)) or "No full scan yet"
        end
    end
    if maxStack > 1 and not shift then
        foot = (foot and (foot .. " · ") or "") .. "hold Shift for stack prices"
    end
    return lines, foot
end

-- The post-call body. tooltipData is not used (its fields are T9).
local function addLines(tooltip)
    if not Tooltip.enabled or not Data.ready then return end
    if InCombatLockdown() then return end
    if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
    if tooltip:IsForbidden() then return end

    local ok, name, link = pcall(tooltip.GetItem, tooltip)
    if not ok or ns.AnySecret(name, link) or type(link) ~= "string" then return end
    local itemID = tonumber(link:match("item:(%d+)"))
    if not itemID or ns.IsSecret(itemID) then return end

    -- Idempotent: the same build already has our lines.
    local count = tooltip:NumLines()
    if ns.IsSecret(count) then return end
    local mark = done[tooltip]
    if mark and mark.link == link and mark.lines == count then return end

    local stack = 1
    local shift = IsShiftKeyDown()
    local maxStack = stackSize(itemID)
    if shift and maxStack > 1 then stack = maxStack end

    local AH = ns.AH
    local ahOpen = AH and type(AH.IsOpen) == "function" and AH.IsOpen() and 1 or 0
    local key = link .. ":" .. stack .. ":" .. ahOpen
    local nowT = GetTime()
    local m = memo[key]
    local lines, foot
    if m and nowT - m.at < MEMO_TIME then
        lines, foot = m.lines, m.foot
    else
        lines, foot = buildLines(itemID, link, stack, maxStack, shift)
        if memoCount >= MEMO_MAX then
            clearMemo()
            m = nil
        end
        if not m then memoCount = memoCount + 1 end
        memo[key] = { at = nowT, lines = lines, foot = foot }
    end
    if #lines == 0 then return end

    local lr, lg, lb = Theme.Color("textDim")
    tooltip:AddLine(" ")
    tooltip:AddLine(Theme.Wrap("EmberSoul", "ember") .. " " .. Theme.Wrap("Coffers", "soul"))
    for _, l in ipairs(lines) do
        local rr, rg, rb = Theme.Color(l[3])
        tooltip:AddDoubleLine(l[1], l[2], lr, lg, lb, rr, rg, rb)
    end
    if foot then tooltip:AddLine(foot, lr, lg, lb) end
    done[tooltip] = { link = link, lines = tooltip:NumLines() }
    tooltip:Show() -- resize to the new lines
end

local function install()
    if Tooltip.hooked then return end
    if not (TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall
        and Enum.TooltipDataType and Enum.TooltipDataType.Item) then
        ns.Print("item tooltips can't be extended in this client; price lines are off.")
        return
    end
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, ns.Guard(addLines, "tooltip"))
    Tooltip.hooked = true
    -- Post-calls cannot be removed: the fail-safe switches the lines off.
    ns.AddUndo("tooltip lines", function() Tooltip.enabled = false end)
end

ns.Listen("PlayerReady", install, "tooltip install")

---------------------------------------------------------------------------
-- The lines, for Settings (labels and tips for the checks)
---------------------------------------------------------------------------

Tooltip.LINES = {
    { key = "usual", label = "Usual price", tip = "The middle of the daily lowest prices over the last 14 days." },
    { key = "lowest", label = "Lowest now", tip = "The lowest price seen in your last search or scan." },
    { key = "perDay", label = "~Sells per day", tip = "An estimate. Hidden when there is too little data." },
    { key = "usedIn", label = "Used in recipes", tip = "How many of your saved recipes use it." },
    { key = "own", label = "You own", tip = "How many you have in bags, bank and on your other characters." },
    { key = "age", label = "Scan age", tip = "How long ago the price was seen." },
    { key = "advice", label = "Suggestion", tip = "Vendor it, sell it on the AH, disenchant it, keep it for crafting, or hold it. With a short reason." },
    { key = "vendor", label = "Vendor price", tip = "What a vendor pays for one and for a full stack, and what a vendor sells it for, once you have seen one." },
    { key = "disenchant", label = "Disenchant value", tip = "What it disenchants into at usual AH prices, and the Enchanting skill needed. An estimate." },
    { key = "seen", label = "Times seen", tip = "How many times the AH has shown it to us, after the usual price." },
    { key = "deposit", label = "Deposit and stack", tip = "The 24-hour deposit for one and for a full stack, and how many fit in a stack." },
}

---------------------------------------------------------------------------
-- Item facts for the advisor (C_Item.GetItemInfo, ItemDocumentation.lua:626:
-- quality 3rd, stack 8th, sellPrice 11th, classID 12th, bindType 14th)
---------------------------------------------------------------------------

local BIND_ON_PICKUP, BIND_QUEST = 1, 4
local CLASS_QUEST = 12

-- { sellPrice, stack, bindType, classID, quality } or nil (data loading or secret).
local function itemFacts(itemID)
    local ok, name, _, quality, _, _, _, _, stack, _, _, sellPrice, classID, _, bindType =
        pcall(C_Item.GetItemInfo, itemID)
    if not ok or name == nil then return nil end
    if ns.AnySecret(name, quality, stack, sellPrice, classID, bindType) then return nil end
    return {
        sellPrice = max(0, floor(tonumber(sellPrice) or 0)),
        stack = max(1, floor(tonumber(stack) or 1)),
        bindType = tonumber(bindType) or 0,
        classID = tonumber(classID),
        quality = tonumber(quality),
    }
end

-- True when this character carries the item and every copy in the bags
-- is bound (a bind-on-equip item that was worn, for example).
local function boundInBags(itemID)
    local Inv = ns.Inv
    if not (Inv and type(Inv.BagSlots) == "function") then return false end
    local any = false
    for _, s in ipairs(Inv.BagSlots()) do
        if s.itemID == itemID then
            if not s.bound then return false end
            any = true
        end
    end
    return any
end

-- Bound items cannot go on the AH: bind on pickup, quest items, or every
-- copy we carry is soulbound.
local function isBound(itemID, facts)
    if facts.bindType == BIND_ON_PICKUP or facts.bindType == BIND_QUEST then return true end
    if facts.classID == CLASS_QUEST then return true end
    return boundInBags(itemID)
end

local function num(v)
    if ns.IsSecret(v) or type(v) ~= "number" or v ~= v then return nil end
    return v
end

local function rules()
    local R = ns.AH and ns.AH.Rules
    if R and type(R.AfterCut) == "function" then return R end
    return nil
end

-- What you receive after the AH cut (Rules.AfterCut; 5% when Rules is missing).
local function afterCut(total)
    local R = rules()
    if R then return R.AfterCut(total) end
    return total - floor(total * 5 / 100)
end

---------------------------------------------------------------------------
-- Deposit. Exact while the AH is open (C_AuctionHouse.CalculateCommodityDeposit
-- / CalculateItemDeposit, AuctionHouseDocumentation.lua:11, 28, with a bag
-- location); each exact read teaches the rate deposit / (sellPrice * qty)
-- for that duration (client.deposit[dur]). Away from the AH: the learned
-- rate, else an estimate, shown with "~". UNVERIFIED (T36)
---------------------------------------------------------------------------

local DEPOSIT_DUR = 2                                  -- 24 hours on this AH
local DEFAULT_RATE = { [1] = 0.15, [2] = 0.30, [3] = 0.60 } -- of the vendor price; UNVERIFIED (T36)
local RATE_REFRESH = 86400                             -- re-save an unchanged rate once a day
local RATE_MIN, RATE_MAX = 0.01, 3                     -- a rate outside this is ignored
local LEARN_MIN_BASE = 1000                            -- learn only from a vendor value of 10s or more

local function depositStore(create)
    local db = Data.db
    if not db then return nil end
    if type(db.client) ~= "table" then
        if not create then return nil end
        db.client = {}
    end
    if type(db.client.deposit) ~= "table" then
        if not create then return nil end
        db.client.deposit = {}
    end
    return db.client.deposit
end

local function learnedRate(dur)
    local d = depositStore(false)
    local e = d and d[dur]
    if type(e) == "table" and num(e.rate) and e.rate >= RATE_MIN and e.rate <= RATE_MAX then return e.rate end
    return nil
end

local function learnRate(dur, rate)
    if not Data.CanWrite() or not num(rate) or rate < RATE_MIN or rate > RATE_MAX then return end
    local d = depositStore(true)
    if not d then return end
    local e = d[dur]
    local now = time()
    if type(e) == "table" and num(e.rate) and math.abs(e.rate - rate) < 0.0005
        and now - (tonumber(e.at) or 0) < RATE_REFRESH then return end
    d[dur] = { rate = rate, at = now }
end

-- An unbound bag location holding the item, or nil.
local function bagLocation(itemID)
    local Inv = ns.Inv
    if not (ItemLocation and Inv and type(Inv.BagSlots) == "function") then return nil end
    for _, s in ipairs(Inv.BagSlots()) do
        if s.itemID == itemID and s.bag and s.slot and not s.bound then
            local loc = ItemLocation:CreateFromBagAndSlot(s.bag, s.slot)
            local okE, exists = pcall(C_Item.DoesItemExist, loc)
            if okE and exists == true then
                local okI, id = pcall(C_Item.GetItemID, loc)
                if okI and not ns.IsSecret(id) and id == itemID then return loc end
            end
        end
    end
    return nil
end

local function exactDeposit(itemID, qty, dur)
    local AH = ns.AH
    if not (AH and type(AH.IsOpen) == "function" and AH.IsOpen()) then return nil end
    if not C_AuctionHouse then return nil end
    local loc = bagLocation(itemID)
    if not loc then return nil end
    local CS = Enum and Enum.ItemCommodityStatus
    local okS, status = pcall(C_AuctionHouse.GetItemCommodityStatus, loc)
    local commodity = (okS and CS and not ns.IsSecret(status) and status == CS.Commodity) and true or false
    local ok, d
    if commodity then
        ok, d = pcall(C_AuctionHouse.CalculateCommodityDeposit, itemID, dur, qty)
    else
        ok, d = pcall(C_AuctionHouse.CalculateItemDeposit, loc, dur, qty)
    end
    d = ok and num(d)
    if not d or d < 0 then return nil end
    return floor(d), commodity
end

-- As the game shows it: whole silver when the AH takes no copper values.
local function roundDeposit(d)
    local R = rules()
    if R and type(R.CopperAllowed) == "function" and not R.CopperAllowed() and d > 0 then
        return math.ceil(d / 100) * 100
    end
    return d
end

-- copper, exact: the deposit for qty of the item for duration dur (default
-- 2, 24 hours). exact is false for an estimate. nil when the item's data
-- is not loaded.
function Tooltip.Deposit(itemID, qty, dur)
    itemID = tonumber(itemID)
    if not itemID or ns.IsSecret(itemID) then return nil end
    qty = max(1, floor(tonumber(qty) or 1))
    dur = tonumber(dur) or DEPOSIT_DUR
    local facts = itemFacts(itemID)
    if not facts then return nil end
    local d, commodity = exactDeposit(itemID, qty, dur)
    if d then
        -- Learn only from reads that carry real information: a vendor value
        -- big enough that rounding can't skew it, and one item or a
        -- commodity (a stack read on a short bag slot could be off).
        local base = facts.sellPrice * qty
        if base >= LEARN_MIN_BASE and d > 0 and (qty == 1 or commodity) then
            learnRate(dur, d / base)
        end
        return roundDeposit(d), true
    end
    local rate = learnedRate(dur) or DEFAULT_RATE[dur] or DEFAULT_RATE[DEPOSIT_DUR]
    return roundDeposit(floor(facts.sellPrice * qty * rate + 0.5)), false
end

---------------------------------------------------------------------------
-- The advisor (plan decision 14). Tooltip.Advice(itemID, count) ->
-- { key, text, reason, color } or nil:
--   keep        used in one of your recipes;
--   ah          unbound, sells (~per day > 0), and after the cut and the
--               deposit you risk losing it beats the vendor by your margin;
--   hold        would be ah, but the fresh lowest is under 70% of usual;
--   disenchant  one of your characters has the skill (you, for a bound
--               item) and the materials after the cut beat the other
--               options and the vendor margin;
--   vendor      otherwise, when a vendor buys it.
-- The deposit at risk: a listing sells with chance p (sales per day over
-- what is listed, kept to 5-95%), so before it sells you expect (1 - p) / p
-- failed listings, each losing the deposit (counted up to 5).
---------------------------------------------------------------------------

local HOLD_SHARE = 0.70      -- lowest under this share of usual: hold
local HOLD_FRESH = 86400     -- the lowest counts as fresh for a day
local P_MIN, P_MAX = 0.05, 0.95
local MAX_LOST_LISTINGS = 5

local function marginSettings()
    local mode = Data.Get("advisor.mode")
    if mode ~= "fixed" then mode = "pct" end
    local pct = max(0, min(200, floor(tonumber(Data.Get("advisor.pct")) or 20)))
    local fixed = max(0, floor(tonumber(Data.Get("advisor.fixed")) or 5000))
    return mode, pct, fixed
end

-- True when value beats the vendor price by the player's margin.
local function beatsVendor(value, vendor)
    local mode, pct, fixed = marginSettings()
    if mode == "fixed" then return value > vendor + fixed end
    return value > vendor * (1 + pct / 100)
end

local function sellChance(itemID, count, perDay)
    local P = ns.Prices
    local listed = P and P.GetListed and num((P.GetListed(itemID))) or 0
    local competing = max(count, listed)
    local p = perDay / max(1, competing)
    return max(P_MIN, min(P_MAX, p))
end

local function money(c) return UI.FormatMoney(c) end

function Tooltip.Advice(itemID, count)
    itemID = tonumber(itemID)
    if not itemID or ns.IsSecret(itemID) then return nil end
    count = max(1, floor(tonumber(count) or 1))
    local facts = itemFacts(itemID)
    if not facts then return nil end
    local bound = isBound(itemID, facts)
    local vendor = facts.sellPrice * count

    -- Keep for crafting.
    local R = ns.Craft and ns.Craft.Recipes
    if R and type(R.UsedIn) == "function" then
        local okU, n = pcall(R.UsedIn, itemID)
        n = okU and num(n)
        if n and n > 0 then
            return { key = "keep", text = "Keep for crafting",
                reason = n == 1 and "used in 1 recipe" or ("used in " .. n .. " recipes"), color = "highlight" }
        end
    end

    -- The AH, at the usual price.
    local P = ns.Prices
    local usual = P and P.GetUsual and num(P.GetUsual(itemID))
    local perDay = P and P.GetPerDay and num(P.GetPerDay(itemID))
    local ahNet, ahWhy = nil, nil
    if bound then
        ahWhy = "soulbound"
    elseif not usual or usual <= 0 then
        ahWhy = "no AH price yet"
    elseif not perDay or perDay <= 0 then
        ahWhy = "doesn't sell on the AH"
    else
        local deposit = Tooltip.Deposit(itemID, count, DEPOSIT_DUR) or 0
        local p = sellChance(itemID, count, perDay)
        local lost = min(MAX_LOST_LISTINGS, (1 - p) / p)
        ahNet = afterCut(usual * count) - floor(deposit * lost + 0.5)
        if not beatsVendor(ahNet, vendor) then
            ahWhy = "the AH isn't worth it"
            ahNet = nil
        end
    end

    -- Disenchant.
    local D = ns.Disenchant
    local deNet, deWho = nil, nil
    if D and type(D.Outcomes) == "function" then
        local list, info = D.Outcomes(itemID)
        if list and info then
            local key, who = D.WhoCan(info.skill, bound)
            local value = key and D.Value(itemID)
            if value and value > 0 then
                local net = afterCut(value * count)
                if beatsVendor(net, vendor) and (not ahNet or net > ahNet) then
                    deNet = net
                    deWho = (key == Data.CharKey()) and "you" or who
                end
            end
        end
    end

    if deNet then
        return { key = "disenchant", text = "Disenchant",
            reason = "~" .. money(deNet) .. ", " .. tostring(deWho) .. " can", color = "highlight" }
    end
    if ahNet then
        local low, seenAt
        if P and P.GetLowest then low, seenAt = P.GetLowest(itemID) end
        low, seenAt = num(low), num(seenAt)
        if low and seenAt and time() - seenAt <= HOLD_FRESH and low < usual * HOLD_SHARE then
            local under = floor((1 - low / usual) * 100 + 0.5)
            return { key = "hold", text = "Hold",
                reason = "the AH is " .. under .. "% under usual now", color = "warn" }
        end
        local gain = ahNet - vendor
        return { key = "ah", text = "Sell on the AH",
            reason = (vendor > 0) and ("+" .. money(gain) .. " over a vendor") or ("~" .. money(ahNet) .. " after the cut"),
            color = "good" }
    end
    if facts.sellPrice > 0 then
        return { key = "vendor", text = "Vendor this", reason = ahWhy or "the AH isn't worth it", color = "text" }
    end
    return nil
end

---------------------------------------------------------------------------
-- The advisor's line providers
---------------------------------------------------------------------------

-- Suggestion: above the price lines.
Tooltip.AddLineProvider("advice", function(itemID, ctx)
    local a = Tooltip.Advice(itemID, ctx and ctx.stack or 1)
    if not a then return nil end
    return { { "Suggestion", a.text .. " · " .. a.reason, a.color } }
end, 5)

-- Vendor price: one and a full stack, then the merchant's price when seen.
Tooltip.AddLineProvider("vendor", function(itemID, ctx)
    local facts = itemFacts(itemID)
    if not facts then return nil end
    local rows = {}
    if facts.sellPrice > 0 then
        local text = money(facts.sellPrice)
        if facts.stack > 1 then
            text = text .. " · " .. facts.stack .. " for " .. money(facts.sellPrice * facts.stack)
        end
        rows[1] = { "Vendor pays", text, "text" }
    else
        rows[1] = { "Vendor pays", "nothing", "textDim" }
    end
    local Cost = ns.Craft and ns.Craft.Cost
    if Cost and type(Cost.VendorPrice) == "function" then
        local buy = num(Cost.VendorPrice(itemID))
        if buy and buy > 0 then rows[#rows + 1] = { "Vendor sells", money(buy), "text" } end
    end
    return rows
end, 60)

-- Deposit for 24 hours (one and a full stack), then the stack size.
Tooltip.AddLineProvider("deposit", function(itemID)
    local facts = itemFacts(itemID)
    if not facts then return nil end
    local rows = {}
    if not isBound(itemID, facts) then
        local one, exact = Tooltip.Deposit(itemID, 1, DEPOSIT_DUR)
        if one and (exact or one > 0) then
            local mark = exact and "" or "~"
            local text = mark .. money(one)
            if facts.stack > 1 then
                local all = Tooltip.Deposit(itemID, facts.stack, DEPOSIT_DUR)
                if all then text = text .. " · " .. facts.stack .. " for " .. mark .. money(all) end
            end
            local R = rules()
            local dur = (R and type(R.DurationShort) == "function") and R.DurationShort(DEPOSIT_DUR) or "24 h"
            rows[#rows + 1] = { "Deposit (" .. dur .. ")", text, "text" }
        end
    end
    if facts.stack > 1 then rows[#rows + 1] = { "Stack size", tostring(facts.stack), "text" } end
    return rows
end, 70)

local function avgText(avg)
    if avg == floor(avg) then return tostring(avg) end
    return string.format("%.1f", avg)
end

-- Disenchant value and one line per material.
Tooltip.AddLineProvider("disenchant", function(itemID)
    local D = ns.Disenchant
    if not (D and type(D.Outcomes) == "function") then return nil end
    local list, info = D.Outcomes(itemID)
    if not list then return nil end
    local value = D.Value(itemID)
    local head = (value and ("~" .. money(value)) or "no prices yet") .. " · skill " .. info.skill
    local rows = { { "Disenchant value", head, "text" } }
    for _, o in ipairs(list) do
        local u = D.UsualOf(o.itemID)
        rows[#rows + 1] = {
            "   " .. D.PctText(o.chance) .. " " .. D.MaterialName(o.itemID) .. " x" .. avgText(o.avg),
            u and (money(u) .. " each") or "no price",
            "textDim",
        }
    end
    return rows
end, 80)

---------------------------------------------------------------------------
-- Settings card "Tooltip lines" (contract 8.1 card shape, as
-- Rules.BuildSettingsCard): a check per line in two columns, then the
-- sell-or-vendor margin (Percent | Fixed, a stepper or a money input).
-- Every built card follows SettingsChanged.
---------------------------------------------------------------------------

local SC_PAD_X, SC_PAD_Y, SC_TITLE_GAP, SC_ROW_GAP = 16, 14, 12, 8
local settingsCards = setmetatable({}, { __mode = "k" })
local EXPLAIN_W = 260

-- The margin explanation wraps: size its row to the text at the current font.
local function fitExplain(card)
    local er, fs = card.esExplainRow, card.esExplain
    if not (er and fs) then return end
    er.esH = max(16, UI.FitTextHeight(fs, EXPLAIN_W))
    er:SetHeight(er.esH)
end

-- Registered at load, so it runs before Settings' ThemeChanged relayout
-- (Tooltip.lua loads before Setup/Settings.lua) and after the fonts change.
ns.Listen("ThemeChanged", function()
    for card in pairs(settingsCards) do fitExplain(card) end
end, "tooltip settings card fit")

local function syncCard(card)
    for key, check in pairs(card.esChecks) do
        check:SetChecked(lineOn(key))
    end
    local mode, pct, fixed = marginSettings()
    card.esMode:SetValue(mode)
    card.esPct:SetValue(pct)
    card.esPctText:SetShown(mode == "pct")
    card.esPct:SetShown(mode == "pct")
    local m = card.esFixed
    if not (m.esGold:HasFocus() or m.esSilver:HasFocus() or m.esCopper:HasFocus()) then
        m:SetCopper(fixed)
    end
    m:SetShown(mode == "fixed")
end

function Tooltip.BuildSettingsCard(parent)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card.esHead = UI.Text(card, "head", "text", { text = "Tooltip lines" })
    card.esHead:SetPoint("TOPLEFT", card, "TOPLEFT", SC_PAD_X, -SC_PAD_Y)
    card.esRows = {}
    card.esHeight = 1
    card.esChecks = {}

    local function addRow(height, gap)
        local r = CreateFrame("Frame", nil, card)
        r:SetHeight(height)
        r.esH = height
        r.esGap = gap or SC_ROW_GAP
        card.esRows[#card.esRows + 1] = r
        return r
    end

    -- The lines, two to a row.
    local r, first
    for i, line in ipairs(Tooltip.LINES) do
        local left = (i % 2 == 1)
        if left then r = addRow(22, 6) end
        local key = line.key
        local check = UI.Check(r, line.label, function(_, checked)
            Data.Set("tooltip." .. key, checked and true or false)
        end, { tooltip = line.label, tooltipBody = line.tip })
        if left then
            check:SetPoint("LEFT", r, "LEFT", 0, 0)
            first = check
            local a = check
            r.esNeed = function() return a:GetWidth() end
        else
            check:SetPoint("LEFT", r, "CENTER", 0, 0)
            local a, b = first, check
            r.esNeed = function() return max(a:GetWidth(), b:GetWidth()) * 2 + 24 end
        end
        card.esChecks[key] = check
    end
    -- The last row of checks gets the normal gap before the margin.
    card.esRows[#card.esRows].esGap = 14

    -- Margin: a heading line and a short explanation.
    local hr = addRow(18, 4)
    local title = UI.Text(hr, "body", "text", { text = "Sell or vendor margin" })
    title:SetPoint("LEFT", hr, "LEFT", 0, 0)
    hr.esNeed = function() return title:GetUnboundedStringWidth() end

    -- Measured at EXPLAIN_W (the row's esNeed, so every row is at least
    -- that wide): the height fits at any font size (fitExplain).
    local er = addRow(16, 8)
    local explain = UI.Text(er, "small", "textDim", { wrap = true, justifyV = "TOP",
        text = "The AH must beat a vendor by this much, after the cut and deposit." })
    explain:SetPoint("TOPLEFT", er, "TOPLEFT", 0, 0)
    er.esNeed = function() return EXPLAIN_W end
    card.esExplainRow = er
    card.esExplain = explain
    fitExplain(card)

    local cr = addRow(30, SC_ROW_GAP)
    card.esMode = UI.Segmented(cr, {
        { value = "pct", label = "Percent", tooltip = "A share of what a vendor pays." },
        { value = "fixed", label = "Fixed", tooltip = "A set amount more than a vendor pays." },
    }, function(value) Data.Set("advisor.mode", value) end)
    card.esMode:SetPoint("LEFT", cr, "LEFT", 0, 0)

    card.esPct = UI.Stepper(cr, { min = 0, max = 200, step = 5, value = 20,
        onChange = function(v) Data.Set("advisor.pct", v) end })
    card.esPct:SetPoint("LEFT", card.esMode, "RIGHT", 12, 0)
    card.esPctText = UI.Text(cr, "body", "text2", { text = "% more" })
    card.esPctText:SetPoint("LEFT", card.esPct, "RIGHT", 6, 0)

    card.esFixed = UI.MoneyInput(cr, { onChange = function(copper)
        Data.Set("advisor.fixed", max(0, floor(tonumber(copper) or 0)))
    end })
    card.esFixed:SetPoint("LEFT", card.esMode, "RIGHT", 12, 0)

    cr.esNeed = function()
        local pctW = card.esPct:GetWidth() + 6 + card.esPctText:GetUnboundedStringWidth()
        return card.esMode:GetWidth() + 12 + max(pctW, card.esFixed:GetWidth())
    end

    -- Standalone layout (Settings.lua may place the rows itself instead).
    function card:esLayout()
        fitExplain(self)
        local headH = max(16, math.ceil(self.esHead:GetStringHeight() or 16))
        local y = SC_PAD_Y + headH + SC_TITLE_GAP
        local lastGap = 0
        for _, row in ipairs(self.esRows) do
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", self, "TOPLEFT", SC_PAD_X, -y)
            row:SetPoint("TOPRIGHT", self, "TOPRIGHT", -SC_PAD_X, -y)
            y = y + row.esH + row.esGap
            lastGap = row.esGap
        end
        self.esHeight = floor(y - lastGap + SC_PAD_Y + 0.5)
        self:SetHeight(self.esHeight)
        return self.esHeight
    end
    card:esLayout()

    settingsCards[card] = true
    syncCard(card)
    return card
end

local function syncSettingsCards(path)
    if type(path) == "string" and not (path:find("^tooltip%.") or path:find("^advisor%.")
        or path == "tooltip" or path == "advisor") then return end
    for card in pairs(settingsCards) do syncCard(card) end
end
ns.Listen("SettingsChanged", syncSettingsCards, "tooltip settings card")
ns.Listen("DataReady", function() syncSettingsCards() end, "tooltip settings card data")
ns.Listen("PlayerReady", function() syncSettingsCards() end, "tooltip settings card ready")

---------------------------------------------------------------------------
-- Probes (read-only)
---------------------------------------------------------------------------

local function hoveredItem()
    local ok, name, link = pcall(GameTooltip.GetItem, GameTooltip)
    if not ok or ns.AnySecret(name, link) or type(link) ~= "string" then return nil end
    return tonumber(link:match("item:(%d+)")), link
end

ns.Probe.Register("tooltip", function(add)
    add("post-call installed: %s, lines on: %s, in combat: %s (lines skip combat)",
        tostring(Tooltip.hooked), tostring(Tooltip.enabled), tostring(InCombatLockdown()))
    local on = {}
    for _, line in ipairs(Tooltip.LINES) do on[#on + 1] = line.key .. "=" .. (lineOn(line.key) and "on" or "off") end
    add("settings: %s", table.concat(on, " "))
    add("extra line providers: %d; recipe counts for \"Used in\": %s", #providers,
        tostring(ns.Craft ~= nil and ns.Craft.Recipes ~= nil and type(ns.Craft.Recipes.UsedIn) == "function"))
    local _, link = hoveredItem()
    if link then
        add("GameTooltip shows %s (T9)", tostring(link))
    else
        add("hover an item in your bags, a chat link and the AH, then check the lines (T9)")
    end
end)

ns.Probe.Register("advisor", function(add)
    local on = {}
    for _, k in ipairs({ "advice", "vendor", "disenchant", "seen", "deposit" }) do
        on[#on + 1] = k .. "=" .. (lineOn(k) and "on" or "off")
    end
    add("advisor lines: %s", table.concat(on, " "))
    local mode, pct, fixed = marginSettings()
    add("margin: %s (%d%%, fixed %d copper)", mode, pct, fixed)

    local rates = {}
    local d = depositStore(false)
    for dur = 1, 3 do
        local e = d and d[dur]
        if type(e) == "table" and num(e.rate) then
            rates[#rates + 1] = string.format("%d: %.3f (%s)", dur, e.rate, ago(time() - (tonumber(e.at) or 0)))
        end
    end
    add("learned deposit rates: %s; default for 24 h %.2f (T36)",
        #rates > 0 and table.concat(rates, ", ") or "none yet, open the AH and hover an item in your bags",
        DEFAULT_RATE[DEPOSIT_DUR])

    local nVendor = 0
    local vendorTable = Data.db and Data.db.vendor
    if type(vendorTable) == "table" then for _ in pairs(vendorTable) do nVendor = nVendor + 1 end end
    add("vendor buy prices stored: %d (T35)", nVendor)
    add("Prices.GetSeen present: %s; Disenchant loaded: %s",
        tostring(type(ns.Prices.GetSeen) == "function"), tostring(ns.Disenchant ~= nil and type(ns.Disenchant.Outcomes) == "function"))

    local id, link = hoveredItem()
    if not id then
        add("hover an item, then run this again")
        return
    end
    local facts = itemFacts(id)
    if not facts then
        add("%s: item data is loading", tostring(link))
        return
    end
    add("%s: sell %d, stack %d, bindType %d, bound %s", tostring(link), facts.sellPrice, facts.stack,
        facts.bindType, tostring(isBound(id, facts)))
    local dep, exact = Tooltip.Deposit(id, 1, DEPOSIT_DUR)
    add("deposit for one, 24 h: %s (%s)", tostring(dep), exact and "exact" or "estimate")
    local a = Tooltip.Advice(id, 1)
    if a then
        add("advice: %s - %s (%s)", a.key, a.text, a.reason)
    else
        add("advice: none")
    end
end)
