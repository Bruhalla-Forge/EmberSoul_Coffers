-- EmberSoul Coffers: the Appearance page (GPL-3.0, see Core.lua).
--
-- Every look control in one place, beside a live preview:
--   Colours  scheme (EmberSoul / My class colour / Make my own), buttons
--            (Ember / class colour or colour 1), the two custom colours
--            (the game's colour picker), gradient direction and strength,
--   Window   opacity, corners, scale, motion (Off / Subtle / Full) + Replay,
--   Fonts    headings (Cinzel / game font), text (Inter / game font), size,
--   Profile  "Use it on" all characters or just this one, copy another
--            character's look, reset to the EmberSoul look (press twice),
--   Share    the look as one line of text (Look/Share.lua), or paste one:
--            it is previewed on screen (Theme.SetPreview) until Apply saves
--            it or Cancel drops it. Leaving the page always drops a preview.
-- Every change saves at once through Data.SaveLook, which fires LookChanged;
-- Theme rebuilds the tokens and everything repaints, the preview included.
-- The controls scroll on the left (one or two columns by width); the
-- preview stays on the right and leaves out its last samples when the page
-- is too short for them.
--
-- Also here: Look.Open(), the slash command "look", the Settings card
-- (Look.BuildSettingsCard) and the "look" probe section.

local ADDON, ns = ...
ns.Look = ns.Look or {}
local Look = ns.Look
local Data, Theme, UI = ns.Data, ns.Theme, ns.UI

local PAD_X, PAD_Y = 16, 14     -- inside a card
local TITLE_GAP = 12            -- card heading to its first row
local ROW_GAP = 8               -- between rows in a card
local CARD_GAP = 12             -- between stacked cards
local COL_GAP = 14              -- between two columns of cards
local LABEL_MIN = 90            -- the label column is at least this wide
local HEAD_H = 30               -- the page heading
local BODY_TOP = 12             -- heading to the cards
local PREVIEW_MIN, PREVIEW_MAX = 240, 300
local PREVIEW_GAP = 16          -- controls to preview
local BAR_W, BAR_GUTTER = 4, 14 -- scroll track width; room kept for it
local WHEEL_STEP = 48           -- pixels per mouse-wheel notch
local RESET_ARMED = 4           -- seconds the Reset button waits for its second press
local SAMPLE_TITLE_H = 30       -- the sample window's title bar
local SAMPLE_PAD = 8            -- sample window body inset
local ITEM_GAP = 7              -- between preview samples
local SAMPLE_ROW_H = 24
local MIDDOT = " \194\183 "

-- Fallback ranges, used only if Look/Share.lua did not load.
local FALLBACK_LIMITS = {
    strength = { min = 0, max = 100, step = 10 },
    opacity = { min = 50, max = 100, step = 5 },
    fontSize = { min = 10, max = 18, step = 1 },
    scale = { min = 80, max = 130, step = 5 },
}

local page       -- the page's own table once built: frame, head, left, preview, cards
local c = {}     -- the controls
local mode       -- nil, "share" or "import": which Share area is open
local importFields   -- decoded look fields on screen as a preview, or nil
local resetTimer     -- the armed Reset button's time-out
local lastScopeName  -- the name the "Just <name>" segment shows

local function T() return Theme.tokens end

local function lim(key)
    local L = Look.LIMITS
    return (L and L[key]) or FALLBACK_LIMITS[key]
end

local function clampLook(key, v)
    local l = lim(key)
    v = math.floor((tonumber(v) or l.min) + 0.5)
    if Look.ClampStep then return Look.ClampStep(v, l) end
    return math.max(l.min, math.min(l.max, v))
end

local function myName()
    local me = Data.Me and Data.Me()
    return (type(me) == "table" and me.name) or nil
end

-- "char" when this character has its own look, else "all".
local function lookScope()
    return (Data.LookName() ~= "Default") and "char" or "all"
end

-- Look profiles: Data.LookNames() (Data.lua). Until it exists, the same
-- list is read from the saved looks (read-only).
local function profiles()
    if type(Data.LookNames) == "function" then
        local list = Data.LookNames()
        if type(list) == "table" then return list end
    end
    local inUse = Data.LookName()
    local list = { { name = "Default", label = "All characters", isDefault = true, mine = (inUse == "Default") } }
    local db = Data.db
    if db and type(db.looks) == "table" then
        local others = {}
        for name in pairs(db.looks) do
            if type(name) == "string" and name ~= "Default" then
                others[#others + 1] = { name = name, label = name:match("^([^%-]+)") or name, mine = (inUse == name) }
            end
        end
        table.sort(others, function(a, b) return a.label < b.label end)
        for _, e in ipairs(others) do list[#list + 1] = e end
    end
    return list
end

-- A saved look by profile name (live, read-only), or nil.
local function getLook(name)
    if type(Data.GetLook) == "function" then return Data.GetLook(name) end
    local db = Data.db
    return db and type(db.looks) == "table" and db.looks[name] or nil
end

-- A look stop { r, g, b } as three numbers (the default when unset).
local function stopOf(which)
    local s = Data.Look()[which]
    if type(s) ~= "table" or type(s[1]) ~= "number" then s = Data.LOOK_DEFAULTS[which] end
    return s[1] or 1, s[2] or 1, s[3] or 1
end

---------------------------------------------------------------------------
-- Saving
---------------------------------------------------------------------------

local sync, layout -- defined below

-- Drops an import preview from the screen (the pasted text stays).
local function endImport()
    if not importFields then return end
    importFields = nil
    Theme.ClearPreview()
    c.importText, c.importKind = "", nil
end

local function canSave()
    if Data.CanWrite() then return true end
    if Data.readOnly then
        ns.Print("your saved settings come from a newer version, so the look can't be changed.")
    else
        ns.Print("your look can't be saved right now.")
    end
    return false
end

-- Saves look fields for whoever uses the current look. A control change
-- ends an import preview first, so what is saved is what is shown.
local function saveLook(fields)
    if not canSave() then
        sync()
        return false
    end
    endImport()
    if Data.SaveLook(fields, lookScope()) then return true end
    return Data.SaveLook(fields, "all")
end

---------------------------------------------------------------------------
-- Colour swatches (custom scheme). The game's picker:
-- ColorPickerFrame:SetupColorPickerAndShow(info) and :GetColorRGB()
-- (Blizzard_ColorPickerFrame/Mainline/ColorPickerFrame.lua:96, 158).
---------------------------------------------------------------------------

local function openPicker(which)
    local picker = ColorPickerFrame
    if not (picker and type(picker.SetupColorPickerAndShow) == "function"
            and type(picker.GetColorRGB) == "function") then
        ns.Print("the game's colour picker is not available.")
        return
    end
    local r, g, b = stopOf(which)
    local key = "look colour " .. which
    -- The picker calls swatchFunc on every drag step: save once it settles.
    local function save(nr, ng, nb)
        ns.Debounce(key, 0.15, function() saveLook({ [which] = { nr, ng, nb } }) end, key)
    end
    picker:SetupColorPickerAndShow({
        r = r, g = g, b = b,
        hasOpacity = false,
        swatchFunc = ns.Guard(function()
            local nr, ng, nb = picker:GetColorRGB()
            if type(nr) == "number" and type(ng) == "number" and type(nb) == "number" then
                save(nr, ng, nb)
            end
        end, key),
        cancelFunc = ns.Guard(function() save(r, g, b) end, key),
    })
end

local function swatchButton(parent, which, title)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(40, 22)
    b:RegisterForClicks("AnyUp")
    UI.Backdrop(b, "control")
    b.esFill = UI.RoundRect(b, { role = "small", inset = 3, layer = "ARTWORK" })
    b.esWhich = which
    local function paint(self)
        UI.PaintBackdrop(self, "sunk", nil, self.esHover and "border2" or "border", nil)
        local r, g, bl = stopOf(self.esWhich)
        self.esFill:Paint({ r = r, g = g, b = bl, a = 1 })
    end
    b.esPaint = paint
    Theme.Register(b, paint)
    -- Scripts first: AttachTooltip hooks on top of them.
    UI.Script(b, "OnEnter", function(self) self.esHover = true; paint(self) end, "look swatch enter")
    UI.Script(b, "OnLeave", function(self) self.esHover = false; paint(self) end, "look swatch leave")
    UI.Script(b, "OnClick", function(self) openPicker(self.esWhich) end, "look swatch click")
    UI.AttachTooltip(b, title, "Click to pick a colour.")
    return b
end

---------------------------------------------------------------------------
-- Cards and rows. A card stacks rows under its heading. Each row knows its
-- height (esH, or esFit(width) for wrapping text), the width it wants
-- (esNeed(labelW)) and may be switched off (esOff). Labelled rows put
-- their control after a label column sized to the longest label.
---------------------------------------------------------------------------

local cards = {}     -- every card, in order
local labels = {}    -- every row label (measured for the label column)

local function newCard(parent, title)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card.esHead = UI.Text(card, "head", "text", { text = title })
    card.esHead:SetPoint("TOPLEFT", card, "TOPLEFT", PAD_X, -PAD_Y)
    card.esRows = {}
    card.esHeight = 1
    cards[#cards + 1] = card
    return card
end

local function addRow(card, height, gap)
    local r = CreateFrame("Frame", nil, card)
    r:SetHeight(height)
    r.esH = height
    r.esGap = gap or ROW_GAP
    card.esRows[#card.esRows + 1] = r
    return r
end

-- A row with a label; make(row) returns the control. extra(row) -> the
-- width of anything placed after the control.
local function addLabelled(card, text, make, extra)
    local r = addRow(card, 28)
    r.esLabel = UI.Text(r, "small", "text2", { text = text })
    labels[#labels + 1] = r.esLabel
    r.esCtl = make(r)
    r.esNeed = function(labelW)
        return labelW + r.esCtl:GetWidth() + (extra and extra(r) or 0)
    end
    return r, r.esCtl
end

-- A row of wrapping text (a note). getText() is read on every layout.
local function addNote(card, color, gap)
    local r = addRow(card, 16, gap)
    r.esText = UI.Text(r, "small", color or "textDim", { wrap = true, justifyV = "TOP" })
    r.esText:SetPoint("TOPLEFT", r, "TOPLEFT", 0, 0)
    r.esFit = function(width)
        return math.max(1, UI.FitTextHeight(r.esText, width))
    end
    r.esNeed = function() return 200 end
    return r
end

-- A percent sign (or other unit) after a stepper.
local function unitAfter(row, ctl, text)
    local u = UI.Text(row, "small", "textDim", { text = text })
    u:SetPoint("LEFT", ctl, "RIGHT", 6, 0)
    return function() return 6 + u:GetUnboundedStringWidth() end
end

-- The label column: the widest label plus a gap.
local function labelWidth()
    local w = LABEL_MIN
    for _, l in ipairs(labels) do
        w = math.max(w, math.ceil(l:GetUnboundedStringWidth()) + 14)
    end
    return w
end

-- Places a card's shown rows for a card width; sets card.esHeight.
local function placeRows(card, width, labelW)
    local inner = math.max(1, width - PAD_X * 2)
    local headH = math.max(16, math.ceil(card.esHead:GetStringHeight() or 16))
    local y = PAD_Y + headH + TITLE_GAP
    local lastGap = 0
    for _, r in ipairs(card.esRows) do
        if r.esOff then
            r:Hide()
        else
            if r.esFit then
                r.esH = r.esFit(inner)
                r:SetHeight(r.esH)
            end
            if r.esLabel then
                r.esLabel:ClearAllPoints()
                r.esLabel:SetPoint("LEFT", r, "LEFT", 0, 0)
                r.esLabel:SetPoint("RIGHT", r, "LEFT", labelW - 8, 0)
                r.esCtl:ClearAllPoints()
                r.esCtl:SetPoint("LEFT", r, "LEFT", labelW, 0)
            end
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

local function cardNeed(card, labelW)
    local need = card.esHead:GetUnboundedStringWidth()
    for _, r in ipairs(card.esRows) do
        if not r.esOff and r.esNeed then need = math.max(need, r.esNeed(labelW)) end
    end
    return need + PAD_X * 2
end

---------------------------------------------------------------------------
-- Building the cards
---------------------------------------------------------------------------

local SCHEMES = {
    { value = "embersoul", label = "EmberSoul", tooltip = "Ember orange and soul purple." },
    { value = "class", label = "My class colour", tooltip = "Highlights follow the character you log in as." },
    { value = "custom", label = "Make my own", tooltip = "Pick two colours of your own." },
}
local BUTTONS_CLASS = {
    { value = "ember", label = "Ember" },
    { value = "class", label = "Class colour" },
}
local BUTTONS_CUSTOM = {
    { value = "ember", label = "Ember" },
    { value = "class", label = "Colour 1" },
}
local DIRS = {
    { value = "RIGHT", label = "Right", tooltip = "Colour 1 on the left, running right." },
    { value = "LEFT", label = "Left", tooltip = "Colour 1 on the right, running left." },
    { value = "DOWN", label = "Down", tooltip = "Colour 1 at the top, running down." },
    { value = "UP", label = "Up", tooltip = "Colour 1 at the bottom, running up." },
}

local function scopeItems(name)
    return {
        { value = "all", label = "All my characters" },
        { value = "char", label = "Just " .. (name or "this character") },
    }
end

local function buildColoursCard(parent)
    local card = newCard(parent, "Colours")
    local r = addRow(card, 28)
    c.scheme = UI.Segmented(r, SCHEMES, function(value) saveLook({ scheme = value }) end)
    c.scheme:SetPoint("LEFT", r, "LEFT", 0, 0)
    r.esNeed = function() return c.scheme:GetWidth() end

    c.schemeNote = addNote(card, "textDim", 10)

    c.buttonsRow = addLabelled(card, "Buttons", function(row)
        c.buttons = UI.Segmented(row, BUTTONS_CLASS, function(value) saveLook({ buttons = value }) end)
        c.buttonsKind = "class"
        return c.buttons
    end)

    c.coloursRow = addLabelled(card, "Colours", function(row)
        c.swatchA = swatchButton(row, "a", "Colour 1")
        return c.swatchA
    end, function() return 8 + c.swatchB:GetWidth() end)
    c.swatchB = swatchButton(c.coloursRow, "b", "Colour 2")
    c.swatchB:SetPoint("LEFT", c.swatchA, "RIGHT", 8, 0)

    addLabelled(card, "Gradient", function(row)
        c.dir = UI.Segmented(row, DIRS, function(value) saveLook({ dir = value }) end)
        return c.dir
    end)

    local strengthUnit
    addLabelled(card, "Strength", function(row)
        local l = lim("strength")
        c.strength = UI.Stepper(row, { min = l.min, max = l.max, step = l.step, value = 60,
            onChange = function(v) saveLook({ strength = v }) end })
        strengthUnit = unitAfter(row, c.strength, "%")
        return c.strength
    end, function() return strengthUnit() end)

    local note = addNote(card, "textDim")
    note.esText:SetText("Strength tints the window behind your pages. 0 turns it off.")
    return card
end

local function buildWindowCard(parent)
    local card = newCard(parent, "Window")
    local opacityUnit, scaleUnit
    addLabelled(card, "Opacity", function(row)
        local l = lim("opacity")
        c.opacity = UI.Stepper(row, { min = l.min, max = l.max, step = l.step, value = 95,
            onChange = function(v) saveLook({ opacity = v }) end })
        opacityUnit = unitAfter(row, c.opacity, "%")
        return c.opacity
    end, function() return opacityUnit() end)

    addLabelled(card, "Corners", function(row)
        c.corner = UI.Segmented(row, {
            { value = "sharp", label = "Sharp" },
            { value = "soft", label = "Soft" },
            { value = "round", label = "Round" },
        }, function(value) saveLook({ corner = value }) end)
        return c.corner
    end)

    addLabelled(card, "Scale", function(row)
        local l = lim("scale")
        c.scale = UI.Stepper(row, { min = l.min, max = l.max, step = l.step, value = 100,
            onChange = function(v) saveLook({ scale = v / 100 }) end })
        scaleUnit = unitAfter(row, c.scale, "%")
        return c.scale
    end, function() return scaleUnit() end)

    local motionRow = addLabelled(card, "Motion", function(row)
        c.motion = UI.Segmented(row, {
            { value = "off", label = "Off", tooltip = "Windows and pages appear at once." },
            { value = "subtle", label = "Subtle", tooltip = "Short, small fades." },
            { value = "full", label = "Full", tooltip = "Fades and slides." },
        }, function(value) saveLook({ motion = value }) end)
        return c.motion
    end, function() return 8 + c.replay:GetWidth() end)
    c.replay = UI.Button(motionRow, "Replay", function() Look.Replay() end,
        { height = 24, role = "small", tooltip = "Replay",
          tooltipBody = "Plays the opening motion again, so you can see it." })
    c.replay:SetPoint("LEFT", c.motion, "RIGHT", 8, 0)
    return card
end

local function buildFontsCard(parent)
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
        local l = lim("fontSize")
        c.fontSize = UI.Stepper(row, { min = l.min, max = l.max, step = l.step, value = 13,
            onChange = function(v) saveLook({ fontSize = v }) end })
        return c.fontSize
    end)
    return card
end

-- Reset needs a second press within RESET_ARMED seconds.
local function disarmReset()
    if resetTimer then
        resetTimer:Cancel()
        resetTimer = nil
    end
    if c.reset and c.reset.esArmed then
        c.reset.esArmed = false
        c.reset:SetLabel("Reset to EmberSoul")
        c.reset:SetKind("normal")
        c.resetHint:SetText("")
    end
end

local function pressReset()
    if not c.reset.esArmed then
        c.reset.esArmed = true
        c.reset:SetLabel("Press again to reset")
        c.reset:SetKind("danger")
        c.resetHint:SetText("Your look goes back to EmberSoul.")
        if resetTimer then resetTimer:Cancel() end
        resetTimer = ns.NewTimer(RESET_ARMED, function()
            resetTimer = nil
            disarmReset()
        end, "look reset timeout")
        return
    end
    disarmReset()
    saveLook(Data.CopyTable(Data.LOOK_DEFAULTS))
end

local function copyItems()
    local items = {}
    for _, e in ipairs(profiles()) do
        items[#items + 1] = {
            value = e.name,
            label = (e.label or e.name) .. (e.mine and " (in use)" or ""),
            disabled = e.mine and true or nil,
        }
    end
    return items
end

local function copyChoiceValid()
    local v = c.copyFrom and c.copyFrom:GetValue()
    if not v then return false end
    for _, e in ipairs(profiles()) do
        if e.name == v then return not e.mine end
    end
    return false
end

local function buildProfileCard(parent)
    local card = newCard(parent, "Who uses this look")
    c.profileNote = addNote(card, "text2", 10)

    lastScopeName = myName()
    addLabelled(card, "Use it on", function(row)
        c.scope = UI.Segmented(row, scopeItems(lastScopeName), function(value)
            if not canSave() then
                sync()
                return
            end
            endImport()
            -- The look on screen moves with the choice: "all" makes it every
            -- character's look; "char" gives this character its own copy.
            if not Data.SaveLook(Data.CopyTable(Data.Look()), value) then
                ns.Print("this character's own look can't be saved yet.")
                sync()
            end
        end)
        return c.scope
    end)

    addLabelled(card, "Copy from", function(row)
        c.copyFrom = UI.Dropdown(row, {}, function()
            c.copy:SetEnabled(copyChoiceValid())
        end, { width = 170, placeholder = "Pick a look" })
        return c.copyFrom
    end, function() return 8 + c.copy:GetWidth() end)
    c.copy = UI.Button(c.copyFrom:GetParent(), "Copy", function()
        local name = c.copyFrom:GetValue()
        local src = name and getLook(name)
        if type(src) ~= "table" then
            ns.Print("that look is no longer saved.")
            sync()
            return
        end
        if saveLook(Data.CopyTable(src)) then
            c.copyFrom:SetValue(nil)
            c.copy:SetEnabled(false)
        end
    end, { height = 24, role = "small", tooltip = "Copy this look",
           tooltipBody = "Your look becomes a copy of the one you picked." })
    c.copy:SetPoint("LEFT", c.copyFrom, "RIGHT", 8, 0)
    c.copy:SetEnabled(false)

    local r = addRow(card, 28)
    c.reset = UI.Button(r, "Reset to EmberSoul", function() pressReset() end,
        { height = 26, role = "small", tooltip = "Reset to EmberSoul",
          tooltipBody = "Puts every look setting back to the EmberSoul look. Press twice." })
    c.reset:SetPoint("LEFT", r, "LEFT", 0, 0)
    c.resetHint = UI.Text(r, "small", "warn")
    c.resetHint:SetPoint("LEFT", c.reset, "RIGHT", 10, 0)
    c.resetHint:SetPoint("RIGHT", r, "RIGHT", 0, 0)
    c.resetHint:SetWordWrap(false)
    r.esNeed = function()
        -- Room for the armed label and its hint.
        local probe = c.resetHint:GetText()
        c.resetHint:SetText("Your look goes back to EmberSoul.")
        local hintW = c.resetHint:GetUnboundedStringWidth()
        c.resetHint:SetText(probe or "")
        return c.reset:GetWidth() + 10 + hintW
    end
    return card
end

---------------------------------------------------------------------------
-- Share and import
---------------------------------------------------------------------------

local function shareText()
    local S = Look.Share
    if not (S and S.Encode) then return "" end
    return S.Encode(Data.Look())
end

local function setMode(newMode)
    if mode == newMode then newMode = nil end
    if mode == "import" and newMode ~= "import" then endImport() end
    mode = newMode
    if c.shareBox then c.shareBox:ClearFocus() end
    if c.importBox then c.importBox:ClearFocus() end
    sync()
    if mode == "share" then
        c.shareBox:SetText(shareText())
        c.shareBox:SetFocus()
        c.shareBox:HighlightText()
    elseif mode == "import" then
        c.importBox:SetFocus()
    end
end

local function setImportStatus(text, kind)
    c.importText, c.importKind = text or "", kind
end

local function previewImport()
    local S = Look.Share
    if not (S and S.Decode) then return end
    endImport()
    local fields, info = S.Decode(c.importBox:GetText() or "")
    if not fields then
        setImportStatus(info or "That is not a look.", "bad")
        sync()
        return
    end
    importFields = fields
    Theme.SetPreview(fields)
    local text = "Showing: " .. S.Describe(fields) .. ". Apply keeps it; Cancel goes back."
    if type(info) == "number" and info > 0 then
        text = text .. " " .. info .. (info == 1 and " setting was" or " settings were") .. " left out."
    end
    setImportStatus(text, "good")
    c.importBox:ClearFocus()
    sync()
end

local function applyImport()
    local fields = importFields
    if not fields then return end
    if not canSave() then return end
    -- Save while the preview still shows the same look, then drop the
    -- preview: the screen never flickers back to the old look.
    local ok = Data.SaveLook(Data.CopyTable(fields), lookScope())
    if not ok then ok = Data.SaveLook(Data.CopyTable(fields), "all") end
    importFields = nil
    Theme.ClearPreview()
    if ok then
        c.importBox:SetText("")
        setImportStatus("", nil)
        mode = nil
    end
    sync()
end

local function cancelImport()
    endImport()
    sync()
end

local function buildShareCard(parent)
    local card = newCard(parent, "Share")
    local intro = addNote(card, "text2", 10)
    intro.esText:SetText("Share your look as a line of text, or paste someone's to try it first.")

    local r = addRow(card, 28)
    c.shareBtn = UI.Button(r, "Share my look", function() setMode("share") end,
        { height = 26, role = "small", tooltip = "Share my look",
          tooltipBody = "Shows your look as text to copy." })
    c.shareBtn:SetPoint("LEFT", r, "LEFT", 0, 0)
    c.importBtn = UI.Button(r, "Import a look", function() setMode("import") end,
        { height = 26, role = "small", tooltip = "Import a look",
          tooltipBody = "Paste a look someone shared. You see it before you keep it." })
    c.importBtn:SetPoint("LEFT", c.shareBtn, "RIGHT", 8, 0)
    r.esNeed = function() return c.shareBtn:GetWidth() + 8 + c.importBtn:GetWidth() end

    -- Share: the text, selected, ready for Ctrl+C. Typing in it puts the
    -- look's text back.
    c.shareRow = addRow(card, 52, 6)
    c.shareBox = UI.Input(c.shareRow, { height = 52, onChange = function(_, userInput, box)
        if userInput then
            box:SetText(shareText())
            box:HighlightText()
        end
    end })
    c.shareBox:SetMultiLine(true)
    c.shareBox:SetTextInsets(8, 8, 6, 6)
    c.shareBox:SetPoint("TOPLEFT", c.shareRow, "TOPLEFT", 0, 0)
    c.shareBox:SetPoint("TOPRIGHT", c.shareRow, "TOPRIGHT", 0, 0)
    c.shareBox:SetPoint("BOTTOMRIGHT", c.shareRow, "BOTTOMRIGHT", 0, 0)
    ns.HookScript(c.shareBox, "OnEditFocusGained", function(self) self:HighlightText() end, "look share focus")
    c.shareRow.esNeed = function() return 200 end
    -- A hidden string in the boxes' font measures how tall their text
    -- wraps (8 px side insets, 6 px top and bottom), so the rows grow.
    c.measure = UI.Text(c.shareRow, "body", "text", { wrap = true, justifyV = "TOP" })
    c.measure:SetPoint("TOPLEFT", c.shareRow, "TOPLEFT", 0, 0)
    c.measure:Hide()
    c.shareRow.esFit = function(w)
        c.measure:SetText(shareText())
        return math.max(52, UI.FitTextHeight(c.measure, w - 16) + 14)
    end
    c.shareHint = addNote(card, "textDim")
    c.shareHint.esText:SetText("Press Ctrl+C to copy, then paste it anywhere.")

    -- Import: paste, Preview, then Apply or Cancel.
    c.importRow = addRow(card, 52, 6)
    c.importBox = UI.Input(c.importRow, { height = 52, placeholder = "Paste a look here",
        maxLetters = 2000,
        onChange = function(_, userInput)
            if userInput and (importFields or (c.importText or "") ~= "") then
                -- New text: the old preview or message no longer matches it.
                endImport()
                c.importText, c.importKind = "", nil
                sync()
            elseif userInput then
                -- Pasted or typed text may need a taller box.
                local row = c.importRow
                if row.esFit(row:GetWidth() or 0) ~= row.esH then layout() end
            end
        end,
        onEnter = function() previewImport() end })
    c.importBox:SetMultiLine(true)
    c.importBox:SetTextInsets(8, 8, 6, 6)
    c.importBox:SetPoint("TOPLEFT", c.importRow, "TOPLEFT", 0, 0)
    c.importBox:SetPoint("TOPRIGHT", c.importRow, "TOPRIGHT", 0, 0)
    c.importBox:SetPoint("BOTTOMRIGHT", c.importRow, "BOTTOMRIGHT", 0, 0)
    c.importRow.esNeed = function() return 200 end
    c.importRow.esFit = function(w)
        c.measure:SetText(c.importBox:GetText() or "")
        return math.min(120, math.max(52, UI.FitTextHeight(c.measure, w - 16) + 14))
    end

    c.importStatus = addNote(card, "text2", 8)
    c.importStatus.esText:SetText("")

    c.importActions = addRow(card, 28)
    c.preview = UI.Button(c.importActions, "Preview", function() previewImport() end,
        { height = 26, role = "small", tooltip = "Preview",
          tooltipBody = "Shows the pasted look on screen without saving it." })
    c.preview:SetPoint("LEFT", c.importActions, "LEFT", 0, 0)
    c.apply = UI.Button(c.importActions, "Apply", function() applyImport() end,
        { height = 26, role = "small", kind = "primary", tooltip = "Apply",
          tooltipBody = "Keeps the look you are seeing." })
    c.apply:SetPoint("LEFT", c.preview, "RIGHT", 8, 0)
    c.cancel = UI.Button(c.importActions, "Cancel", function() cancelImport() end,
        { height = 26, role = "small", tooltip = "Cancel",
          tooltipBody = "Goes back to your own look." })
    c.cancel:SetPoint("LEFT", c.apply, "RIGHT", 8, 0)
    c.importActions.esNeed = function()
        return c.preview:GetWidth() + 8 + c.apply:GetWidth() + 8 + c.cancel:GetWidth()
    end
    return card
end

---------------------------------------------------------------------------
-- Scrolling for the controls: a ScrollFrame (SetScrollChild,
-- SetVerticalScroll) with a slim track and thumb, shown only when needed.
---------------------------------------------------------------------------

local function updateThumb(s)
    local trackH = s.esLine:GetHeight() or 0
    if not s.esBarOn or trackH <= 0 or s.esContentH <= 0 then return end
    local viewH = s:GetHeight() or 0
    local thumbH = math.min(trackH, math.max(20, math.floor(trackH * viewH / s.esContentH + 0.5)))
    local y = 0
    if s.esMax > 0 then y = (trackH - thumbH) * s.esOffset / s.esMax end
    s.esThumb:SetHeight(thumbH)
    s.esThumb:ClearAllPoints()
    s.esThumb:SetPoint("TOP", s.esLine, "TOP", 0, -y)
    s.esThumbH = thumbH
end

local function setScroll(s, v)
    v = math.max(0, math.min(s.esMax or 0, v or 0))
    s.esOffset = v
    s.esScroll:SetVerticalScroll(v)
    updateThumb(s)
end

local function paintBar(s)
    UI.PaintBackdrop(s.esLine, "line", nil, nil)
    UI.PaintBackdrop(s.esThumb, (s.esThumbHover or s.esDrag) and "highlight" or "border2", nil, nil)
end

local function cursorY(frame)
    local _, cy = GetCursorPosition()
    return cy / frame:GetEffectiveScale()
end

-- host: the frame the controls fill. Returns the scroll child.
local function buildScroll(s)
    local scroll = CreateFrame("ScrollFrame", nil, s)
    scroll:SetPoint("TOPLEFT", s, "TOPLEFT", 0, 0)
    scroll:SetPoint("BOTTOMRIGHT", s, "BOTTOMRIGHT", 0, 0)
    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(1, 1)
    scroll:SetScrollChild(child)
    s.esScroll, s.esChild = scroll, child
    s.esOffset, s.esMax, s.esContentH = 0, 0, 0

    -- Track: a Button, so a click above or below the thumb pages.
    local bar = CreateFrame("Button", nil, s)
    bar:RegisterForClicks("AnyUp")
    bar:SetPoint("TOPRIGHT", s, "TOPRIGHT", -2, -2)
    bar:SetPoint("BOTTOMRIGHT", s, "BOTTOMRIGHT", -2, 2)
    bar:SetWidth(BAR_W + 6)
    bar:SetFrameLevel(scroll:GetFrameLevel() + 5)
    local line = CreateFrame("Frame", nil, bar)
    line:SetPoint("TOP", bar, "TOP", 0, 0)
    line:SetPoint("BOTTOM", bar, "BOTTOM", 0, 0)
    line:SetWidth(BAR_W)
    UI.Backdrop(line, "pill")
    local thumb = CreateFrame("Frame", nil, bar)
    thumb:SetWidth(BAR_W)
    thumb:SetHeight(20)
    thumb:SetPoint("TOP", line, "TOP", 0, 0)
    thumb:EnableMouse(true)
    UI.Backdrop(thumb, "pill")
    bar:Hide()
    s.esBar, s.esLine, s.esThumb = bar, line, thumb

    Theme.Register(bar, function() paintBar(s) end)
    UI.Script(bar, "OnClick", function()
        local top, bottom = thumb:GetTop(), thumb:GetBottom()
        if not top or not bottom then return end
        local cy = cursorY(thumb)
        local pageStep = math.max(WHEEL_STEP, (s:GetHeight() or 0) - 40)
        if cy > top then
            setScroll(s, s.esOffset - pageStep)
        elseif cy < bottom then
            setScroll(s, s.esOffset + pageStep)
        end
    end, "look track click")

    -- Dragging the thumb: OnUpdate runs only while the button is held.
    local dragUpdate = ns.Guard(function()
        local d = s.esDrag
        if not d then return end
        local room = (line:GetHeight() or 0) - (s.esThumbH or 20)
        if room <= 0 then return end
        setScroll(s, d.v + (d.y - cursorY(thumb)) * s.esMax / room)
    end, "look thumb drag")
    local function stopDrag()
        if not s.esDrag then return end
        s.esDrag = nil
        thumb:SetScript("OnUpdate", nil)
        paintBar(s)
    end
    UI.Script(thumb, "OnMouseDown", function(_, button)
        if button ~= "LeftButton" then return end
        s.esDrag = { y = cursorY(thumb), v = s.esOffset }
        thumb:SetScript("OnUpdate", dragUpdate)
        paintBar(s)
    end, "look thumb down")
    UI.Script(thumb, "OnMouseUp", function() stopDrag() end, "look thumb up")
    UI.Script(thumb, "OnHide", function() stopDrag() end, "look thumb hide")
    UI.Script(thumb, "OnEnter", function() s.esThumbHover = true; paintBar(s) end, "look thumb enter")
    UI.Script(thumb, "OnLeave", function() s.esThumbHover = false; paintBar(s) end, "look thumb leave")
    UI.Script(s, "OnMouseWheel", function(_, delta)
        setScroll(s, s.esOffset - delta * WHEEL_STEP)
    end, "look wheel")
    return child
end

---------------------------------------------------------------------------
-- The live preview: a small sample window in the current look.
---------------------------------------------------------------------------

-- Places frames left to right in a holder of a known width; the ones that
-- do not fit are hidden (large fonts on a narrow page).
local function flow(holder, list, width, gap)
    local x = 0
    for _, f in ipairs(list) do
        local fw = f:GetWidth() or 0
        f:ClearAllPoints()
        if x + fw <= width + 0.5 then
            f:SetPoint("LEFT", holder, "LEFT", x, 0)
            f:Show()
            x = x + fw + gap
        else
            f:Hide()
        end
    end
end

-- One sample list row: dot, name, price; hover and a selected state.
local function sampleRow(parent, name, copper, dot, selected)
    local r = CreateFrame("Button", nil, parent)
    r:SetHeight(SAMPLE_ROW_H)
    r.esHL = UI.RoundRect(r, { role = "small", inset = { 4, 4, 1, 1 }, layer = "BACKGROUND", sublevel = 1 })
    r.esSelBar = CreateFrame("Frame", nil, r)
    r.esSelBar:SetWidth(3)
    r.esSelBar:SetPoint("TOPLEFT", r, "TOPLEFT", 4, -4)
    r.esSelBar:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 4, 4)
    UI.Backdrop(r.esSelBar, "pill")
    local line = UI.Divider(r, false, "line")
    line:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 0, 0)
    line:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", 0, 0)
    local d = UI.Dot(r, 7, dot)
    d:SetPoint("LEFT", r, "LEFT", 14, 0)
    r.esMoney = UI.Money(r, "number", "text")
    r.esMoney:SetPoint("RIGHT", r, "RIGHT", -10, 0)
    r.esMoney:SetMoney(copper)
    r.esName = UI.Text(r, "body", "text", { text = name })
    r.esName:SetPoint("LEFT", d, "RIGHT", 7, 0)
    r.esName:SetPoint("RIGHT", r.esMoney, "LEFT", -8, 0)
    r.esSelected = selected
    local function paint(self)
        if self.esSelected then
            self.esHL:Paint("highlight", 0.11)
            self.esHL:Show()
            UI.PaintBackdrop(self.esSelBar, "highlight", nil, nil)
            self.esSelBar:Show()
        else
            self.esSelBar:Hide()
            if self.esHover then
                self.esHL:Paint("rowHover")
                self.esHL:Show()
            else
                self.esHL:Hide()
            end
        end
    end
    r.esPaint = paint
    Theme.Register(r, paint)
    UI.Script(r, "OnEnter", function(self) self.esHover = true; paint(self) end, "look sample row enter")
    UI.Script(r, "OnLeave", function(self) self.esHover = false; paint(self) end, "look sample row leave")
    UI.Script(r, "OnClick", function(self)
        -- Clicking picks a row, as a real list does.
        for _, other in ipairs(self:GetParent().esRows) do
            other.esSelected = (other == self)
            other.esPaint(other)
        end
    end, "look sample row click")
    UI.TruncTooltip(r.esName, r)
    return r
end

-- Sample points for the mini chart (whole gold, ten days to today).
local SAMPLE_UP = { 4, 7, 3, 9, 6, 8, 5, 10, 7, 9 }
local SAMPLE_DOWN = { 2, 1, 3, 2, 4, 1, 2, 3, 1, 2 }

local function buildPreview(parent)
    local pv = UI.Panel(parent, { bg = "panel", border = "line" })
    pv.esHead = UI.Text(pv, "head", "text", { text = "Preview" })
    pv.esHead:SetPoint("TOPLEFT", pv, "TOPLEFT", PAD_X, -PAD_Y)
    -- Placed in layoutPreview (on the heading's baseline, or hidden when
    -- the heading leaves no room).
    pv.esLive = UI.Text(pv, "small", "textDim", { text = "Your look, live" })

    -- The sample window: backdrop, top edge, title bar, washed body.
    local win = CreateFrame("Frame", nil, pv)
    UI.Backdrop(win, "window")
    win.esEdge = win:CreateTexture(nil, "ARTWORK")
    win.esEdge:SetHeight(2)
    local bar = CreateFrame("Frame", nil, win)
    bar:SetPoint("TOPLEFT", win, "TOPLEFT", 1, -2)
    bar:SetPoint("TOPRIGHT", win, "TOPRIGHT", -1, -2)
    bar:SetHeight(SAMPLE_TITLE_H)
    local emblem = bar:CreateTexture(nil, "ARTWORK")
    emblem:SetSize(18, 18)
    emblem:SetPoint("LEFT", bar, "LEFT", 9, 0)
    Theme.Register(emblem, function(self) Theme.SetEmblem(self) end)
    local name1 = UI.Text(bar, "head", "text", { text = "EmberSoul" })
    name1:SetPoint("LEFT", emblem, "RIGHT", 6, 0)
    local name2 = UI.Text(bar, "head", "textDim", { text = "Coffers" })
    name2:SetPoint("LEFT", name1, "RIGHT", 4, 0)
    local rule = UI.Divider(bar, false, "line")
    rule:SetPoint("BOTTOMLEFT")
    rule:SetPoint("BOTTOMRIGHT")

    local body = CreateFrame("Frame", nil, win)
    body:SetPoint("TOPLEFT", win, "TOPLEFT", SAMPLE_PAD, -(2 + SAMPLE_TITLE_H + SAMPLE_PAD))
    body:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -SAMPLE_PAD, SAMPLE_PAD)
    win.esWash = win:CreateTexture(nil, "BACKGROUND", nil, 1)
    -- Inset 4 x 6 from the bottom corners, so it stays inside the largest
    -- window radius (14).
    win.esWash:SetPoint("TOPLEFT", win, "TOPLEFT", 4, -(2 + SAMPLE_TITLE_H))
    win.esWash:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -4, 6)

    Theme.Register(win, function(self, t)
        UI.PaintBackdrop(self, "bg", t.bgAlpha, "border", nil)
        -- The edge sits between the rounded top corners.
        local r = UI.GetRadius(self)
        local inset = 0
        if r > 0 then inset = r - math.floor(math.sqrt(r - 1)) end
        self.esEdge:ClearAllPoints()
        self.esEdge:SetPoint("TOPLEFT", self, "TOPLEFT", inset, 0)
        self.esEdge:SetPoint("TOPRIGHT", self, "TOPRIGHT", -inset, 0)
        Theme.PaintEdge(self.esEdge)
        Theme.PaintWash(self.esWash)
    end)
    pv.esWin, pv.esBody = win, body

    local items = {}

    -- A card with a number and a pill.
    local card = UI.Panel(body, { bg = "panel", border = "line" })
    card.esLabel = UI.Label(card, "Gold on hand")
    card.esLabel:SetPoint("TOPLEFT", card, "TOPLEFT", 10, -8)
    card.esPill = UI.Pill(card, "+8% today", "good")
    card.esPill:SetPoint("TOPRIGHT", card, "TOPRIGHT", -8, -6)
    card.esMoney = UI.Money(card, "big", "text", { money = { goldOnly = true } })
    card.esMoney:SetPoint("TOPLEFT", card.esLabel, "BOTTOMLEFT", 0, -6)
    card.esMoney:SetMoney(12345678)
    card.esNeedH = function()
        return math.ceil(8 + (card.esLabel:GetStringHeight() or 10) + 6 + (card.esMoney:GetStringHeight() or 20) + 8)
    end
    items[#items + 1] = card

    -- Body text in the chosen font and size.
    local textItem = CreateFrame("Frame", nil, body)
    local text = UI.Text(textItem, "body", "text2", { text = "Text looks like this at your size." })
    text:SetPoint("LEFT", textItem, "LEFT", 0, 0)
    text:SetPoint("RIGHT", textItem, "RIGHT", 0, 0)
    textItem.esNeedH = function() return math.ceil(text:GetStringHeight() or 14) end
    items[#items + 1] = textItem

    -- Buttons.
    local buttons = CreateFrame("Frame", nil, body)
    buttons.esList = {
        UI.Button(buttons, "Post", nil, { kind = "primary", height = 26 }),
        UI.Button(buttons, "Cancel", nil, { height = 26 }),
        UI.Button(buttons, "Skip", nil, { kind = "ghost", height = 26 }),
    }
    buttons.esGap = 6
    buttons.esNeedH = function() return 26 end
    items[#items + 1] = buttons

    -- Chips: a radio set, as the range chips on the pages.
    local chips = CreateFrame("Frame", nil, body)
    chips.esList = {}
    for i, label in ipairs({ "7D", "14D", "30D", "All" }) do
        chips.esList[i] = UI.Chip(chips, label, function(self)
            for _, other in ipairs(chips.esList) do
                if other ~= self then other:SetOn(false) end
            end
        end, { on = (i == 2), radio = true })
    end
    chips.esGap = 6
    chips.esNeedH = function() return T().controlHeight end
    items[#items + 1] = chips

    -- Pills.
    local pills = CreateFrame("Frame", nil, body)
    pills.esList = {
        UI.Pill(pills, "Sold", "good"),
        UI.Pill(pills, "Undercut", "warn"),
        UI.Pill(pills, "Best", "accent"),
    }
    pills.esGap = 6
    pills.esNeedH = function() return 18 end
    items[#items + 1] = pills

    -- A short list.
    local rows = CreateFrame("Frame", nil, body)
    rows.esRows = {
        sampleRow(rows, "Linen Cloth", 1250, "good", false),
        sampleRow(rows, "Copper Bar", 4800, "highlight", true),
        sampleRow(rows, "Peacebloom", 960, "warn", false),
    }
    for i, r in ipairs(rows.esRows) do
        r:SetPoint("TOPLEFT", rows, "TOPLEFT", 0, -(i - 1) * SAMPLE_ROW_H)
        r:SetPoint("TOPRIGHT", rows, "TOPRIGHT", 0, -(i - 1) * SAMPLE_ROW_H)
    end
    rows.esNeedH = function() return SAMPLE_ROW_H * #rows.esRows end
    items[#items + 1] = rows

    -- A small chart (earned up, spent down).
    local Charts = ns.Charts
    if Charts and type(Charts.Bars) == "function" then
        local chart = Charts.Bars(body, { height = 60, up = { label = "Earned" },
            down = { label = "Spent", color = "warn" }, maxBarWidth = 12 })
        local today = Data.Day()
        local pts = {}
        for i = 1, #SAMPLE_UP do
            pts[i] = { x = today - #SAMPLE_UP + i, up = SAMPLE_UP[i] * 10000, down = SAMPLE_DOWN[i] * 10000 }
        end
        chart:SetPoints(pts)
        chart.esNeedH = function() return 60 end
        items[#items + 1] = chart
    end

    -- A progress bar.
    local progress = UI.ProgressBar(body, { height = 8 })
    progress:SetProgress(0.62)
    progress.esNeedH = function() return 8 end
    items[#items + 1] = progress

    pv.esItems = items
    return pv
end

-- Fits the preview into width x availH; returns its height.
local function layoutPreview(pv, width, availH)
    local headH = math.max(16, math.ceil(pv.esHead:GetStringHeight() or 16))
    local top = PAD_Y + headH + 10
    local live = pv.esLive
    live:ClearAllPoints()
    live:SetPoint("BOTTOMRIGHT", pv, "TOPRIGHT", -PAD_X, -(PAD_Y + headH - 1))
    live:SetShown(pv.esHead:GetUnboundedStringWidth() + 12 + live:GetUnboundedStringWidth()
        <= width - PAD_X * 2)
    local bodyW = width - PAD_X * 2 - SAMPLE_PAD * 2
    local chrome = 2 + SAMPLE_TITLE_H + SAMPLE_PAD * 2
    local room = availH - top - PAD_Y - chrome
    local y = 0
    local fits = true
    pv.esShown = {}
    for i, item in ipairs(pv.esItems) do
        local h = item.esNeedH()
        local gap = (i > 1) and ITEM_GAP or 0
        if fits and y + gap + h <= room then
            item:ClearAllPoints()
            item:SetPoint("TOPLEFT", pv.esBody, "TOPLEFT", 0, -(y + gap))
            item:SetPoint("TOPRIGHT", pv.esBody, "TOPRIGHT", 0, -(y + gap))
            item:SetHeight(h)
            item:Show()
            if item.esList then flow(item, item.esList, bodyW, item.esGap or 6) end
            pv.esShown[#pv.esShown + 1] = item
            y = y + gap + h
        else
            -- Once one is left out, so is everything after it.
            fits = false
            item:Hide()
        end
    end
    local winH = chrome + math.max(0, y)
    pv.esWin:ClearAllPoints()
    pv.esWin:SetPoint("TOPLEFT", pv, "TOPLEFT", PAD_X, -top)
    pv.esWin:SetPoint("TOPRIGHT", pv, "TOPRIGHT", -PAD_X, -top)
    pv.esWin:SetHeight(winH)
    local h = math.floor(top + winH + PAD_Y + 0.5)
    pv:SetSize(width, h)
    return h
end

---------------------------------------------------------------------------
-- Page layout
---------------------------------------------------------------------------

local function stack(child, list, x, w, labelW)
    local y = 0
    for i, card in ipairs(list) do
        if i > 1 then y = y + CARD_GAP end
        placeRows(card, w, labelW)
        card:ClearAllPoints()
        card:SetPoint("TOPLEFT", child, "TOPLEFT", x, -y)
        card:SetSize(w, card.esHeight)
        y = y + card.esHeight
    end
    return y
end

-- Lays the cards out for a content width; returns the content height.
local function arrange(s, width, need, labelW)
    local colW = math.floor((width - COL_GAP) / 2)
    local h
    if colW >= need then
        s.esColumns = 2
        h = math.max(stack(s.esChild, page.leftCards, 0, colW, labelW),
                     stack(s.esChild, page.rightCards, colW + COL_GAP, width - colW - COL_GAP, labelW))
    else
        s.esColumns = 1
        h = stack(s.esChild, cards, 0, width, labelW)
    end
    s.esChild:SetSize(width, math.max(1, h))
    return h
end

function layout()
    if not page then return end
    local pf = page.frame
    local W, H = pf:GetWidth() or 0, pf:GetHeight() or 0
    if W < 100 or H < 100 then return end
    local bodyH = H - HEAD_H - BODY_TOP

    local labelW = labelWidth()
    local need = 0
    for _, card in ipairs(cards) do need = math.max(need, cardNeed(card, labelW)) end

    -- The preview takes what the controls leave, within its limits.
    local pvW = math.floor(math.max(PREVIEW_MIN, math.min(PREVIEW_MAX, W - PREVIEW_GAP - BAR_GUTTER - need)))
    layoutPreview(page.preview, pvW, bodyH)
    page.preview:ClearAllPoints()
    page.preview:SetPoint("TOPRIGHT", pf, "TOPRIGHT", 0, -(HEAD_H + BODY_TOP))

    local s = page.left
    s:ClearAllPoints()
    s:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -(HEAD_H + BODY_TOP))
    s:SetPoint("BOTTOMRIGHT", pf, "BOTTOMRIGHT", -(pvW + PREVIEW_GAP), 0)
    local viewW = W - pvW - PREVIEW_GAP
    local h = arrange(s, viewW, need, labelW)
    local barOn = h > bodyH
    if barOn then h = arrange(s, viewW - BAR_GUTTER, need, labelW) end
    s.esScroll:ClearAllPoints()
    s.esScroll:SetPoint("TOPLEFT", s, "TOPLEFT", 0, 0)
    s.esScroll:SetPoint("BOTTOMRIGHT", s, "BOTTOMRIGHT", barOn and -BAR_GUTTER or 0, 0)
    s.esScroll:UpdateScrollChildRect()
    s.esContentH = h
    s.esMax = barOn and math.max(0, h - bodyH) or 0
    s.esBarOn = barOn
    s.esBar:SetShown(barOn)
    s:EnableMouseWheel(barOn)
    setScroll(s, s.esOffset)
end

---------------------------------------------------------------------------
-- Sync the controls with the saved look (no callbacks fire)
---------------------------------------------------------------------------

local function schemeNoteText(scheme)
    if scheme == "class" then
        local me = Data.Me()
        local cc = me.classFile and C_ClassColor and C_ClassColor.GetClassColor(me.classFile)
        if me.class and cc and cc.r then
            return "Highlights use your class colour: " .. Theme.Wrap(me.class, { r = cc.r, g = cc.g, b = cc.b, a = 1 })
                .. " on this character."
        end
        return "Highlights use the class colour of the character you log in as."
    elseif scheme == "custom" then
        return "Colour 1 starts the gradient. Colour 2 is the highlight."
    end
    return "Ember orange and soul purple, the EmberSoul UI look."
end

function sync()
    if not page or not Data.db then return end
    local look = Data.Look()
    local scheme = look.scheme
    if scheme ~= "class" and scheme ~= "custom" then scheme = "embersoul" end
    c.scheme:SetValue(scheme)
    c.schemeNote.esText:SetText(schemeNoteText(scheme))
    local kind = (scheme == "custom") and "custom" or "class"
    if kind ~= c.buttonsKind then
        c.buttonsKind = kind
        c.buttons:SetItems(kind == "custom" and BUTTONS_CUSTOM or BUTTONS_CLASS)
    end
    c.buttons:SetValue(look.buttons == "class" and "class" or "ember")
    c.buttonsRow.esOff = (scheme == "embersoul")
    c.coloursRow.esOff = (scheme ~= "custom")
    c.swatchA.esPaint(c.swatchA)
    c.swatchB.esPaint(c.swatchB)
    c.dir:SetValue(Theme.NormalDir(look.dir))
    c.strength:SetValue(clampLook("strength", look.strength))

    c.opacity:SetValue(clampLook("opacity", look.opacity))
    local corner = look.corner
    if corner ~= "sharp" and corner ~= "round" then corner = "soft" end
    c.corner:SetValue(corner)
    c.scale:SetValue(clampLook("scale", (tonumber(look.scale) or 1) * 100))
    local motion = look.motion
    if motion ~= "off" and motion ~= "subtle" then motion = "full" end
    c.motion:SetValue(motion)

    c.fontHead:SetValue(look.fontHead == "game" and "game" or "brand")
    c.fontBody:SetValue(look.fontBody == "game" and "game" or "brand")
    c.fontSize:SetValue(clampLook("fontSize", look.fontSize))

    local name = myName()
    if name ~= lastScopeName then
        lastScopeName = name
        c.scope:SetItems(scopeItems(name))
    end
    local scope = lookScope()
    c.scope:SetValue(scope)
    if scope == "char" then
        c.profileNote.esText:SetText((name or "This character") .. " has a look of its own.")
    else
        c.profileNote.esText:SetText("Every character without a look of its own uses this one.")
    end
    c.copyFrom:SetItems(copyItems())
    if not copyChoiceValid() then c.copyFrom:SetValue(nil) end
    c.copy:SetEnabled(copyChoiceValid())

    -- Share area.
    c.shareRow.esOff = (mode ~= "share")
    c.shareHint.esOff = (mode ~= "share")
    if mode == "share" and not c.shareBox:HasFocus() then c.shareBox:SetText(shareText()) end
    local importing = (mode == "import")
    c.importRow.esOff = not importing
    local status = c.importText or ""
    c.importStatus.esOff = not importing or status == ""
    c.importStatus.esText:SetText(status)
    UI.SetTextStyle(c.importStatus.esText, nil, c.importKind == "bad" and "bad" or "text2")
    c.importActions.esOff = not importing
    c.preview:SetShown(not importFields)
    c.apply:SetShown(importFields ~= nil)
    c.cancel:SetShown(importFields ~= nil)
    c.apply:ClearAllPoints()
    if importFields then
        c.apply:SetPoint("LEFT", c.importActions, "LEFT", 0, 0)
    else
        c.apply:SetPoint("LEFT", c.preview, "RIGHT", 8, 0)
    end
    c.shareBtn:SetKind(mode == "share" and "primary" or "normal")
    c.importBtn:SetKind(mode == "import" and "primary" or "normal")
    layout()
end

---------------------------------------------------------------------------
-- The page
---------------------------------------------------------------------------

local function buildPage(pf)
    page = { frame = pf }
    local head = CreateFrame("Frame", nil, pf)
    head:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, 0)
    head:SetPoint("TOPRIGHT", pf, "TOPRIGHT", 0, 0)
    head:SetHeight(HEAD_H)
    local title = UI.Text(head, "title", "text", { text = "Appearance" })
    title:SetPoint("LEFT", head, "LEFT", 0, 0)
    local sub = UI.Text(head, "small", "textDim", { text = "Changes apply as you make them" })
    sub:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 12, 1)
    page.head = head

    local left = CreateFrame("Frame", nil, pf)
    page.left = left
    local child = buildScroll(left)

    local colours = buildColoursCard(child)
    local window = buildWindowCard(child)
    local fonts = buildFontsCard(child)
    local profile = buildProfileCard(child)
    local share = buildShareCard(child)
    page.leftCards = { colours, window }
    page.rightCards = { fonts, profile, share }

    page.preview = buildPreview(pf)

    ns.HookScript(pf, "OnSizeChanged", function() layout() end, "appearance size")
    -- Fail-safe: an import preview is dropped when we turn off (the window
    -- hides itself).
    ns.AddUndo("appearance preview", function() if importFields then pcall(Theme.ClearPreview) end end)
    sync()
end

local function onShow()
    sync()
end

local function onHide()
    disarmReset()
    endImport()
    c.importText, c.importKind = "", nil
    if c.shareBox then c.shareBox:ClearFocus() end
    if c.importBox then c.importBox:ClearFocus() end
end

if ns.Window and ns.Window.RegisterPage then
    ns.Window.RegisterPage("appearance", {
        title = "Appearance",
        order = 890,
        navBottom = true,
        noRemember = true,   -- the window reopens on the page before Appearance
        build = function(pf) buildPage(pf) end,
        onShow = function() onShow() end,
        onHide = function() onHide() end,
    })
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- Opens the Appearance page (Welcome first while setup is not done).
function Look.Open()
    ns.OpenPage("appearance")
end

-- Plays the opening motion again: the window's own (UI/Window.lua) when it
-- has one, and the preview's samples one after another.
function Look.Replay()
    local W = ns.Window
    if W and type(W.Replay) == "function" then W.Replay() end
    if page and page.preview and page.preview.esShown and page.preview:IsVisible() then
        UI.Enter(page.preview.esShown)
    end
end

-- True while an imported look is on screen but not saved.
function Look.IsPreviewing()
    return importFields ~= nil
end

ns.RegisterSlash("look", function() Look.Open() end, "open Appearance")

---------------------------------------------------------------------------
-- Settings card "Appearance" (Setup/Settings.lua's card shape: esHead,
-- esRows with esH / esGap / esNeed, esHeight; card:esLayout() on its own).
---------------------------------------------------------------------------

local settingsCards = setmetatable({}, { __mode = "k" })

-- Row heights follow the font (runs before Settings re-lays its cards out:
-- this file's ThemeChanged listener is registered first).
local function fitSettingsCard(card)
    local r1 = card.esRows[1]
    r1.esH = math.max(16, math.ceil(r1.esText:GetStringHeight() or 16))
    r1:SetHeight(r1.esH)
end

function Look.BuildSettingsCard(parent)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card.esHead = UI.Text(card, "head", "text", { text = "Appearance" })
    card.esHead:SetPoint("TOPLEFT", card, "TOPLEFT", PAD_X, -PAD_Y)
    card.esRows = {}
    card.esHeight = 1

    local function row(height, gap)
        local r = CreateFrame("Frame", nil, card)
        r:SetHeight(height)
        r.esH = height
        r.esGap = gap or ROW_GAP
        card.esRows[#card.esRows + 1] = r
        return r
    end

    local r1 = row(16, 10)
    r1.esText = UI.Text(r1, "body", "text2", { text = "Colours, fonts, corners, motion and window size." })
    r1.esText:SetPoint("LEFT", r1, "LEFT", 0, 0)
    r1.esNeed = function() return r1.esText:GetUnboundedStringWidth() end

    local r2 = row(28)
    local open = UI.Button(r2, "Open Appearance", function() Look.Open() end,
        { tooltip = "Open Appearance", tooltipBody = "Every look setting, with a live preview." })
    open:SetPoint("LEFT", r2, "LEFT", 0, 0)
    r2.esNeed = function() return open:GetWidth() end

    function card:esLayout()
        fitSettingsCard(self)
        local headH = math.max(16, math.ceil(self.esHead:GetStringHeight() or 16))
        local y = PAD_Y + headH + TITLE_GAP
        local lastGap = 0
        for _, r in ipairs(self.esRows) do
            r:ClearAllPoints()
            r:SetPoint("TOPLEFT", self, "TOPLEFT", PAD_X, -y)
            r:SetPoint("TOPRIGHT", self, "TOPRIGHT", -PAD_X, -y)
            y = y + r.esH + r.esGap
            lastGap = r.esGap
        end
        self.esHeight = math.floor(y - lastGap + PAD_Y + 0.5)
        self:SetHeight(self.esHeight)
        return self.esHeight
    end
    card:esLayout()
    settingsCards[card] = true
    return card
end

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

ns.Listen("ThemeChanged", function()
    for card in pairs(settingsCards) do fitSettingsCard(card) end
    -- Font changes move every width: re-measure the page.
    if page and page.frame:IsVisible() then layout() end
end, "appearance theme")

local function syncShown()
    if page and page.frame:IsVisible() then sync() end
end
ns.Listen("LookChanged", syncShown, "appearance look")
ns.Listen("PlayerReady", syncShown, "appearance player")
ns.Listen("DataReady", syncShown, "appearance data")
ns.Listen("MarketChanged", syncShown, "appearance market")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("look", function(add)
    if not Data.db then return add("saved variables not loaded yet") end
    local t = Theme.tokens
    add("look in use: %s (scope %s), can save: %s, import preview: %s, theme preview: %s",
        tostring(Data.LookName()), lookScope(), tostring(Data.CanWrite()), tostring(importFields ~= nil),
        tostring(Theme.IsPreviewing and Theme.IsPreviewing()))
    local names = {}
    for _, e in ipairs(profiles()) do
        names[#names + 1] = tostring(e.label or e.name) .. (e.mine and "*" or "")
    end
    add("profiles (* in use): %s; Data.LookNames: %s, Data.GetLook: %s", table.concat(names, ", "),
        tostring(type(Data.LookNames) == "function"), tostring(type(Data.GetLook) == "function"))
    local look = Data.Look()
    add("saved dir %s, strength %s, opacity %s; tokens: gradDir %s, gradStrength %s, washAlpha %s, bgAlpha %s",
        tostring(look.dir), tostring(look.strength), tostring(look.opacity), tostring(t.gradDir),
        tostring(t.gradStrength), tostring(t.washAlpha), tostring(t.bgAlpha))
    add("corner %s, motion %s, fonts %s / %s, size %s, scale %s", tostring(t.corner), tostring(t.motion),
        tostring(look.fontHead), tostring(look.fontBody), tostring(t.fontSize), tostring(t.scale))
    local S = Look.Share
    if S and S.SelfTest then
        local ok, a, b = S.SelfTest(look)
        add("share round-trip: %s (%d chars)%s", ok and "equal" or "DIFFERENT", #tostring(a),
            ok and "" or (" " .. tostring(a) .. " -> " .. tostring(b)))
    else
        add("share: Look/Share.lua not loaded")
    end
    add("page built: %s, Window.Replay: %s, Theme.PaintEdge/PaintWash: %s, colour picker: %s",
        tostring(page ~= nil), tostring(ns.Window and type(ns.Window.Replay) == "function"),
        tostring(type(Theme.PaintEdge) == "function" and type(Theme.PaintWash) == "function"),
        tostring(ColorPickerFrame ~= nil and ColorPickerFrame.SetupColorPickerAndShow ~= nil))
    if page then
        add("layout: %s column(s), scroll %s, preview samples shown %d of %d", tostring(page.left.esColumns),
            tostring(page.left.esBarOn), page.preview.esShown and #page.preview.esShown or 0, #page.preview.esItems)
    end
end)
