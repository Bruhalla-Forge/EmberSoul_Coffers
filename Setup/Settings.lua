-- EmberSoul Coffers: the settings panel (GPL-3.0, see Core.lua).
--
-- One builder, Options.BuildInto(parent), puts the whole panel into any
-- plain frame: our window's Settings page (registered below, in the nav's
-- bottom slot), or a UI addon's own frame (EmberSoulCoffersAPI.Settings).
-- A panel is rounded cards:
--   left: Auction House window, Profession window, Mailbox window (who
--         runs the mailbox, Mail/Takeover.lua), Selling (AH/Rules.lua),
--         Tooltip lines and the sell-or-vendor margin (Tooltip.lua);
--   right: Appearance (a link to its page, Look/Appearance.lua), Alerts.
-- The look controls live on the Appearance page since 0.3.0.
-- Two columns when every card fits at half the width, one otherwise; it
-- scrolls when taller than its frame. Changes apply at once, and every
-- built panel follows the saved data live. Before setup is done a panel
-- only offers to open setup.
-- The game's Options > AddOns list keeps a small entry (a canvas category,
-- Blizzard_Settings.lua:134-168) whose button opens the panel in our window.

local ADDON, ns = ...
local Options = ns.Options
local Data, Theme, UI = ns.Data, ns.Theme, ns.UI

local PAD_X, PAD_Y = 16, 14     -- inside a card
local TITLE_GAP = 12            -- card heading to its first row
local ROW_GAP = 8               -- between rows in a card
local CARD_GAP = 12             -- between stacked cards
local COL_GAP = 14              -- between the two columns
local OWNER_NEED = 320          -- the width the AH-owner choices want
local WHEEL_STEP = 48           -- pixels per mouse-wheel notch
local BAR_W, BAR_GUTTER = 4, 14 -- scroll track width; room kept for it

local panels = {}     -- every built panel, in build order
local byParent = {}   -- parent frame -> panel
local canvas          -- the frame the game's Settings window shows for us
local category        -- returned by Settings.RegisterCanvasLayoutCategory
local playerReady = false

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function daylightOn()
    if ns.AH.DaylightActive then return ns.AH.DaylightActive() and true or false end
    return C_AddOns.IsAddOnLoaded("DaylightUI_AuctionHouse") and true or false
end

-- DaylightUI's profession window is on (Craft/Takeover.lua decides; looked
-- up now because that file loads after the AH ones). Unknown counts as off.
local function profDaylightOn()
    local T = ns.Craft and ns.Craft.Takeover
    if T and type(T.DaylightActive) == "function" then return T.DaylightActive() and true or false end
    return false
end

---------------------------------------------------------------------------
-- Cards and rows. A card stacks its rows under a heading; each row knows
-- its height and the width its content wants (esNeed), so the panel can
-- choose one or two columns.
---------------------------------------------------------------------------

local function newCard(parent, title)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card.esHead = UI.Text(card, "head", "text", { text = title })
    card.esHead:SetPoint("TOPLEFT", card, "TOPLEFT", PAD_X, -PAD_Y)
    card.esRows = {}
    card.esHeight = 1
    return card
end

-- gap: space after this row (default ROW_GAP).
local function addRow(card, height, gap)
    local r = CreateFrame("Frame", nil, card)
    r:SetHeight(height)
    r.esH = height
    r.esGap = gap or ROW_GAP
    card.esRows[#card.esRows + 1] = r
    return r
end

-- Places the shown rows (row.esOff hides one) and sets card.esHeight.
local function placeRows(card)
    local headH = math.max(16, math.ceil(card.esHead:GetStringHeight() or 16))
    local y = PAD_Y + headH + TITLE_GAP
    local lastGap = 0
    for _, r in ipairs(card.esRows) do
        if r.esOff then
            r:Hide()
        else
            r:ClearAllPoints()
            r:SetPoint("TOPLEFT", card, "TOPLEFT", PAD_X, -y)
            r:SetPoint("TOPRIGHT", card, "TOPRIGHT", -PAD_X, -y)
            r:Show()
            y = y + r.esH + r.esGap
            lastGap = r.esGap
        end
    end
    card.esHeight = math.floor(y - lastGap + PAD_Y + 0.5)
end

-- The width a card wants: its widest row (or heading) plus padding.
local function cardNeed(card)
    local need = card.esHead:GetUnboundedStringWidth()
    for _, r in ipairs(card.esRows) do
        if not r.esOff and r.esNeed then need = math.max(need, r.esNeed()) end
    end
    return need + PAD_X * 2
end

---------------------------------------------------------------------------
-- Building one panel's cards (c = the panel's control table)
---------------------------------------------------------------------------

