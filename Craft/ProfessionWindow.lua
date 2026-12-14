-- EmberSoul Coffers: the compact profession window (GPL-3.0, see Core.lua).
--
-- Shown where the game's profession window would be while one of this
-- character's trade skills is open and Coffers runs professions
-- (Craft/Takeover.lua decides when). Mockup: ProfessionWindow.dc.html.
--   * Header: emblem, profession tabs (a click shows that profession's saved
--     recipes; its detail card offers "Open <Prof>"), a status pill, "Full
--     window" (the main window's Recipes page), the swap icon ("Use the
--     game's own profession window", asked once more in a small menu) and
--     Close (also closes the profession).
--   * Body: the Recipes page's shared list + detail (Pages.BuildRecipeView in
--     Craft/RecipesPage.lua, loaded before this file).
--   * Footer: the queue bar from Craft/Queue.lua (Queue.BuildBar) is the footer.
-- A plain frame with no global name: Escape reaches the parked
-- ProfessionsFrame, whose OnHide closes us through Takeover. Movable by the
-- header; the spot is saved in settings.craft.compact. Built on first show.
--
-- Restricted calls: none here. The shared detail card (RecipesPage.lua) and
-- the queue bar (Queue.lua) own theirs.
--
-- API (contract 9.4): Compact.Show(skillLineID), Compact.Hide(), Compact.IsShown().

local ADDON, ns = ...
local Craft = ns.Craft
local UI, Theme, Data = ns.UI, ns.Theme, ns.Data

Craft.Compact = Craft.Compact or {}
local Compact = Craft.Compact

local W, H = 940, 640
local EDGE_H, HEAD_H, FOOT_H = 2, 46, 54
local PAD = 12
-- The game's left panel slot (UIPanelLayoutFrame.lua:3-4), as Window's EMBED_*.
local EMBED_LEFT, EMBED_TOP = 16, -116
local TAB_H, TAB_GAP = 30, 4
local MIDDOT = " \194\183 "

if UI.GLYPHS and not UI.GLYPHS.swap then
    -- Two arrows, one each way (the swap icon).
    UI.GLYPHS.swap = {
        { 0.42, 0.17, -0.42, 0.17 }, { -0.42, 0.17, -0.24, 0.35 }, { -0.42, 0.17, -0.24, -0.01 },
        { -0.42, -0.17, 0.42, -0.17 }, { 0.42, -0.17, 0.24, 0.01 }, { 0.42, -0.17, 0.24, -0.35 },
    }
end

local frame        -- the window once built
local closing = false
local view = {
    skill = nil,      -- skill line shown
}

local function T() return Theme.tokens end

-- Call a function on another module if it exists yet.
local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function Recipes() return ns.Craft.Recipes end
local function Queue() return ns.Craft.Queue end
local function Takeover() return ns.Craft.Takeover end
local function myKey() return Data.CharKey() end

local function isLive(skill)
    if not skill then return false end
    return call(Recipes(), "IsLive", skill) and true or false
end

local function profName(skill)
    return (skill and call(Recipes(), "ProfessionName", skill)) or "your profession"
end

local function daysAgo(t)
    if not t or ns.IsSecret(t) then return nil end
    local d = math.floor((time() - t) / 86400)
    if d <= 0 then return "today" end
    if d == 1 then return "1 day ago" end
    return d .. " days ago"
end

---------------------------------------------------------------------------
-- Position
---------------------------------------------------------------------------

local function applyPosition()
    if not frame then return end
    frame:ClearAllPoints()
    local c = Data.Get("craft.compact")
    if type(c) == "table" and type(c.point) == "string" and tonumber(c.x) and tonumber(c.y) then
        frame:SetPoint(c.point, UIParent, c.point, tonumber(c.x), tonumber(c.y))
        return
    end
    local s = frame:GetScale()
    if not s or s <= 0 then s = 1 end
    frame:SetPoint("TOPLEFT", UIParent, "TOPLEFT", EMBED_LEFT / s, EMBED_TOP / s)
end

