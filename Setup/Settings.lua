-- EmberSoul Coffers: the settings panel (GPL-3.0, see Core.lua).
--
-- One builder, Options.BuildInto(parent), puts the whole panel into any
-- plain frame: our window's Settings page (registered below, in the nav's
-- bottom slot), or a UI addon's own frame (EmberSoulCoffersAPI.Settings).
-- A panel is rounded cards:
--   Auction House window, Profession window, Tooltip lines, Alerts,
--   Colour scheme (and who uses it), Fonts, Window (scale, motion, corners).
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
local LABEL_W = 110             -- the label column of a labelled row
local OWNER_NEED = 320          -- the width the AH-owner choices want
local WHEEL_STEP = 48           -- pixels per mouse-wheel notch
local BAR_W, BAR_GUTTER = 4, 14 -- scroll track width; room kept for it

local panels = {}     -- every built panel, in build order
local byParent = {}   -- parent frame -> panel
local canvas          -- the frame the game's Settings window shows for us
local category        -- returned by Settings.RegisterCanvasLayoutCategory
local playerReady = false

-- Font choice: saved in the look as fontHead / fontBody, "brand" (Cinzel /
-- Inter) or "game" (the game's font). Theme reads it when it builds the
-- tokens; a UI addon's API override still wins over it.

local TOOLTIP_LINES = {
    { key = "usual", label = "Usual price", tip = "The middle of the daily lowest prices over the last 14 days." },
    { key = "lowest", label = "Lowest now", tip = "The lowest price seen in your last search or scan." },
    { key = "perDay", label = "~Sells per day", tip = "An estimate. Hidden when there is too little data." },
    { key = "usedIn", label = "Used in recipes", tip = "How many of your saved recipes use it." },
    { key = "own", label = "You own", tip = "How many you have in bags, bank and on your other characters." },
    { key = "age", label = "Scan age", tip = "How long ago the price was seen." },
}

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

-- "char" when this character has its own look, else "all".
local function lookScope()
    return (Data.LookName() ~= "Default") and "char" or "all"
end

local function saveLook(fields)
    if not Data.SaveLook(fields, lookScope()) then Data.SaveLook(fields, "all") end
end

local function myName()
    local me = Data.Me and Data.Me()
    return (type(me) == "table" and me.name) or nil
end

local function scopeItems(name)
    return {
        { value = "all", label = "All my characters" },
        { value = "char", label = "Just " .. (name or "this character") },
    }
end

-- Opens the game's colour picker for look stop "a" or "b" (custom scheme).
-- ColorPickerFrame:SetupColorPickerAndShow(info) is V-src
-- (Blizzard_ColorPickerFrame/Mainline/ColorPickerFrame.lua:156).
local function openPicker(which)
    local picker = ColorPickerFrame
    if not (picker and picker.SetupColorPickerAndShow and picker.GetColorRGB) then
        ns.Print("the game's colour picker is not available.")
        return
    end
    local cur = Data.Look()[which]
    local r, g, b = 1, 1, 1
    if type(cur) == "table" then r, g, b = cur[1] or 1, cur[2] or 1, cur[3] or 1 end
    -- The picker calls swatchFunc on every drag step: save once it settles.
    local function save(nr, ng, nb)
        ns.Debounce("settings colour", 0.15, function()
            saveLook({ [which] = { nr, ng, nb } })
        end, "settings colour")
    end
    picker:SetupColorPickerAndShow({
        r = r, g = g, b = b,
        hasOpacity = false,
        swatchFunc = ns.Guard(function()
            local nr, ng, nb = picker:GetColorRGB()
            if type(nr) == "number" then save(nr, ng, nb) end
        end, "settings colour"),
        cancelFunc = ns.Guard(function() save(r, g, b) end, "settings colour"),
    })
end

-- A small colour swatch button for a custom stop.
local function swatchButton(parent, which, title)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(40, 22)
    b:RegisterForClicks("AnyUp")
    UI.Backdrop(b, "control")
    -- The colour itself: a rounded fill 3 units inside the frame.
    b.esFill = UI.RoundRect(b, { role = "small", inset = 3, layer = "ARTWORK" })
    local function paint(self)
        UI.PaintBackdrop(self, "sunk", nil, self.esHover and "border2" or "border", nil)
        local stop = Data.ready and Data.Look()[which]
        if type(stop) == "table" and type(stop[1]) == "number" then
            self.esFill:Paint({ r = stop[1], g = stop[2] or 0, b = stop[3] or 0, a = 1 })
        else
            self.esFill:Paint(which == "a" and "ember" or "soul")
        end
    end
    b.esPaint = paint
    Theme.Register(b, paint)
    UI.Script(b, "OnEnter", function(self) self.esHover = true; paint(self) end, "swatch enter")
    UI.Script(b, "OnLeave", function(self) self.esHover = false; paint(self) end, "swatch leave")
    UI.Script(b, "OnClick", function() openPicker(which) end, "swatch click")
    UI.AttachTooltip(b, title, "Click to pick a colour.")
    return b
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

-- A row with a label in the left column; make(row) returns the control,
-- which sits at LABEL_W. extra(row, control) -> width of anything after it.
local function addLabelled(card, text, make, extra)
    local r = addRow(card, 28)
    local l = UI.Text(r, "small", "text2", { text = text })
    l:SetPoint("LEFT", r, "LEFT", 0, 0)
    l:SetPoint("RIGHT", r, "LEFT", LABEL_W - 8, 0)
    local ctl = make(r)
    ctl:SetPoint("LEFT", r, "LEFT", LABEL_W, 0)
    r.esNeed = function()
        return LABEL_W + ctl:GetWidth() + (extra and extra(r, ctl) or 0)
    end
    return r, ctl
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

local function buildTooltipCard(parent, c)
    local card = newCard(parent, "Tooltip lines")
    c.tips = {}
    local r, first
    for i, line in ipairs(TOOLTIP_LINES) do
        local left = (i % 2 == 1)
        if left then r = addRow(card, 22, 6) end
        local check = UI.Check(r, line.label, function(_, checked)
            Data.Set("tooltip." .. line.key, checked and true or false)
        end, { tooltip = line.label, tooltipBody = line.tip })
        if left then
            check:SetPoint("LEFT", r, "LEFT", 0, 0)
            first = check
            local a = check
            r.esNeed = function() return a:GetWidth() end
        else
            check:SetPoint("LEFT", r, "CENTER", 0, 0)
            local a, b = first, check
            r.esNeed = function() return math.max(a:GetWidth(), b:GetWidth()) * 2 + 24 end
        end
        c.tips[line.key] = check
    end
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

local function buildSchemeCard(parent, c)
    local card = newCard(parent, "Colour scheme")
    local r = addRow(card, 28)
    c.scheme = UI.Segmented(r, {
        { value = "embersoul", label = "EmberSoul" },
        { value = "class", label = "My class colour" },
        { value = "custom", label = "Make my own" },
    }, function(value) saveLook({ scheme = value }) end)
    c.scheme:SetPoint("LEFT", r, "LEFT", 0, 0)
    r.esNeed = function() return c.scheme:GetWidth() end

    -- Shown for the class scheme only.
    c.buttonsRow = addLabelled(card, "Buttons", function(row)
        c.buttons = UI.Segmented(row, {
            { value = "ember", label = "Ember" },
            { value = "class", label = "Class colour" },
        }, function(value) saveLook({ buttons = value }) end)
        return c.buttons
    end)

    -- Shown for the custom scheme only.
    c.coloursRow = addLabelled(card, "Colours", function(row)
        c.swatchA = swatchButton(row, "a", "Colour 1")
        return c.swatchA
    end, function() return 8 + 40 end)
    c.swatchB = swatchButton(c.coloursRow, "b", "Colour 2")
    c.swatchB:SetPoint("LEFT", c.swatchA, "RIGHT", 8, 0)

    c.scopeName = myName()
    addLabelled(card, "Use it on", function(row)
        c.scope = UI.Segmented(row, scopeItems(c.scopeName), function(value)
            -- The look on screen moves with the choice: "all" makes it every
            -- character's look; "char" gives this character its own copy.
            if not Data.SaveLook(Data.CopyTable(Data.Look()), value) then
                ns.Print("this character's own look can't be saved yet.")
                c.scope:SetValue(lookScope())
            end
        end)
        return c.scope
    end)
    return card
end

local function buildFontsCard(parent, c)
    local card = newCard(parent, "Fonts")
    addLabelled(card, "Headings", function(row)
        c.fontHead = UI.Segmented(row, {
            { value = "brand", label = "Cinzel" },
            { value = "game", label = "Game font" },
        }, function(value) saveLook({ fontHead = value }) end)
        return c.fontHead
    end)
    addLabelled(card, "Text", function(row)
        c.fontBody = UI.Segmented(row, {
            { value = "brand", label = "Inter" },
            { value = "game", label = "Game font" },
        }, function(value) saveLook({ fontBody = value }) end)
        return c.fontBody
    end)
    addLabelled(card, "Size", function(row)
        c.fontSize = UI.Stepper(row, { min = 10, max = 18, step = 1, value = 13,
            onChange = function(v) saveLook({ fontSize = v }) end })
        return c.fontSize
    end)
    return card
end

local function buildWindowCard(parent, c)
    local card = newCard(parent, "Window")
    local pct
    addLabelled(card, "Scale", function(row)
        c.scale = UI.Stepper(row, { min = 80, max = 130, step = 5, value = 100,
            onChange = function(v) saveLook({ scale = v / 100 }) end })
        pct = UI.Text(row, "small", "textDim", { text = "%" })
        pct:SetPoint("LEFT", c.scale, "RIGHT", 6, 0)
        return c.scale
    end, function() return 6 + pct:GetUnboundedStringWidth() end)
    addLabelled(card, "Motion", function(row)
        c.motion = UI.Segmented(row, {
            { value = "off", label = "Off" },
            { value = "subtle", label = "Subtle" },
            { value = "full", label = "Full" },
        }, function(value) saveLook({ motion = value }) end)
        return c.motion
    end)
    -- Corner rounding of every panel, card and button (look.corner).
    addLabelled(card, "Corners", function(row)
        c.corner = UI.Segmented(row, {
            { value = "sharp", label = "Sharp" },
            { value = "soft", label = "Soft" },
            { value = "round", label = "Round" },
        }, function(value) saveLook({ corner = value }) end)
        return c.corner
    end)
    return card
end

local function buildCards(p)
    local c = p.esC
    local child = p.esChild
    local owner = buildOwnerCard(child, c)
    local prof = buildProfOwnerCard(child, c)
    local tips = buildTooltipCard(child, c)
    local alerts = buildAlertsCard(child, c)
    local scheme = buildSchemeCard(child, c)
    local fonts = buildFontsCard(child, c)
    local window = buildWindowCard(child, c)
    -- AH/Rules.lua builds the Selling card (default and item-type rules)
    -- and keeps it in sync itself.
    local rules = ns.AH and ns.AH.Rules
    local selling = rules and rules.BuildSettingsCard and rules.BuildSettingsCard(child)
    c.left = { owner, prof, tips, alerts }
    c.right = { scheme, fonts, window }
    c.cards = { owner, prof, tips, alerts, scheme, fonts, window }
    if selling then
        table.insert(c.left, 3, selling)
        table.insert(c.cards, 3, selling)
    end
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
    for key, check in pairs(c.tips) do
        check:SetChecked(Data.Get("tooltip." .. key) and true or false)
    end
    c.undercut:SetChecked(Data.Get("alerts.undercut") and true or false)

    local look = Data.Look()
    c.scheme:SetValue(look.scheme)
    c.buttons:SetValue(look.buttons)
    local name = myName()
    if name ~= c.scopeName then
        c.scopeName = name
        c.scope:SetItems(scopeItems(name))
    end
    c.scope:SetValue(lookScope())
    c.buttonsRow.esOff = (look.scheme ~= "class")
    c.coloursRow.esOff = (look.scheme ~= "custom")
    c.swatchA.esPaint(c.swatchA)
    c.swatchB.esPaint(c.swatchB)

    c.fontHead:SetValue(look.fontHead == "game" and "game" or "brand")
    c.fontBody:SetValue(look.fontBody == "game" and "game" or "brand")
    c.fontSize:SetValue(tonumber(look.fontSize) or 13)
    c.scale:SetValue(math.floor((tonumber(look.scale) or 1) * 100 + 0.5))
    c.motion:SetValue(look.motion or "full")
    local corner = look.corner
    if corner ~= "sharp" and corner ~= "round" then corner = "soft" end
    c.corner:SetValue(corner)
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
-- Our window's Settings page (nav bottom slot, where Appearance will join it)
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
    add("colour picker: %s", tostring(ColorPickerFrame ~= nil and ColorPickerFrame.SetupColorPickerAndShow ~= nil))
    add("profession window saved: %s, DaylightUI's on (Craft takeover says): %s",
        tostring(Data.Get("owners.prof")), tostring(profDaylightOn()))
    local look = Data.Look()
    add("fonts saved in look %s: headings %s, text %s (game font = %s)",
        tostring(Data.LookName()), tostring(look.fontHead), tostring(look.fontBody), tostring(Theme.GameFont()))
end)