local function buildOwnerCard(parent, c)
    local card = newCard(parent, "Auction House window")
    local daylight = daylightOn()
    local r = addRow(card, 1)
    c.owner = UI.OptionGroup(r, {
        { value = "coffers", title = "EmberSoul Coffers", desc = "Replaces the game's window." },
        { value = "daylight", title = "DaylightUI",
          desc = daylight and "Keep its window. EmberSoul Coffers still scans and tracks your gold."
              or "Turn on DaylightUI's Auction House module to choose this.",
          disabled = not daylight },
        { value = "blizzard", title = "The game's own window", desc = "Blizzard's window, with our prices added." },
    }, function(value)
        -- A player's pick (SetValue never calls this). Takeover hears
        -- SettingsChanged and announces the effective owner.
        Data.Set("owners.ah", value)
        Data.Set("owners.ahChosen", true)
    end, { height = 52, gap = 6 })
    c.owner:SetPoint("TOPLEFT", r, "TOPLEFT", 0, 0)
    c.owner:SetPoint("TOPRIGHT", r, "TOPRIGHT", 0, 0)
    r:SetHeight(c.owner:GetHeight())
    r.esH = c.owner:GetHeight()
    r.esNeed = function() return OWNER_NEED end
    return card
end

-- Who runs the professions (settings.owners.prof); same idiom as the AH card.
local function buildProfOwnerCard(parent, c)
    local card = newCard(parent, "Profession window")
    local daylight = profDaylightOn()
    local r = addRow(card, 1)
    c.profOwner = UI.OptionGroup(r, {
        { value = "coffers", title = "EmberSoul Coffers", desc = "Replaces the game's profession window." },
        { value = "daylight", title = "DaylightUI",
          desc = daylight and "Keep its window. EmberSoul Coffers still saves your recipes."
              or "Turn on DaylightUI's profession window to choose this.",
          disabled = not daylight },
        { value = "blizzard", title = "The game's own window", desc = "Blizzard's window. EmberSoul Coffers still saves your recipes." },
    }, function(value)
        -- A player's pick (SetValue never calls this). Craft/Takeover.lua
        -- hears SettingsChanged and announces the owner.
        Data.Set("owners.prof", value)
        Data.Set("owners.profChosen", true)
    end, { height = 52, gap = 6 })
    c.profOwner:SetPoint("TOPLEFT", r, "TOPLEFT", 0, 0)
    c.profOwner:SetPoint("TOPRIGHT", r, "TOPRIGHT", 0, 0)
    r:SetHeight(c.profOwner:GetHeight())
    r.esH = c.profOwner:GetHeight()
    r.esNeed = function() return OWNER_NEED end
    -- Read an unread profession quietly when a click opens Crafting (Craft/Takeover.lua).
    local r2 = addRow(card, 22)
    c.autoRead = UI.Check(r2, "Read unread professions when I open Crafting", function(_, checked)
        Data.Set("craft.autoRead", checked and true or false)
    end, { tooltip = "Read unread professions when I open Crafting",
           tooltipBody = "When you click into Crafting, out of combat and with no other window open, Coffers opens one profession whose recipes are new or out of date out of sight for a moment and saves them. One profession per click; Read my professions reads the next one." })
    c.autoRead:SetPoint("LEFT", r2, "LEFT", 0, 0)
    r2.esNeed = function() return c.autoRead:GetWidth() end
    return card
