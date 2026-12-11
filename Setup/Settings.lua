-- EmberSoul Coffers: our page in the game's Settings window (GPL-3.0, see Core.lua).
--
-- A canvas category (Settings.RegisterCanvasLayoutCategory + RegisterAddOnCategory,
-- Blizzard_Settings.lua:134-168), drawn with our own widgets:
--   left:  who runs the Auction House window, tooltip lines, alerts;
--   right: colour scheme, fonts, window scale, motion and corners.
-- Changes apply at once. Before setup is done the page only offers to open
-- setup. In combat ns.Options.Open opens our window instead (T14).

local ADDON, ns = ...
local Options = ns.Options
local Data, Theme, UI = ns.Data, ns.Theme, ns.UI

local canvas     -- the frame the Settings window shows
local category   -- returned by Settings.RegisterCanvasLayoutCategory
local built = false
local c = {}     -- controls, filled by build()

-- Font choice: saved in the look as fontHead / fontBody, "brand" (Cinzel /
-- Inter) or "game" (the game's font). Theme reads it when it builds the
-- tokens; a UI addon's API override still wins over it.

local TOOLTIP_LINES = {
    { key = "usual", label = "Usual price", tip = "The middle of the daily lowest prices over the last 14 days." },
    { key = "lowest", label = "Lowest now", tip = "The lowest price seen in your last search or scan." },
    { key = "perDay", label = "~Sells per day", tip = "An estimate. Hidden when there is too little data." },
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

-- "char" when this character has its own look, else "all".
local function lookScope()
    return (Data.LookName() ~= "Default") and "char" or "all"
end

local function saveLook(fields)
    if not Data.SaveLook(fields, lookScope()) then Data.SaveLook(fields, "all") end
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

-- A row frame under prev (or at the top of parent), full width.
local function row(parent, prev, height, gap)
    local f = CreateFrame("Frame", nil, parent)
    if prev then
        f:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, -(gap or 6))
    else
        f:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    end
    f:SetPoint("RIGHT", parent, "RIGHT")
    f:SetHeight(height)
    return f
end

-- A section label row.
local function section(parent, prev, text)
    local f = row(parent, prev, 14, prev and 20 or 0)
    local l = UI.Label(f, text)
    l:SetPoint("LEFT")
    return f
end

-- A row with a label on the left and a control placed by the caller at x = 84.
local function labelledRow(parent, prev, text)
    local f = row(parent, prev, 28, 6)
    local l = UI.Text(f, "small", "textDim", { text = text })
    l:SetPoint("LEFT", f, "LEFT", 2, 0)
    return f
end

---------------------------------------------------------------------------
-- Build (once, the first time our page shows)
---------------------------------------------------------------------------

local function buildLeft(col)
    -- Who runs the Auction House window.
    local s1 = section(col, nil, "Auction House window")
    local daylight = daylightOn()
    c.owner = UI.OptionGroup(col, {
        { value = "coffers", title = "EmberSoul Coffers", desc = "Replaces the game's window." },
        { value = "daylight", title = "DaylightUI",
          desc = daylight and "Keep its window. EmberSoul Coffers still scans and tracks your gold."
              or "Turn on DaylightUI's Auction House module to choose this.",
          disabled = not daylight },
        { value = "blizzard", title = "The game's own window", desc = "Blizzard's window, with our prices added." },
    }, function(value)
        -- Takeover hears SettingsChanged and announces the effective owner.
        Data.Set("owners.ah", value)
    end, { height = 48, gap = 6 })
    c.owner:SetPoint("TOPLEFT", s1, "BOTTOMLEFT", 0, -8)
    c.owner:SetPoint("RIGHT", col, "RIGHT")

    -- Tooltip lines, two columns.
    local s2 = section(col, c.owner, "Tooltip lines")
    c.tips = {}
    local prevRow
    for i, line in ipairs(TOOLTIP_LINES) do
        local half = (i % 2 == 1)
        if half then prevRow = row(col, prevRow or s2, 22, prevRow and 4 or 8) end
        local check = UI.Check(prevRow, line.label, function(_, checked)
            Data.Set("tooltip." .. line.key, checked and true or false)
        end, { tooltip = line.label, tooltipBody = line.tip })
        if half then
            check:SetPoint("LEFT", prevRow, "LEFT", 0, 0)
        else
            check:SetPoint("LEFT", prevRow, "CENTER", 0, 0)
        end
        c.tips[line.key] = check
    end

    -- Alerts.
    local s3 = section(col, prevRow, "Alerts")
    local alertRow = row(col, s3, 22, 8)
    c.undercut = UI.Check(alertRow, "Tell me in chat when I'm undercut", function(_, checked)
        Data.Set("alerts.undercut", checked and true or false)
    end, { tooltip = "Undercut alert",
           tooltipBody = "While you are at the auction house, one chat line when someone lists below you." })
    c.undercut:SetPoint("LEFT", alertRow, "LEFT", 0, 0)
end

local function buildRight(col)
    -- Colour scheme.
    local s1 = section(col, nil, "Colour scheme")
    local schemeRow = row(col, s1, 28, 8)
    c.scheme = UI.Segmented(schemeRow, {
        { value = "embersoul", label = "EmberSoul" },
        { value = "class", label = "My class colour" },
        { value = "custom", label = "Make my own" },
    }, function(value) saveLook({ scheme = value }) end)
    c.scheme:SetPoint("LEFT", schemeRow, "LEFT", 0, 0)

    -- One slot that shows the buttons switch (class) or the two colours (custom).
    c.slot = row(col, schemeRow, 28, 6)
    c.buttonsLabel = UI.Text(c.slot, "small", "textDim", { text = "Buttons" })
    c.buttonsLabel:SetPoint("LEFT", c.slot, "LEFT", 2, 0)
    c.buttons = UI.Segmented(c.slot, {
        { value = "ember", label = "Ember" },
        { value = "class", label = "Class colour" },
    }, function(value) saveLook({ buttons = value }) end)
    c.buttons:SetPoint("LEFT", c.slot, "LEFT", 84, 0)
    c.coloursLabel = UI.Text(c.slot, "small", "textDim", { text = "Colours" })
    c.coloursLabel:SetPoint("LEFT", c.slot, "LEFT", 2, 0)
    c.swatchA = swatchButton(c.slot, "a", "Colour 1")
    c.swatchA:SetPoint("LEFT", c.slot, "LEFT", 84, 0)
    c.swatchB = swatchButton(c.slot, "b", "Colour 2")
    c.swatchB:SetPoint("LEFT", c.swatchA, "RIGHT", 8, 0)

    local scopeRow = labelledRow(col, c.slot, "Use it on")
    c.scope = UI.Segmented(scopeRow, {
        { value = "all", label = "All my characters" },
        { value = "char", label = "Just " .. (Data.Me().name or "this character") },
    }, function(value)
        -- The look on screen moves with the choice: "all" makes it every
        -- character's look; "char" gives this character its own copy.
        if not Data.SaveLook(Data.CopyTable(Data.Look()), value) then
            ns.Print("this character's own look can't be saved yet.")
            c.scope:SetValue(lookScope())
        end
    end)
    c.scope:SetPoint("LEFT", scopeRow, "LEFT", 84, 0)

    -- Fonts.
    local s2 = section(col, scopeRow, "Fonts")
    local headRow = labelledRow(col, s2, "Headings")
    c.fontHead = UI.Segmented(headRow, {
        { value = "brand", label = "Cinzel" },
        { value = "game", label = "Game font" },
    }, function(value)
        saveLook({ fontHead = value })
    end)
    c.fontHead:SetPoint("LEFT", headRow, "LEFT", 84, 0)

    local bodyRow = labelledRow(col, headRow, "Text")
    c.fontBody = UI.Segmented(bodyRow, {
        { value = "brand", label = "Inter" },
        { value = "game", label = "Game font" },
    }, function(value)
        saveLook({ fontBody = value })
    end)
    c.fontBody:SetPoint("LEFT", bodyRow, "LEFT", 84, 0)

    local sizeRow = labelledRow(col, bodyRow, "Size")
    c.fontSize = UI.Stepper(sizeRow, { min = 10, max = 18, step = 1, value = 13,
        onChange = function(v) saveLook({ fontSize = v }) end })
    c.fontSize:SetPoint("LEFT", sizeRow, "LEFT", 84, 0)

    -- Window.
    local s3 = section(col, sizeRow, "Window")
    local scaleRow = labelledRow(col, s3, "Scale")
    c.scale = UI.Stepper(scaleRow, { min = 80, max = 130, step = 5, value = 100,
        onChange = function(v) saveLook({ scale = v / 100 }) end })
    c.scale:SetPoint("LEFT", scaleRow, "LEFT", 84, 0)
    local pct = UI.Text(scaleRow, "small", "textDim", { text = "%" })
    pct:SetPoint("LEFT", c.scale, "RIGHT", 6, 0)

    local motionRow = labelledRow(col, scaleRow, "Motion")
    c.motion = UI.Segmented(motionRow, {
        { value = "off", label = "Off" },
        { value = "subtle", label = "Subtle" },
        { value = "full", label = "Full" },
    }, function(value) saveLook({ motion = value }) end)
    c.motion:SetPoint("LEFT", motionRow, "LEFT", 84, 0)

    -- Corner rounding of every panel, card and button (look.corner).
    local cornerRow = labelledRow(col, motionRow, "Corners")
    c.corner = UI.Segmented(cornerRow, {
        { value = "sharp", label = "Sharp" },
        { value = "soft", label = "Soft" },
        { value = "round", label = "Round" },
    }, function(value) saveLook({ corner = value }) end)
    c.corner:SetPoint("LEFT", cornerRow, "LEFT", 84, 0)
end

local function build()
    if built then return end
    built = true

    -- Header: emblem, title, version.
    local emblem = canvas:CreateTexture(nil, "ARTWORK")
    emblem:SetSize(32, 32)
    emblem:SetPoint("TOPLEFT", canvas, "TOPLEFT", 16, -14)
    Theme.Register(emblem, function(self) Theme.SetEmblem(self) end)
    local title = UI.Text(canvas, "title", "text", { text = ns.TITLE })
    title:SetPoint("LEFT", emblem, "RIGHT", 10, 0)
    local version = UI.Text(canvas, "small", "textDim", { text = "Version " .. tostring(ns.version) })
    version:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 10, 1)

    -- Settings (shown once setup is done).
    local content = CreateFrame("Frame", nil, canvas)
    content:SetPoint("TOPLEFT", canvas, "TOPLEFT", 16, -62)
    content:SetPoint("BOTTOMRIGHT", canvas, "BOTTOMRIGHT", -16, 16)
    c.content = content

    local left = CreateFrame("Frame", nil, content)
    left:SetPoint("TOPLEFT", content, "TOPLEFT")
    left:SetPoint("BOTTOMRIGHT", content, "BOTTOM", -14, 0)
    local right = CreateFrame("Frame", nil, content)
    right:SetPoint("TOPLEFT", content, "TOP", 14, 0)
    right:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT")
    buildLeft(left)
    buildRight(right)

    -- Before setup: one card that opens it.
    c.setupNote = UI.Empty(canvas, "Finish setup first",
        "Choose your colour scheme, who runs the Auction House window and your market.",
        { buttonText = "Open setup", onButton = function()
            if ns.Welcome.Open then ns.Welcome.Open(1) end
        end })
    c.setupNote:SetPoint("TOP", canvas, "TOP", 0, -110)