-- Saves the spot as our centre's offset from UIParent's centre.
local function savePosition()
    if not frame then return end
    frame:SetUserPlaced(false)
    local cx, cy = frame:GetCenter()
    local ux, uy = UIParent:GetCenter()
    if not (cx and ux) then return end
    local ratio = UIParent:GetEffectiveScale() / frame:GetEffectiveScale()
    local x = math.floor(cx - ux * ratio + 0.5)
    local y = math.floor(cy - uy * ratio + 0.5)
    frame:ClearAllPoints()
    frame:SetPoint("CENTER", UIParent, "CENTER", x, y)
    local c = Data.Get("craft.compact")
    if type(c) == "table" then
        c.point, c.x, c.y = "CENTER", x, y
    end
end

---------------------------------------------------------------------------
-- Header: profession tabs
---------------------------------------------------------------------------

local function paintTab(b)
    if b.esOn then
        UI.PaintBackdropGradient(b, "DOWN", "highlight", "highlight", 0.12, 0.03, "highlight", 0.65)
    else
        UI.PaintBackdrop(b, "panel", nil, (b.esHover and not b.esOff) and "border2" or "line", nil)
    end
    Theme.ApplyFont(b.esName, "body")
    Theme.TextColor(b.esName, "text")
    Theme.ApplyFont(b.esSkill, "small")
    Theme.TextColor(b.esSkill, "textDim")
    b.esSkill:SetShown(b.esOn and true or false)
    local w = b.esName:GetUnboundedStringWidth() + 20
    if b.esOn then w = w + b.esSkill:GetUnboundedStringWidth() + 6 end
    b:SetWidth(math.max(40, math.floor(w + 0.5)))
    b:SetAlpha(b.esOff and 0.5 or 1)
end

local function makeTab(parent)
    local b = CreateFrame("Button", nil, parent)
    b:RegisterForClicks("AnyUp")
    b:SetMotionScriptsWhileDisabled(true)
    b:SetHeight(TAB_H)
    UI.Backdrop(b, "control")
    b.esName = b:CreateFontString(nil, "OVERLAY")
    b.esName:SetWordWrap(false)
    b.esName:SetPoint("LEFT", b, "LEFT", 10, 0)
    b.esSkill = b:CreateFontString(nil, "OVERLAY")
    b.esSkill:SetWordWrap(false)
    b.esSkill:SetPoint("LEFT", b.esName, "RIGHT", 6, 0)
    Theme.Register(b, paintTab)   -- sets the fonts before any text
    b:HookScript("OnEnter", ns.Guard(function(self) self.esHover = true; paintTab(self) end, "profession tab enter"))
    b:HookScript("OnLeave", ns.Guard(function(self) self.esHover = false; paintTab(self) end, "profession tab leave"))
    UI.AttachTooltip(b, function(self) return self.esTipTitle2 end, function(self) return self.esTipBody2 end,
        "ANCHOR_BOTTOM")
    -- A click shows that profession's saved recipes (mockup: pick). Opening
    -- it is the detail card's "Open <Prof>" button. CraftViewChanged (below)
    -- moves view.skill and refreshes.
    UI.Script(b, "OnClick", function(self)
        if self.esOff or not self.esSkillLine or self.esSkillLine == view.skill then return end
        call(Craft, "SetView", myKey(), self.esSkillLine)
    end, "profession tab click")
    return b
end

local function layoutTabs()
    if not frame then return end
    local holder = frame.esTabs
    local room = holder:GetWidth() or 0
    local x = 0
    for _, b in ipairs(holder.esList) do
        if b.esUsed then
            paintTab(b)
            local w = b:GetWidth()
            if room > 0 and x + w > room then
                b:Hide()
            else
                b:ClearAllPoints()
                b:SetPoint("LEFT", holder, "LEFT", x, 0)
                b:Show()
                x = x + w + TAB_GAP
            end
        else
            b:Hide()
        end
    end
end