end

-- Who runs the mailbox (settings.owners.mail): Coffers' Mailbox pages or the
-- game's window. Same idiom as the cards above; no DaylightUI choice (we
-- step aside by ourselves while its Mailbox window is on, see the note row).
local function buildMailOwnerCard(parent, c)
    local card = newCard(parent, "Mailbox window")
    local r = addRow(card, 1)
    c.mailOwner = UI.OptionGroup(r, {
        { value = "coffers", title = "EmberSoul Coffers", desc = "Replaces the game's mailbox: inbox, letters and sending." },
        { value = "blizzard", title = "The game's own window",
          desc = "Blizzard's window. Coffers still books your mail gold." },
    }, function(value)
        -- A player's pick (SetValue never calls this). Mail/Takeover.lua
        -- hears SettingsChanged and hands the mailbox over.
        Data.Set("owners.mail", value)
        Data.Set("owners.mailChosen", true)
    end, { height = 52, gap = 6 })
    c.mailOwner:SetPoint("TOPLEFT", r, "TOPLEFT", 0, 0)
    c.mailOwner:SetPoint("TOPRIGHT", r, "TOPRIGHT", 0, 0)
    r:SetHeight(c.mailOwner:GetHeight())
    r.esH = c.mailOwner:GetHeight()
    r.esNeed = function() return OWNER_NEED end
    -- Why the game's (or DaylightUI's) mailbox opens anyway; hidden when nothing to say.
    local rn = addRow(card, 1)
    c.mailNote = UI.Text(rn, "small", "warn", { wrap = true, justifyV = "TOP" })
    c.mailNote:SetPoint("TOPLEFT", rn, "TOPLEFT", 0, 0)
    c.mailNote:SetPoint("TOPRIGHT", rn, "TOPRIGHT", 0, 0)
    c.mailNoteRow = rn
    rn.esOff = true
    -- The auction house cut used for AH sale letters (Gold/Mail.lua measures it).
    local rc = addRow(card, 18)
    c.mailCut = UI.Text(rc, "small", "textDim")
    c.mailCut:SetPoint("LEFT", rc, "LEFT", 0, 0)
    UI.AttachTooltip(rc, "Auction house cut",
        "What the auction house keeps from a sale. Measured from your sale letters once one arrives; 5% until then.")
    rc:EnableMouse(true)
    rc.esNeed = function() return math.ceil(c.mailCut:GetUnboundedStringWidth() or 0) end
    return card
end

local function buildAlertsCard(parent, c)
    local card = newCard(parent, "Alerts")
    local r = addRow(card, 22)
    c.undercut = UI.Check(r, "Tell me in chat when I'm undercut", function(_, checked)
        Data.Set("alerts.undercut", checked and true or false)
    end, { tooltip = "Undercut alert",
           tooltipBody = "While you are at the auction house, one chat line when someone lists below you." })
    c.undercut:SetPoint("LEFT", r, "LEFT", 0, 0)
    r.esNeed = function() return c.undercut:GetWidth() end
    return card
end

-- A card another module builds (same card shape; it keeps itself in step
-- with the saved data). Looked up now, so load order does not matter;
-- nil when the module or its builder is missing.
local function externalCard(module, child)
    if type(module) ~= "table" or type(module.BuildSettingsCard) ~= "function" then return nil end
    return module.BuildSettingsCard(child)
end