end

---------------------------------------------------------------------------
-- Sync the controls with what is saved (no callbacks fire)
---------------------------------------------------------------------------

local function sync()
    if not built or not Data.db then return end
    local done = Data.db.setup.done and true or false
    c.content:SetShown(done)
    c.setupNote:SetShown(not done)
    if not done then return end

    local owner = Data.Get("owners.ah") or "coffers"
    if owner == "daylight" and not daylightOn() then owner = nil end
    c.owner:SetValue(owner)
    for key, check in pairs(c.tips) do
        check:SetChecked(Data.Get("tooltip." .. key) and true or false)
    end
    c.undercut:SetChecked(Data.Get("alerts.undercut") and true or false)

    local look = Data.Look()
    c.scheme:SetValue(look.scheme)
    c.buttons:SetValue(look.buttons)
    c.scope:SetValue(lookScope())
    local isClass, isCustom = look.scheme == "class", look.scheme == "custom"
    c.buttonsLabel:SetShown(isClass)
    c.buttons:SetShown(isClass)
    c.coloursLabel:SetShown(isCustom)
    c.swatchA:SetShown(isCustom)
    c.swatchB:SetShown(isCustom)
    c.slot:SetHeight((isClass or isCustom) and 28 or 1)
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
end

local function syncIfShown()
    if canvas and canvas:IsShown() then sync() end