local function refreshTabs()
    local holder = frame.esTabs
    local key = myKey()
    local profs = key and call(Recipes(), "Professions", key) or nil
    if type(profs) ~= "table" then profs = {} end
    -- The live one always has a tab, even before Recipes knows it.
    local seen = false
    for _, p in ipairs(profs) do
        if p.skillLineID == view.skill then seen = true end
    end
    if not seen and view.skill then
        profs = { { skillLineID = view.skill, name = profName(view.skill), craftUI = true } }
        for _, p in ipairs(call(Recipes(), "Professions", key) or {}) do profs[#profs + 1] = p end
    end
    local TO = Takeover()
    for i, p in ipairs(profs) do
        local b = holder.esList[i]
        if not b then
            b = makeTab(holder)
            holder.esList[i] = b
        end
        b.esUsed = true
        b.esSkillLine = p.skillLineID
        b.esName:SetText(p.name or "?")
        local hasSkill = p.skill and p.max and not ns.AnySecret(p.skill, p.max)
        b.esSkill:SetText(hasSkill and (p.skill .. " / " .. p.max) or "")
        local live = isLive(p.skillLineID)
        b.esOn = (p.skillLineID == view.skill)
        b.esOff = (p.craftUI == false)
        if b.esOff then
            b.esTipTitle2 = (p.name or "?") .. " is a gathering profession, so it has no recipes"
            b.esTipBody2 = nil
        elseif live then
            b.esTipTitle2 = (p.name or "?") .. " is open"
            b.esTipBody2 = nil
        else
            local ago = daysAgo(p.scannedAt)
            b.esTipTitle2 = (p.name or "?") .. MIDDOT .. (ago and ("saved " .. ago) or "not saved yet")
            b.esTipBody2 = nil
        end
        -- Tabs carry no secure overlay (an older build put one here).
        call(TO, "DetachOpen", b)
    end
    for i = #profs + 1, #holder.esList do
        local b = holder.esList[i]
        b.esUsed = false
        call(TO, "DetachOpen", b)
    end
    layoutTabs()
end

local function refreshHeader()
    refreshTabs()
    local pill = frame.esPill
    if isLive(view.skill) then
        pill:SetPill(profName(view.skill) .. " window open", "good")
    else
        local cache = view.skill and call(Recipes(), "Get", myKey(), view.skill)
        local ago = type(cache) == "table" and daysAgo(cache.scannedAt)
        pill:SetPill(ago and ("Saved " .. ago) or "Not saved yet", "neutral")
    end
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------

local function refreshAll()
    if not frame then return end
    refreshHeader()
    if frame.esView then call(ns.Craft.Pages, "RefreshView", frame.esView) end
end

local function scheduleRefresh()
    if frame and frame:IsShown() then ns.Debounce("compact refresh", 0.05, refreshAll, "profession window refresh") end
end

---------------------------------------------------------------------------
-- Build
---------------------------------------------------------------------------

local function layoutChrome(f)
    local r = UI.GetRadius(f)
    local inset = 0
    if r > 0 then inset = r - math.floor(math.sqrt(r - 1)) end
    f.esEdge:ClearAllPoints()
    f.esEdge:SetPoint("TOPLEFT", f, "TOPLEFT", inset, 0)
    f.esEdge:SetPoint("TOPRIGHT", f, "TOPRIGHT", -inset, 0)
    f.esHead.esGlow:Relayout()
    if f.esFoot.esBd then f.esFoot.esBd:Relayout() end
end

local function paintWindow(f, t)
    local scale = math.max(0.5, math.min(2, tonumber(t.scale) or 1))
    if math.abs(f:GetScale() - scale) > 0.001 then
        f:SetScale(scale)
        applyPosition()
    end
    UI.PaintBackdrop(f, "bg", t.bgAlpha, "border", nil)
    Theme.Gradient(f.esEdge, "RIGHT", t.accentA, t.accentB)
    f.esHead.esGlow:PaintGradient("DOWN", "highlight", "highlight", 0.08, 0)
    Theme.SetEmblem(f.esHead.esEmblem)
    layoutChrome(f)
end

local function build()
    if frame then return frame end
    local f = CreateFrame("Frame", nil, UIParent)
    f:Hide()
    f:SetSize(W, H)
    f:SetFrameStrata("MEDIUM")
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    UI.Backdrop(f, "window")
    frame = f
    -- Fail-safe: our window goes away with the rest of us (never removed).
    ns.AddUndo("hide profession window", function() f:Hide() end)

    f.esEdge = f:CreateTexture(nil, "ARTWORK")
    f.esEdge:SetHeight(EDGE_H)

    -- Header (drag handle).
    local head = CreateFrame("Frame", nil, f)
    head:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -EDGE_H)
    head:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -EDGE_H)
    head:SetHeight(HEAD_H)
    head:EnableMouse(true)
    head:RegisterForDrag("LeftButton")
    head.esGlow = UI.RoundRect(head, { role = "fit" })
    local rule = UI.Divider(head, false, "line")
    rule:SetPoint("BOTTOMLEFT")
    rule:SetPoint("BOTTOMRIGHT")
    head.esEmblem = head:CreateTexture(nil, "ARTWORK")
    head.esEmblem:SetSize(24, 24)
    head.esEmblem:SetPoint("LEFT", head, "LEFT", 14, 0)
    UI.Script(head, "OnDragStart", function()
        if f:IsMovable() then f:StartMoving() end
    end, "profession window drag")
    UI.Script(head, "OnDragStop", function()
        f:StopMovingOrSizing()
        savePosition()
    end, "profession window drop")
    f.esHead = head

    local close = UI.IconButton(head, "close", "Close (also closes the profession)", function()
        call(Takeover(), "Close")
    end, { glyph = true, size = 30 })
    close:SetPoint("RIGHT", head, "RIGHT", -8, 0)
    -- Asks first (a small menu), so a stray click never swaps windows.
    local swap
    swap = UI.IconButton(head, "swap", "Use the game's own profession window", function()
        if UI.IsPopoverOpenFor(swap) then
            UI.ClosePopover()
            return
        end
        UI.OpenPopover(swap, {
            { value = "game", label = "Use the game's profession window",
              tooltip = "From now on. Switch back with the Coffers button on its title bar, or in Settings." },
            { value = "stay", label = "Keep this window" },
        }, function(value)
            if value == "game" then call(Takeover(), "UseGameWindow") end
        end, { width = 240 })
    end, { glyph = true, size = 30, desc = "Asks first. Switch back with the Coffers button on the game's window, or in Settings." })
    swap:SetPoint("RIGHT", close, "LEFT", -2, 0)
    local full = UI.Button(head, "Full window", function()
        call(Takeover(), "FullWindow")
    end, { height = 28, tooltip = "Open this in the full EmberSoul Coffers window" })
    full:SetPoint("RIGHT", swap, "LEFT", -8, 0)
    f.esPill = UI.Pill(head, "", "neutral")
    f.esPill:SetPoint("RIGHT", full, "LEFT", -10, 0)

    local tabs = CreateFrame("Frame", nil, head)
    tabs:SetHeight(TAB_H)
    tabs:SetPoint("LEFT", head.esEmblem, "RIGHT", 10, 0)
    tabs:SetPoint("RIGHT", f.esPill, "LEFT", -10, 0)
    tabs.esList = {}
    UI.Script(tabs, "OnSizeChanged", function() layoutTabs() end, "profession tabs size")
    f.esTabs = tabs

    -- Footer: the queue bar from Queue.lua is the footer itself (its own
    -- backdrop, sunk paint, top rule and 12 px padding). A plain empty strip
    -- only if Queue.BuildBar is missing.
    local foot = call(Queue(), "BuildBar", f)
    if type(foot) == "table" and foot.SetPoint then
        f.esQueueBar = foot
    else
        foot = CreateFrame("Frame", nil, f)
    end
    foot:ClearAllPoints()
    foot:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1)
    foot:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 1)
    foot:SetHeight(FOOT_H - 1)
    f.esFoot = foot

    -- Body: the Recipes page's list + detail.
    local body = CreateFrame("Frame", nil, f)
    body:SetPoint("TOPLEFT", head, "BOTTOMLEFT", PAD - 1, -PAD)
    body:SetPoint("BOTTOMRIGHT", foot, "TOPRIGHT", -(PAD - 1), PAD)
    f.esBody = body

    local Pages = ns.Craft.Pages
    if Pages and type(Pages.BuildRecipeView) == "function" then
        -- Shared builders (group D): it follows ns.Craft.ViewChar / ViewProf
        -- and refreshes itself.
        f.esView = Pages.BuildRecipeView(body, { compact = true })
    else
        -- RecipesPage.lua loads first, so this should never happen.
        local empty = UI.Empty(body, "Recipes unavailable",
            "The recipe list did not load. The swap icon above switches to the game's window.")
        empty:SetPoint("CENTER")
        ns.Print("the recipe list did not load, so the profession window shows no recipes.")
    end

    UI.Script(f, "OnShow", function()
        closing = false
        layoutChrome(f)
        ns.On("GET_ITEM_INFO_RECEIVED", Compact.OnItemInfo, "profession window item info")
    end, "profession window show")
    UI.Script(f, "OnHide", function()
        closing = false
        ns.Off("GET_ITEM_INFO_RECEIVED", Compact.OnItemInfo)
        call(ns.Shopping, "ClosePopover")
    end, "profession window hide")

    Theme.Register(f, paintWindow)
    applyPosition()
    return f