local function buildCards(p)
    local c = p.esC
    local child = p.esChild
    local owner = buildOwnerCard(child, c)
    local prof = buildProfOwnerCard(child, c)
    -- AH/Rules.lua: Selling (default and item-type rules). Tooltip.lua:
    -- Tooltip lines and the sell-or-vendor margin. Look/Appearance.lua: a
    -- link to the Appearance page.
    local selling = externalCard(ns.AH and ns.AH.Rules, child)
    local tooltip = externalCard(ns.Tooltip, child)
    local appearance = externalCard(ns.Look, child)
    local alerts = buildAlertsCard(child, c)
    local mailbox = buildMailOwnerCard(child, c)
    c.left, c.right, c.cards = {}, {}, {}
    local function put(list, card)
        if not card then return end
        list[#list + 1] = card
    end
    -- One by one: a missing card is nil, and ipairs would stop there.
    put(c.left, owner)
    put(c.left, prof)
    put(c.left, mailbox)
    put(c.left, selling)
    put(c.left, tooltip)
    put(c.right, appearance)
    put(c.right, alerts)
    for _, card in ipairs(c.left) do put(c.cards, card) end
    for _, card in ipairs(c.right) do put(c.cards, card) end
end

---------------------------------------------------------------------------
-- Scrolling: a ScrollFrame (SimpleScrollFrameAPI: SetScrollChild,
-- SetVerticalScroll) with a slim track and thumb on the right, shown only
-- when the cards are taller than the panel.
---------------------------------------------------------------------------

local function updateThumb(p)
    local track, thumb = p.esTrack, p.esThumb
    local trackH = track:GetHeight() or 0
    if not p.esBarOn or trackH <= 0 or p.esContentH <= 0 then return end
    local viewH = p:GetHeight() or 0
    local thumbH = math.min(trackH, math.max(20, math.floor(trackH * viewH / p.esContentH + 0.5)))
    local y = 0
    if p.esMax > 0 then y = (trackH - thumbH) * p.esOffset / p.esMax end
    thumb:SetHeight(thumbH)
    thumb:ClearAllPoints()
    thumb:SetPoint("TOP", track, "TOP", 0, -y)
    p.esThumbH = thumbH
end

local function setScroll(p, v)
    v = math.max(0, math.min(p.esMax or 0, v or 0))
    p.esOffset = v
    p.esScroll:SetVerticalScroll(v)
    updateThumb(p)
end

local function paintBar(p)
    UI.PaintBackdrop(p.esTrack, "line", nil, nil)
    local hot = p.esThumbHover or p.esDrag
    UI.PaintBackdrop(p.esThumb, hot and "highlight" or "border2", nil, nil)
end

local function cursorY(frame)
    local _, cy = GetCursorPosition()
    return cy / frame:GetEffectiveScale()
end

local function buildScroll(p)
    local scroll = CreateFrame("ScrollFrame", nil, p)
    scroll:SetPoint("TOPLEFT", p, "TOPLEFT", 0, 0)
    scroll:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", 0, 0)
    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(1, 1)
    scroll:SetScrollChild(child)
    p.esScroll, p.esChild = scroll, child
    p.esOffset, p.esMax, p.esContentH = 0, 0, 0

    -- Track: a Button so a click above or below the thumb pages.
    local track = CreateFrame("Button", nil, p)
    track:RegisterForClicks("AnyUp")
    track:SetPoint("TOPRIGHT", p, "TOPRIGHT", -2, -2)
    track:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -2, 2)
    track:SetWidth(BAR_W + 6)
    track:SetFrameLevel(scroll:GetFrameLevel() + 5)
    local line = CreateFrame("Frame", nil, track)
    line:SetPoint("TOP", track, "TOP", 0, 0)
    line:SetPoint("BOTTOM", track, "BOTTOM", 0, 0)
    line:SetWidth(BAR_W)
    UI.Backdrop(line, "pill")
    local thumb = CreateFrame("Frame", nil, track)
    thumb:SetWidth(BAR_W)
    thumb:SetHeight(20)
    thumb:SetPoint("TOP", line, "TOP", 0, 0)
    thumb:EnableMouse(true)
    UI.Backdrop(thumb, "pill")
    track:Hide()
    p.esBar, p.esTrack, p.esThumb = track, line, thumb

    Theme.Register(track, function() paintBar(p) end)
    UI.Script(track, "OnClick", function()
        local top, bottom = thumb:GetTop(), thumb:GetBottom()
        if not top or not bottom then return end
        local cy = cursorY(thumb)
        local page = math.max(WHEEL_STEP, (p:GetHeight() or 0) - 40)
        if cy > top then
            setScroll(p, p.esOffset - page)
        elseif cy < bottom then
            setScroll(p, p.esOffset + page)
        end
    end, "settings track click")

    -- Dragging the thumb: OnUpdate runs only while the button is held.
    local dragUpdate = ns.Guard(function()
        local d = p.esDrag
        if not d then return end
        local room = (line:GetHeight() or 0) - (p.esThumbH or 20)
        if room <= 0 then return end
        setScroll(p, d.v + (d.y - cursorY(thumb)) * p.esMax / room)
    end, "settings thumb drag")
    local function stopDrag()
        if not p.esDrag then return end
        p.esDrag = nil
        thumb:SetScript("OnUpdate", nil)
        paintBar(p)
    end
    UI.Script(thumb, "OnMouseDown", function(_, button)
        if button ~= "LeftButton" then return end
        p.esDrag = { y = cursorY(thumb), v = p.esOffset }
        thumb:SetScript("OnUpdate", dragUpdate)
        paintBar(p)
    end, "settings thumb down")
    UI.Script(thumb, "OnMouseUp", function() stopDrag() end, "settings thumb up")
    UI.Script(thumb, "OnHide", function() stopDrag() end, "settings thumb hide")
    UI.Script(thumb, "OnEnter", function() p.esThumbHover = true; paintBar(p) end, "settings thumb enter")
    UI.Script(thumb, "OnLeave", function() p.esThumbHover = false; paintBar(p) end, "settings thumb leave")

    UI.Script(p, "OnMouseWheel", function(_, delta)
        setScroll(p, p.esOffset - delta * WHEEL_STEP)
    end, "settings wheel")