end

---------------------------------------------------------------------------
-- Registration and opening
---------------------------------------------------------------------------

local function register()
    if category then return true end
    if not (Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory) then
        return false
    end
    canvas = CreateFrame("Frame")
    canvas:Hide()
    UI.Script(canvas, "OnShow", function()
        build()
        sync()
    end, "settings show")
    -- Optional callback the Settings window calls when it is shown
    -- (Blizzard_ImplementationReadme.lua:40, SettingsPanel.lua:8).
    canvas.OnRefresh = ns.Guard(function()
        if canvas:IsShown() then
            build()
            sync()
        end
    end, "settings refresh")
    category = Settings.RegisterCanvasLayoutCategory(canvas, ns.TITLE)
    Settings.RegisterAddOnCategory(category)
    return true
end

-- Opens our page in the game's Settings window. In combat (T14, unverified
-- for Settings.OpenToCategory) our own window opens instead.
function Options.Open()
    if ns.dead then return ns.DeadNotice() end
    if InCombatLockdown() then
        ns.Print("Settings can't open in combat, so here is the window instead.")
        return ns.OpenPage()
    end
    if not register() or not category then
        ns.Print("the game's Settings window is not available.")
        return ns.OpenPage()
    end
    local ok, err = pcall(Settings.OpenToCategory, category:GetID())
    if not ok then
        ns.Print("could not open Settings (%s). Here is the window instead.", tostring(err))
        ns.OpenPage()
    end
end

ns.Listen("PlayerReady", function() register() end, "settings register")
ns.Listen("SetupDone", syncIfShown, "settings setup")
ns.Listen("LookChanged", syncIfShown, "settings look")
ns.Listen("SettingsChanged", syncIfShown, "settings changed")
ns.Listen("MarketChanged", syncIfShown, "settings market")

---------------------------------------------------------------------------
-- Probe
---------------------------------------------------------------------------

ns.Probe.Register("options", function(add)
    add("Settings API: %s, category registered: %s, id: %s (T14)",
        tostring(Settings ~= nil and Settings.RegisterCanvasLayoutCategory ~= nil),
        tostring(category ~= nil), tostring(category and category:GetID()))
    add("in combat now: %s (in combat, Open shows our window instead)", tostring(InCombatLockdown()))
    add("colour picker: %s", tostring(ColorPickerFrame ~= nil and ColorPickerFrame.SetupColorPickerAndShow ~= nil))
    local look = Data.Look()
    add("fonts saved in look %s: headings %s, text %s (game font = %s)",
        tostring(Data.LookName()), tostring(look.fontHead), tostring(look.fontBody), tostring(Theme.GameFont()))
end)
