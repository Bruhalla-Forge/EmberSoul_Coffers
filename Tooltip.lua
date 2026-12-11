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
-- Extension point: Tooltip.AddLineProvider(setting, fn) adds a line after
-- ~sells per day. One provider per setting key: a later one with the same
-- key replaces the earlier one, so a line is never added twice.
-- Built in (chunk 2): "Used in" / "N of your recipes" (setting "usedIn"),
-- counted by ns.Craft.Recipes.UsedIn (looked up at hover time).

local ADDON, ns = ...
local Tooltip, Theme, UI, Data = ns.Tooltip, ns.Theme, ns.UI, ns.Data

Tooltip.enabled = true
Tooltip.hooked = false

local FRESH_LOWEST = 3600   -- "Lowest now" when seen within an hour, else "Lowest seen"
local MAX_ALTS = 3          -- alts named in "You own"; the rest are counted

local providers = {}        -- { setting, fn(itemID) -> label, text }
local done = setmetatable({}, { __mode = "k" }) -- tooltip -> { link, lines } after our lines

-- fn(itemID) returns label, valueText (or nil for no line). setting is the
-- key under settings.tooltip that turns the line on and off; a provider for
-- a key that already has one replaces it (in the same place).
function Tooltip.AddLineProvider(setting, fn)
    if type(fn) ~= "function" then return end
    if setting ~= nil then
        for _, p in ipairs(providers) do
            if p.setting == setting then
                p.fn = fn
                return
            end
        end
    end
    providers[#providers + 1] = { setting = setting, fn = fn }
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

    local Prices = ns.Prices
    local now = time()
    local stack = 1
    local shift = IsShiftKeyDown()
    local maxStack = stackSize(itemID)
    if shift and maxStack > 1 then stack = maxStack end
    local suffix = stack > 1 and (" (x" .. stack .. ")") or ""

    local lines = {} -- { left, right, rightColor }
    local usual = Prices.GetUsual and Prices.GetUsual(itemID) or nil
    if lineOn("usual") and usual then
        lines[#lines + 1] = { "Usual price" .. suffix, UI.FormatMoney(usual * stack), "text" }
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
    for _, p in ipairs(providers) do
        if not p.setting or lineOn(p.setting) then
            local okP, label, text = pcall(p.fn, itemID)
            if okP and label and text then lines[#lines + 1] = { tostring(label), tostring(text), "text" } end
        end
    end
    if lineOn("own") then
        local own = ownText(itemID)
        if own then lines[#lines + 1] = { "You own", own, "text" } end
    end
    if #lines == 0 then return end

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
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("tooltip", function(add)
    add("post-call installed: %s, lines on: %s, in combat: %s (lines skip combat)",
        tostring(Tooltip.hooked), tostring(Tooltip.enabled), tostring(InCombatLockdown()))
    local keys = { "usual", "lowest", "perDay", "usedIn", "own", "age" }
    local on = {}
    for _, k in ipairs(keys) do on[#on + 1] = k .. "=" .. (lineOn(k) and "on" or "off") end
    add("settings: %s", table.concat(on, " "))
    add("extra line providers: %d; recipe counts for \"Used in\": %s", #providers,
        tostring(ns.Craft ~= nil and ns.Craft.Recipes ~= nil and type(ns.Craft.Recipes.UsedIn) == "function"))
    local ok, name, link = pcall(GameTooltip.GetItem, GameTooltip)
    if ok and link and not ns.AnySecret(name, link) then
        add("GameTooltip shows %s (T9)", tostring(link))
    else
        add("hover an item in your bags, a chat link and the AH, then check the lines (T9)")
    end
end)