end

---------------------------------------------------------------------------
-- Layout: one or two columns by width, scroll bar by height
---------------------------------------------------------------------------

local function stack(child, list, x, w)
    local y = 0
    for i, card in ipairs(list) do
        if i > 1 then y = y + CARD_GAP end
        card:ClearAllPoints()
        card:SetPoint("TOPLEFT", child, "TOPLEFT", x, -y)
        card:SetSize(w, card.esHeight)
        y = y + card.esHeight
    end
    return y
end

-- Lays the cards out for a content width; returns the content height.
local function arrange(p, width)
    local c = p.esC
    local need = 0
    for _, card in ipairs(c.cards) do need = math.max(need, cardNeed(card)) end
    local colW = math.floor((width - COL_GAP) / 2)
    local h
    if colW >= need then
        p.esColumns = 2
        h = math.max(stack(p.esChild, c.left, 0, colW),
                     stack(p.esChild, c.right, colW + COL_GAP, width - colW - COL_GAP))
    else
        p.esColumns = 1
        h = stack(p.esChild, c.cards, 0, width)
    end
    p.esChild:SetSize(width, math.max(1, h))
    return h
end

local function layout(p)
    local c = p.esC
    if not c.cards or not p.esSetup then return end
    local viewW, viewH = p:GetWidth() or 0, p:GetHeight() or 0
    if viewW < 50 or viewH < 50 then return end
    for _, card in ipairs(c.cards) do placeRows(card) end
    local h = arrange(p, viewW)
    local barOn = h > viewH
    if barOn then h = arrange(p, viewW - BAR_GUTTER) end
    p.esScroll:ClearAllPoints()
    p.esScroll:SetPoint("TOPLEFT", p, "TOPLEFT", 0, 0)
    p.esScroll:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", barOn and -BAR_GUTTER or 0, 0)
    p.esScroll:UpdateScrollChildRect()
    p.esContentH = h
    p.esMax = barOn and math.max(0, h - viewH) or 0
    p.esBarOn = barOn
    p.esBar:SetShown(barOn)
    -- The wheel is ours only while there is something to scroll, so a host
    -- that scrolls its own frame keeps its wheel otherwise.
    p:EnableMouseWheel(barOn)
    setScroll(p, p.esOffset)