end

-- An item name we asked for arrived: redraw the shared view once (it
-- listens for names only while a Crafting page shows).
function Compact.OnItemInfo()
    if frame and frame.esView then
        ns.Debounce("compact names", 0.3, function() call(ns.Craft.Pages, "RefreshViews") end,
            "profession window names")
    end
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

function Compact.Show(skillLineID)
    if ns.dead then return end
    if not ns.Call(build, "profession window build") then return end
    if not skillLineID then
        local live = call(Recipes(), "Live")
        skillLineID = type(live) == "table" and live.skillLineID or view.skill
    end
    view.skill = skillLineID
    if view.skill then call(Craft, "SetView", myKey(), view.skill) end
    if not frame:IsShown() or closing then
        closing = false
        applyPosition()
        UI.FadeIn(frame, { dy = T().slideDist })
    end
    refreshAll()
end

function Compact.Hide()
    if not frame or not frame:IsShown() then return end
    closing = true
    UI.FadeOut(frame, { onDone = function() closing = false end })
end

function Compact.IsShown()
    return frame ~= nil and frame:IsShown() and not closing
end

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

ns.Listen("CraftViewChanged", function(charKey, skillLineID)
    if not (frame and frame:IsShown()) then return end
    if charKey ~= myKey() or not skillLineID or skillLineID == view.skill then return end
    view.skill = skillLineID
    scheduleRefresh()
end, "profession window view")