end

---------------------------------------------------------------------------
-- Sync a panel with what is saved (no callbacks fire)
---------------------------------------------------------------------------

local function sync(p)
    if not Data.db then return end
    local c = p.esC
    local done = Data.db.setup.done and true or false
    p.esSetup = done
    p.esScroll:SetShown(done)
    p.esNote:SetShown(not done)
    if not done then
        p.esBar:Hide()
        p:EnableMouseWheel(false)
        return
    end
    if not c.cards then return end

    local owner = Data.Get("owners.ah") or "coffers"
    if owner == "daylight" and not daylightOn() then owner = nil end
    c.owner:SetValue(owner)
    local profOwner = Data.Get("owners.prof") or "coffers"
    if profOwner == "daylight" and not profDaylightOn() then profOwner = nil end
    c.profOwner:SetValue(profOwner)
    c.autoRead:SetChecked(Data.Get("craft.autoRead") ~= false)
    c.mailOwner:SetValue(Data.Get("owners.mail") == "blizzard" and "blizzard" or "coffers")
    local MT = ns.Mail and ns.Mail.Takeover
    local why = MT and type(MT.StepAsideReason) == "function" and MT.StepAsideReason() or nil
    c.mailNote:SetText(why or "")
    c.mailNoteRow.esOff = (why == nil)
    if why then
        -- Measured at the narrowest a card gets (OWNER_NEED), so it fits any wider one.
        local h = math.max(12, UI.FitTextHeight(c.mailNote, OWNER_NEED))
        c.mailNote:ClearAllPoints()
        c.mailNote:SetPoint("TOPLEFT", c.mailNoteRow, "TOPLEFT", 0, 0)
        c.mailNote:SetPoint("TOPRIGHT", c.mailNoteRow, "TOPRIGHT", 0, 0)
        c.mailNoteRow:SetHeight(h)
        c.mailNoteRow.esH = h
    end
    local cut = ns.Mail and type(ns.Mail.CutText) == "function" and ns.Mail.CutText() or nil
    c.mailCut:SetText(cut or "")
    c.undercut:SetChecked(Data.Get("alerts.undercut") and true or false)
    layout(p)
end

-- First show with data loaded: build the cards, then sync.
local function showPanel(p)
    if not Data.db then return end
    if not p.esC.cards then buildCards(p) end
    sync(p)
end

-- showPanel, not sync: a panel shown before our data loaded has no cards
-- yet, and this is where it catches up.
local function syncShown()
    for _, p in ipairs(panels) do
        if p:IsVisible() then showPanel(p) end
    end
end

local function layoutShown()
    for _, p in ipairs(panels) do
        if p:IsVisible() then layout(p) end
    end
end

---------------------------------------------------------------------------
-- The builder
---------------------------------------------------------------------------

-- Builds the settings panel into parent (a plain frame) and returns it. It
-- fills the parent. The same parent always gets the same panel.
function Options.BuildInto(parent)
    if ns.dead or type(parent) ~= "table" then return nil end
    local p = byParent[parent]
    if p then return p end
    p = CreateFrame("Frame", nil, parent)
    p:SetAllPoints(parent)
    p.esC = {}
    p.esSetup = false
    byParent[parent] = p
    panels[#panels + 1] = p

    buildScroll(p)
    p.esScroll:Hide()
    -- Before setup: one card that opens it.
    p.esNote = UI.Empty(p, "Finish setup first",
        "Choose your colour scheme, who runs the Auction House window and your market.",
        { buttonText = "Open setup", onButton = function()
            if ns.Welcome.Open then ns.Welcome.Open(1) end
        end })
    p.esNote:SetPoint("TOP", p, "TOP", 0, -60)
    p.esNote:Hide()

    UI.Script(p, "OnShow", function(self) showPanel(self) end, "settings show")
    UI.Script(p, "OnSizeChanged", function(self) layout(self) end, "settings size")
    -- Fail-safe: the panel goes away with the rest of us.
    ns.AddUndo("hide settings panel", function() p:Hide() end)
    -- A new frame is shown already, so OnShow will not fire if the parent is up.
    if p:IsVisible() then showPanel(p) end
    return p
end

ns.Listen("DataReady", syncShown, "settings data")
ns.Listen("SetupDone", syncShown, "settings setup")
ns.Listen("LookChanged", syncShown, "settings look")
ns.Listen("SettingsChanged", syncShown, "settings changed")
ns.Listen("MarketChanged", syncShown, "settings market")
ns.Listen("PlayerReady", syncShown, "settings player")
-- Font changes move every width: re-measure after the repaint.
ns.Listen("ThemeChanged", layoutShown, "settings theme")

---------------------------------------------------------------------------
-- Our window's Settings page (nav bottom slot, under Appearance)
---------------------------------------------------------------------------

ns.Window.RegisterPage("settings", {
    title = "Settings",
    order = 900,
    navBottom = true,
    noRemember = true,   -- the window reopens on the page before Settings
    build = function(pf)
        local head = CreateFrame("Frame", nil, pf)
        head:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, 0)
        head:SetPoint("TOPRIGHT", pf, "TOPRIGHT", 0, 0)
        head:SetHeight(30)
        local title = UI.Text(head, "title", "text", { text = "Settings" })
        title:SetPoint("LEFT", head, "LEFT", 0, 0)
        local sub = UI.Text(head, "small", "textDim", { text = "Changes apply as you make them" })
        sub:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 12, 1)
        local version = UI.Text(head, "small", "textDim", { text = "Version " .. tostring(ns.version) })
        version:SetPoint("RIGHT", head, "RIGHT", 0, 0)
        local host = CreateFrame("Frame", nil, pf)
        host:SetPoint("TOPLEFT", head, "BOTTOMLEFT", 0, -12)
        host:SetPoint("BOTTOMRIGHT", pf, "BOTTOMRIGHT", 0, 0)
        Options.BuildInto(host)
    end,
})

---------------------------------------------------------------------------
-- The game's Options > AddOns entry: a short card that opens our page
---------------------------------------------------------------------------

-- Closes the game's Settings window the way its own buttons do
-- (SettingsPanelMixin:Close(skipTransition), Blizzard_SettingsPanel.lua:256;
-- used so by AdvancedOptions.lua:45). With unapplied game settings it shows
-- the game's own "discard changes?" question instead. Skipped in combat.
-- UNVERIFIED (T14): closing it from our button causes no taint message.
local function closeGameSettings()
    if InCombatLockdown() then return false end
    local panel = SettingsPanel
    if not (panel and type(panel.IsShown) == "function" and panel:IsShown()
            and type(panel.Close) == "function") then
        return false
    end
    local ok, err = pcall(panel.Close, panel, true)
    if not ok then ns.Print("could not close the game's Settings window (%s).", tostring(err)) end
    -- With unapplied game settings Close only asks "discard changes?" and
    -- leaves the window open: report closed only if it really is.
    return ok and not panel:IsShown()
end

local function openFromGameSettings()
    local closed = closeGameSettings()
    ns.OpenSettings()
    if not closed and SettingsPanel and SettingsPanel:IsShown() then
        ns.Print("your settings are open in the EmberSoul Coffers window, behind this one.")
    end
end