ns.Listen("RecipesUpdated", function(charKey)
    if charKey == nil or charKey == myKey() then scheduleRefresh() end
end, "profession window recipes")
ns.Listen("CraftCostsChanged", scheduleRefresh, "profession window costs")
ns.Listen("ProfessionOpened", scheduleRefresh, "profession window opened")
ns.Listen("ProfessionClosed", scheduleRefresh, "profession window closed")
ns.Listen("SettingsChanged", function(path)
    if type(path) ~= "string" then return end
    if path == "craft" or path:find("^craft%.filters") or path == "ahCutPct" then
        scheduleRefresh()
    end
end, "profession window settings")
ns.Listen("ThemeChanged", function()
    if frame and frame:IsShown() then layoutTabs() end
end, "profession window theme")

---------------------------------------------------------------------------
-- Probe (read-only). "craftui" is the Recipes page's section, so this one
-- is "compact".
---------------------------------------------------------------------------

ns.Probe.Register("compact", function(add)
    if not frame then
        add("profession window not built yet (open a profession)")
        return
    end
    local point, rel, relPoint, x, y = frame:GetPoint(1)
    add("shown: %s, strata: %s, scale: %.2f, point: %s %s %s %s %s",
        tostring(frame:IsShown()), tostring(frame:GetFrameStrata()), frame:GetScale() or -1,
        tostring(point), tostring(rel and rel.GetName and rel:GetName()), tostring(relPoint), tostring(x), tostring(y))
    add("view: skill line %s (live: %s)", tostring(view.skill), tostring(isLive(view.skill)))
    add("body: %s", frame.esView and "shared recipe view (RecipesPage)" or "missing (recipe list did not load)")
    add("queue bar: %s", tostring(frame.esQueueBar ~= nil))
end)