local function buildEntryCard()
    if canvas.esCard then return end
    local card = UI.Panel(canvas, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", canvas, "TOPLEFT", 16, -16)
    card:SetSize(460, 158)
    canvas.esCard = card
    local emblem = card:CreateTexture(nil, "ARTWORK")
    emblem:SetSize(40, 40)
    emblem:SetPoint("TOPLEFT", card, "TOPLEFT", PAD_X, -PAD_X)
    Theme.Register(emblem, function(self) Theme.SetEmblem(self) end)
    local title = UI.Text(card, "title", "text", { text = ns.TITLE })
    title:SetPoint("TOPLEFT", emblem, "TOPRIGHT", 12, -1)
    local version = UI.Text(card, "small", "textDim", { text = "Version " .. tostring(ns.version) })
    version:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
    local body = UI.Text(card, "body", "text2", { wrap = true,
        text = "Your settings are in the EmberSoul Coffers window." })
    body:SetPoint("TOPLEFT", emblem, "BOTTOMLEFT", 0, -14)
    body:SetPoint("RIGHT", card, "RIGHT", -PAD_X, 0)
    local button = UI.Button(card, "Open settings", openFromGameSettings, { kind = "primary" })
    button:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD_X, PAD_X)
    ns.AddUndo("hide options entry", function() card:Hide() end)
end

local function registerEntry()
    if category then return true end
    if Options.hideBlizzard then return false end
    if not (Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory) then
        return false
    end
    canvas = CreateFrame("Frame")
    canvas:Hide()
    UI.Script(canvas, "OnShow", function() buildEntryCard() end, "options entry show")
    category = Settings.RegisterCanvasLayoutCategory(canvas, ns.TITLE)
    Settings.RegisterAddOnCategory(category)
    return true
end

-- Whether the entry has been added (it cannot be taken out before /reload).
function Options.BlizzardEntryAdded()
    return category ~= nil
end

-- API Settings.HideBlizzardEntry. Returns true if the choice applies now.
function Options.SetBlizzardEntryHidden(hide)
    Options.hideBlizzard = hide and true or false
    if category then return not hide end
    if not hide and playerReady then registerEntry() end
    return true
end

ns.Listen("PlayerReady", function()
    playerReady = true
    registerEntry()
end, "settings register")

---------------------------------------------------------------------------
-- Probe
---------------------------------------------------------------------------

ns.Probe.Register("options", function(add)
    add("Settings API: %s, Options entry added: %s, id: %s, hidden by an addon: %s (T14)",
        tostring(Settings ~= nil and Settings.RegisterCanvasLayoutCategory ~= nil),
        tostring(category ~= nil), tostring(category and category:GetID()), tostring(Options.hideBlizzard == true))
    add("game Settings close: %s; in combat now: %s (in combat the game's window stays open)",
        tostring(SettingsPanel ~= nil and type(SettingsPanel.Close) == "function"), tostring(InCombatLockdown()))
    add("settings opener from another addon: %s", tostring(Options.opener ~= nil))
    local shown, cols = 0, {}
    for _, p in ipairs(panels) do
        if p:IsVisible() then shown = shown + 1 end
        cols[#cols + 1] = tostring(p.esColumns or "-") .. (p.esBarOn and "+scroll" or "")
    end
    add("settings panels built: %d (shown %d), columns: %s", #panels, shown,
        #cols > 0 and table.concat(cols, ", ") or "none")
    add("cards from other modules: Selling %s, Tooltip lines %s, Appearance %s",
        tostring(type(ns.AH.Rules) == "table" and type(ns.AH.Rules.BuildSettingsCard) == "function"),
        tostring(type(ns.Tooltip.BuildSettingsCard) == "function"),
        tostring(type(ns.Look.BuildSettingsCard) == "function"))
    add("mailbox window saved: %s, chosen: %s", tostring(Data.Get("owners.mail")),
        tostring(Data.Get("owners.mailChosen")))
    add("profession window saved: %s, DaylightUI's on (Craft takeover says): %s",
        tostring(Data.Get("owners.prof")), tostring(profDaylightOn()))
    local look = Data.Look()
    add("fonts saved in look %s: headings %s, text %s (game font = %s)",
        tostring(Data.LookName()), tostring(look.fontHead), tostring(look.fontBody), tostring(Theme.GameFont()))
end)
