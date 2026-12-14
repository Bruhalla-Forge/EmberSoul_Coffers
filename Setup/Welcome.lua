-- EmberSoul Coffers: first-run setup (GPL-3.0, see Core.lua).
--
-- Three steps, as the approved Welcome mockup:
--   1. Choose your colour scheme (EmberSoul / My class colour / Make my own).
--      The setup window recolours live through Theme.SetPreview; nothing is
--      saved until the last step. "Use it on" all characters or just this
--      one; with class colour, Ember or class-coloured buttons. One line
--      says the rest of the look is on the Appearance page.
--   2. Who runs the Auction House window (the DaylightUI line and choice
--      only when its Auction House module is loaded). When DaylightUI's
--      profession window is on, the same step also asks who runs the
--      profession window (plan decision 6); otherwise owners.prof keeps its
--      default, EmberSoul Coffers.
--   3. Your market, with Change. Then "Open EmberSoul Coffers".
-- Until step 3 is finished, db.setup.done stays false, so Data.CanWrite()
-- is false and no prices, inventory or scans are written.
--
-- Its own frame, no global name. It opens itself at login while setup is
-- not done; ns.Welcome.Open(step) opens it from anywhere else.

local ADDON, ns = ...
local Welcome = ns.Welcome
local Data, Theme, UI = ns.Data, ns.Theme, ns.UI

local WIDTH, HEIGHT = 640, 480
local PAD = 24
local FOOTER = 66

local frame       -- built on first Open
local steps = {}  -- the three step frames
local state       -- the choices being made (fresh each time it opens)
local finished = false

-- Mockup wording. The rest of the look (gradient, corners, fonts, motion,
-- window size) lives on the Appearance page, so the scheme lines point there.
local TEXT = {
    lookIntro = "This window changes as you pick. You can change it any time on the Appearance page.",
    customDesc = "Start from EmberSoul and pick your own colours on the Appearance page.",
    moreLater = "More options later on the Appearance page.",
}

-- Plain colour words for the "My class colour" line ("Mage blue right now").
local CLASS_WORDS = {
    WARRIOR = "tan", PALADIN = "pink", HUNTER = "green", ROGUE = "yellow", PRIEST = "white",
    SHAMAN = "blue", MAGE = "blue", WARLOCK = "purple", DRUID = "orange", DEATHKNIGHT = "red",
    MONK = "jade", DEMONHUNTER = "violet", EVOKER = "teal",
}

local REGIONS = { "US", "EU", "KR", "TW", "CN" }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- The logged-in character's class colour as a theme colour, or nil.
local function classColour()
    local file = Data.Me().classFile
    if not file then return nil end
    local c = C_ClassColor and C_ClassColor.GetClassColor(file)
    if c and c.r then return { r = c.r, g = c.g, b = c.b, a = 1 } end
    return nil
end

-- A saved look stop { r, g, b } as a theme colour.
local function stopColour(t, fallback)
    if type(t) == "table" and type(t[1]) == "number" then
        return { r = t[1], g = t[2] or 0, b = t[3] or 0, a = 1 }
    end
    return fallback
end

local function daylightOn()
    if ns.AH.DaylightActive then return ns.AH.DaylightActive() and true or false end
    return C_AddOns.IsAddOnLoaded("DaylightUI_AuctionHouse") and true or false
end

-- DaylightUI's profession window is on (Craft/Takeover.lua decides).
local function profDaylightOn()
    local tk = ns.Craft and ns.Craft.Takeover
    if tk and tk.DaylightActive then return tk.DaylightActive() and true or false end
    return false
end

local function rulesetLabel(key)
    for _, r in ipairs(Data.RULESETS) do
        if r.key == key then return r.label end
    end
    return tostring(key or "?")
end

local function regionKnown()
    return state.region ~= nil and state.region ~= "" and state.region ~= "??"
end

local function marketReady()
    return regionKnown() and state.ruleset ~= nil
end

local function marketText()
    local rs = rulesetLabel(state.ruleset)
    if not regionKnown() then return "Region unknown \194\183 " .. rs end
    return state.region .. " \194\183 " .. rs
end

-- Keeps a theme painter alive for as long as its owner frame exists
-- (Theme.Register holds weak keys).
local function onTheme(owner, fn)
    local key = {}
    owner.esThemeKeys = owner.esThemeKeys or {}
    owner.esThemeKeys[#owner.esThemeKeys + 1] = key
    Theme.Register(key, function(_, t) fn(t) end)
end

-- What the player has saved so far (or the defaults on a first run).
local function freshState()
    local look = Data.Look()
    local s = {
        step = 1,
        scheme = look.scheme or "embersoul",
        buttons = look.buttons or "ember",
        scope = (Data.LookName() ~= "Default") and "char" or "all",
        owner = Data.Get("owners.ah") or "coffers",
        profOwner = Data.Get("owners.prof") or "coffers",
        picking = false,
    }
    if s.owner == "daylight" and not daylightOn() then s.owner = "coffers" end
    if s.profOwner == "daylight" and not profDaylightOn() then s.profOwner = "coffers" end

    local region, ruleset = string.match(Data.MarketKey() or "", "^([^%-]+)%-([^%-]+)")
    if region then
        s.region, s.ruleset, s.confirmed = region, ruleset, true
    else
        local guess = Data.SuggestMarket()
        s.region = guess.region or "??"
        s.ruleset = guess.ruleset or "PvE"
        s.confirmed = guess.ruleset ~= nil
    end
    return s
end

-- Live recolour of every frame we own (nothing is saved).
local function preview()
    Theme.SetPreview({ scheme = state.scheme, buttons = state.buttons })
end

---------------------------------------------------------------------------
-- Step 1: colour scheme
---------------------------------------------------------------------------

local function classDesc()
    local me = Data.Me()
    local cc = classColour()
    local line = "Highlights follow the character you log in as."
    if me.class and cc then
        local word = CLASS_WORDS[me.classFile or ""] or "colour"
        line = line .. " " .. Theme.Wrap(me.class .. " " .. word, cc) .. " right now."
    end
    return line
end

local function buildStep1(p)
    local h1 = UI.Text(p, "title", "text", { text = "Choose your colour scheme" })
    h1:SetPoint("TOPLEFT")

    local intro = UI.Text(p, "body", "textDim", { wrap = true, text = TEXT.lookIntro })
    intro:SetPoint("TOPLEFT", h1, "BOTTOMLEFT", 0, -9)
    intro:SetPoint("RIGHT", p, "RIGHT")

    local B = Theme.BRAND
    p.esGroup = UI.OptionGroup(p, {
        { value = "embersoul", title = "EmberSoul",
          desc = "Ember orange and soul purple, the EmberSoul UI look.",
          swatch = function() return B.ember, B.soul end },
        { value = "class", title = "My class colour", desc = classDesc(),
          swatch = function() return classColour() or B.soul, B.soul end },
        { value = "custom", title = "Make my own", desc = TEXT.customDesc,
          swatch = function()
              local look = Data.Look()
              return stopColour(look.a, B.ember), stopColour(look.b, B.soul)
          end },
    }, function(value)
        state.scheme = value
        preview()
        Welcome.Refresh()
    end, { value = state.scheme, height = 52, gap = 9 })
    p.esGroup:SetPoint("TOPLEFT", intro, "BOTTOMLEFT", 0, -12)
    p.esGroup:SetPoint("RIGHT", p, "RIGHT")

    local useOn = UI.Text(p, "small", "textDim", { text = "Use it on" })
    useOn:SetPoint("TOPLEFT", p.esGroup, "BOTTOMLEFT", 2, -18)

    local name = Data.Me().name or "this character"
    p.esScope = UI.Segmented(p, {
        { value = "all", label = "All my characters" },
        { value = "char", label = "Just " .. name },
    }, function(value) state.scope = value end, { value = state.scope })
    p.esScope:SetPoint("LEFT", useOn, "RIGHT", 8, 0)

    p.esButtonsLabel = UI.Text(p, "small", "textDim", { text = "Buttons" })
    p.esButtonsLabel:SetPoint("LEFT", p.esScope, "RIGHT", 18, 0)
    p.esButtons = UI.Segmented(p, {
        { value = "ember", label = "Ember" },
        { value = "class", label = "Class colour" },
    }, function(value)
        state.buttons = value
        preview()
    end, { value = state.buttons })
    p.esButtons:SetPoint("LEFT", p.esButtonsLabel, "RIGHT", 8, 0)

    -- Under the "Use it on" row (the segment reaches 6 units below its label).
    local more = UI.Text(p, "small", "textDim", { text = TEXT.moreLater })
    more:SetPoint("TOPLEFT", useOn, "BOTTOMLEFT", -2, -18)
end

local function refreshStep1(p)
    p.esGroup:SetValue(state.scheme)
    p.esScope:SetValue(state.scope)
    p.esButtons:SetValue(state.buttons)
    local showButtons = state.scheme == "class"
    p.esButtonsLabel:SetShown(showButtons)
    p.esButtons:SetShown(showButtons)
end

---------------------------------------------------------------------------
-- Step 2: who runs the Auction House window
---------------------------------------------------------------------------

local function buildStep2(p)
    local h1 = UI.Text(p, "title", "text", { text = "Who runs the Auction House window?" })
    h1:SetPoint("TOPLEFT")

    local daylight = daylightOn()
    local anchor = h1
    if daylight then
        local note = CreateFrame("Frame", nil, p)
        UI.Backdrop(note, "control")
        note:SetPoint("TOPLEFT", h1, "BOTTOMLEFT", 0, -10)
        note:SetPoint("RIGHT", p, "RIGHT")
        note:SetHeight(32)
        Theme.Register(note, function(self) UI.PaintBackdrop(self, "warn", 0.1, nil) end)
        local text = UI.Text(note, "small", "warn",
            { text = "DaylightUI's Auction House module is on. Only one can own the window." })
        text:SetPoint("LEFT", note, "LEFT", 12, 0)
        text:SetPoint("RIGHT", note, "RIGHT", -12, 0)
        anchor = note
    end

    local items = {
        { value = "coffers", title = "EmberSoul Coffers",
          desc = daylight and "Replaces the game's window. We'll show where to turn off DaylightUI's."
              or "Replaces the game's window." },
    }
    if daylight then
        items[#items + 1] = { value = "daylight", title = "DaylightUI",
            desc = "Keep its window. EmberSoul Coffers still scans and tracks your gold." }
    end
    items[#items + 1] = { value = "blizzard", title = "The game's own window",
        desc = "Blizzard's window, with our prices added." }

    p.esGroup = UI.OptionGroup(p, items, function(value) state.owner = value end,
        { value = state.owner, height = 52, gap = 10 })
    p.esGroup:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -10)
    p.esGroup:SetPoint("RIGHT", p, "RIGHT")

    -- Plan decision 6: with DaylightUI's profession window on, ask here too.
    -- A compact row (heading + segment) so the step still fits the window.
    if profDaylightOn() then
        p.esProfAsked = true
        local h2 = UI.Text(p, "body", "text",
            { text = "Who runs the profession window? DaylightUI's is on, and only one can own it." })
        h2:SetPoint("TOPLEFT", p.esGroup, "BOTTOMLEFT", 0, -16)
        h2:SetPoint("RIGHT", p, "RIGHT")
        h2:SetJustifyH("LEFT")
        p.esProf = UI.Segmented(p, {
            { value = "coffers", label = "EmberSoul Coffers", tooltip = "Replaces the game's profession window." },
            { value = "daylight", label = "DaylightUI", tooltip = "Keep its window. EmberSoul Coffers still saves your recipes." },
            { value = "blizzard", label = "The game's own window", tooltip = "Blizzard's window. EmberSoul Coffers still saves your recipes." },
        }, function(value) state.profOwner = value end, { value = state.profOwner, equal = true })
        p.esProf:SetPoint("TOPLEFT", h2, "BOTTOMLEFT", 0, -8)   -- sizes itself
    end
end

local function refreshStep2(p)
    p.esGroup:SetValue(state.owner)
    if p.esProf then p.esProf:SetValue(state.profOwner) end
end

---------------------------------------------------------------------------
-- Step 3: your market
---------------------------------------------------------------------------

local function buildStep3(p)
    local h1 = UI.Text(p, "title", "text", { text = "Your market" })
    h1:SetPoint("TOPLEFT")

    local card = UI.Panel(p, { bg = "panel", border = "line" })
    card:SetPoint("TOPLEFT", h1, "BOTTOMLEFT", 0, -12)
    card:SetPoint("RIGHT", p, "RIGHT")
    card:SetHeight(58)
    p.esCard = card

    p.esDot = UI.Dot(card, 10, "good")
    p.esDot:SetPoint("LEFT", card, "LEFT", 14, 0)
    -- A soft halo round the dot, as the mockup's status dot.
    p.esHalo = UI.Dot(card, 18, "good", "BORDER")
    p.esHalo:SetPoint("CENTER", p.esDot)
    p.esHalo:SetAlpha(0.15)

    p.esChange = UI.Button(card, "Change", function()
        state.picking = not state.picking
        Welcome.Refresh()
    end, { height = 26, role = "small", tooltip = "Change the market",
           tooltipBody = "Pick your region and your realm's ruleset." })
    p.esChange:SetPoint("RIGHT", card, "RIGHT", -14, 0)

    p.esName = UI.Text(card, "body", "text")
    p.esName:SetPoint("TOPLEFT", card, "TOPLEFT", 36, -12)
    p.esName:SetPoint("RIGHT", p.esChange, "LEFT", -10, 0)
    p.esSub = UI.Text(card, "small", "textDim")
    p.esSub:SetPoint("TOPLEFT", p.esName, "BOTTOMLEFT", 0, -4)
    p.esSub:SetPoint("RIGHT", p.esChange, "LEFT", -10, 0)

    -- The picker, shown under the card after Change.
    local picker = CreateFrame("Frame", nil, p)
    picker:SetPoint("TOPLEFT", card, "BOTTOMLEFT", 0, -8)
    picker:SetPoint("RIGHT", p, "RIGHT")
    picker:SetHeight(60)
    picker:Hide()
    p.esPicker = picker

    local regionLabel = UI.Text(picker, "small", "textDim", { text = "Region" })
    regionLabel:SetPoint("LEFT", picker, "TOPLEFT", 2, -14)
    local regionItems = {}
    for _, r in ipairs(REGIONS) do regionItems[#regionItems + 1] = { value = r, label = r } end
    local listed = false
    for _, r in ipairs(REGIONS) do
        if r == state.region then listed = true end
    end
    if regionKnown() and not listed then
        table.insert(regionItems, 1, { value = state.region, label = state.region })
    end
    p.esRegion = UI.Segmented(picker, regionItems, function(value)
        state.region = value
        state.confirmed = true
        Welcome.Refresh()
    end, { value = state.region })
    p.esRegion:SetPoint("LEFT", picker, "TOPLEFT", 80, -14)

    local rulesLabel = UI.Text(picker, "small", "textDim", { text = "Ruleset" })
    rulesLabel:SetPoint("LEFT", picker, "TOPLEFT", 2, -46)
    local ruleItems = {}
    for _, r in ipairs(Data.RULESETS) do ruleItems[#ruleItems + 1] = { value = r.key, label = r.label } end
    p.esRules = UI.Segmented(picker, ruleItems, function(value)
        state.ruleset = value
        state.confirmed = true
        Welcome.Refresh()
    end, { value = state.ruleset })
    p.esRules:SetPoint("LEFT", picker, "TOPLEFT", 80, -46)

    p.esShared = UI.Text(p, "body", "textDim", { wrap = true,
        text = "Forever shares one auction house across each ruleset. Prices are kept per market, "
            .. "so a PvP character never mixes its prices with a PvE one." })
    p.esShared:SetPoint("RIGHT", p, "RIGHT")

    p.esNextHint = UI.Text(p, "body", "textDim", { wrap = true })
    p.esNextHint:SetPoint("TOPLEFT", p.esShared, "BOTTOMLEFT", 0, -12)
    p.esNextHint:SetPoint("RIGHT", p, "RIGHT")
    onTheme(p, function()
        p.esNextHint:SetText(Theme.Wrap("Next:", "text") .. " visit any auctioneer and press "
            .. Theme.Wrap("Full scan", "text") .. ". It reads the whole auction house in one go. "
            .. "The game limits how often you can do this, so the button shows when the next one is ready.")
    end)
end

local function refreshStep3(p)
    p.esName:SetText(marketText())
    local sub, dot
    if not regionKnown() then
        sub, dot = "We could not read your region from the game. Press Change to pick it.", "bad"
    elseif not state.confirmed then
        sub, dot = "Region from the game. If your realm is not " .. rulesetLabel(state.ruleset)
            .. ", press Change.", "warn"
    else
        sub, dot = "Prices are kept for this market.", "good"
    end
    p.esSub:SetText(sub)
    p.esDot.esColor = dot
    p.esDot:SetVertexColor(Theme.Color(dot))
    p.esHalo.esColor = dot
    p.esHalo:SetVertexColor(Theme.Color(dot))

    local picking = state.picking or not regionKnown()
    p.esPicker:SetShown(picking)
    p.esRegion:SetValue(state.region)
    p.esRules:SetValue(state.ruleset)
    p.esChange:SetLabel(picking and "Done" or "Change")
    p.esShared:ClearAllPoints()
    p.esShared:SetPoint("TOPLEFT", picking and p.esPicker or p.esCard, "BOTTOMLEFT", 0, -12)
    p.esShared:SetPoint("RIGHT", p, "RIGHT")
end

---------------------------------------------------------------------------
-- The window
---------------------------------------------------------------------------

local function paintPips(t)
    if not frame or not state then return end
    local unit = (120 - 12) / 4
    local x = 0
    for i, pip in ipairs(frame.esPips) do
        local w = (i == state.step) and unit * 2 or unit
        pip:ClearAllPoints()
        pip:SetPoint("LEFT", frame.esPipBox, "LEFT", x, 0)
        pip:SetWidth(w)
        if i <= state.step then
            pip.esShape:PaintGradient("RIGHT", t.accentA, t.accentB)
        else
            pip.esShape:Paint("line")
        end
        x = x + w + 6
    end
end

local function finish()
    if not marketReady() then return end
    local wasDone = Data.db.setup.done

    -- Order from the contract: market, look, owner, then setup done.
    if not Data.SetMarket(Data.MakeMarketKey(state.region, state.ruleset)) then
        ns.Print("could not save the market. Please try again.")
        return
    end
    local fields = { scheme = state.scheme, buttons = state.buttons }
    if not Data.SaveLook(fields, state.scope) then
        Data.SaveLook(fields, "all")   -- no character key yet: fall back to all characters
    end
    -- Step 2 was on screen, so its choices count as the player's own.
    Data.Set("owners.ahChosen", true)
    Data.Set("owners.ah", state.owner)   -- Takeover announces OwnerChanged
    if steps[2] and steps[2].esProfAsked then
        Data.Set("owners.profChosen", true)
        Data.Set("owners.prof", state.profOwner)   -- Craft/Takeover announces it
    end
    if not wasDone then Data.FinishSetup() end
    Theme.ClearPreview()

    finished = true
    Welcome.Close()
    if ns.Window.Show then ns.Window.Show() end
end

local function build()
    local f = CreateFrame("Frame", nil, UIParent)
    f:SetSize(WIDTH, HEIGHT)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:Hide()
    frame = f
    -- Fail-safe: if we turn off, the setup window goes away too.
    ns.AddUndo("hide welcome", function() f:Hide() end)

    -- 2-px top edge, accentA into accentB, between the rounded top corners.
    local edge = f:CreateTexture(nil, "ARTWORK")
    edge:SetHeight(2)

    UI.Backdrop(f, "window")
    Theme.Register(f, function(self, t)
        UI.PaintBackdrop(self, "bg", 0.97, "line", nil)
        -- The radius follows the look, so the edge is re-inset on every paint.
        local r = UI.GetRadius(self)
        edge:ClearAllPoints()
        edge:SetPoint("TOPLEFT", self, "TOPLEFT", r, 0)
        edge:SetPoint("TOPRIGHT", self, "TOPRIGHT", -r, 0)
        Theme.Gradient(edge, "RIGHT", t.accentA, t.accentB)
        self:SetScale(t.scale or 1)
    end)
    UI.Script(f, "OnDragStart", function(self) self:StartMoving() end, "welcome drag")
    UI.Script(f, "OnDragStop", function(self) self:StopMovingOrSizing() end, "welcome drag")
    UI.Script(f, "OnHide", function()
        Theme.ClearPreview()
        if not finished and Data.db and not Data.db.setup.done then
            ns.Print("setup is not finished. Type /coffers to carry on.")
        end
        finished = false
    end, "welcome hide")

    -- Title row: emblem, "EmberSoul Coffers setup", step pips, close.
    local emblem = f:CreateTexture(nil, "ARTWORK")
    emblem:SetSize(28, 28)
    emblem:SetPoint("TOPLEFT", f, "TOPLEFT", PAD - 4, -16)
    Theme.Register(emblem, function(self) Theme.SetEmblem(self) end)

    local title = UI.Text(f, "head", "text")
    title:SetPoint("LEFT", emblem, "RIGHT", 10, 0)
    onTheme(f, function()
        title:SetText("EmberSoul " .. Theme.Wrap("Coffers", "textDim") .. " setup")
    end)

    local close = UI.IconButton(f, "close", "Close", function() Welcome.Close() end, {
        glyph = true, size = 24,
        desc = "Setup opens again with /coffers until it is finished.",
    })
    close:SetPoint("RIGHT", f, "TOPRIGHT", -12, -30)

    f.esPipBox = CreateFrame("Frame", nil, f)
    f.esPipBox:SetSize(120, 4)
    f.esPipBox:SetPoint("RIGHT", close, "LEFT", -10, 0)
    f.esPips = {}
    -- Each pip is a small frame carrying a fully round (pill) shape.
    for i = 1, 3 do
        local pip = CreateFrame("Frame", nil, f.esPipBox)
        pip:SetHeight(4)
        pip.esShape = UI.RoundRect(pip, { role = "pill", layer = "ARTWORK" })
        f.esPips[i] = pip
    end
    onTheme(f, paintPips)

    -- Steps.
    local body = CreateFrame("Frame", nil, f)
    body:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -62)
    body:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, FOOTER + 12)
    local builders = { buildStep1, buildStep2, buildStep3 }
    for i = 1, 3 do
        local p = CreateFrame("Frame", nil, body)
        p:SetAllPoints(body)
        p:Hide()
        builders[i](p)
        steps[i] = p
    end

    -- Footer: "Step N of 3", Back, Next / Open EmberSoul Coffers.
    local rule = UI.Divider(f)
    rule:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 0, FOOTER)
    rule:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 0, FOOTER)

    f.esStepText = UI.Text(f, "small", "textDim")
    f.esStepText:SetPoint("LEFT", f, "BOTTOMLEFT", PAD, FOOTER / 2)

    f.esNext = UI.Button(f, "Next", function()
        if state.step < 3 then
            Welcome.ShowStep(state.step + 1)
        else
            finish()
        end
    end, { kind = "primary" })
    f.esNext:SetPoint("RIGHT", f, "BOTTOMRIGHT", -PAD, FOOTER / 2)

    f.esBack = UI.Button(f, "Back", function()
        Welcome.ShowStep(math.max(1, state.step - 1))
    end)
    f.esBack:SetPoint("RIGHT", f.esNext, "LEFT", -10, 0)
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- Repaints the current step's controls from state.
function Welcome.Refresh()
    if not frame or not state then return end
    refreshStep1(steps[1])
    refreshStep2(steps[2])
    refreshStep3(steps[3])
    frame.esStepText:SetText(string.format("Step %d of 3", state.step))
    frame.esBack:SetShown(state.step > 1)
    frame.esNext:SetLabel(state.step == 3 and "Open EmberSoul Coffers" or "Next")
    frame.esNext:SetEnabled(state.step < 3 or marketReady())
    paintPips(Theme.Get())
end

-- Moves to step n (1-3) with the step entrance.
function Welcome.ShowStep(n)
    if not frame or not state then return end
    state.step = math.max(1, math.min(3, n))
    for i = 1, 3 do
        if i ~= state.step then steps[i]:Hide() end
    end
    Welcome.Refresh()
    UI.FadeIn(steps[state.step], { dy = 6 })
end

-- Opens the setup window at step (default 1). Choices start from what is
-- saved (EmberSoul, EmberSoul Coffers and the region on a first run).
function Welcome.Open(step)
    if ns.dead then return ns.DeadNotice() end
    if not Data.ready then return end
    -- A window that is fading out counts as closed (FadeIn stops the fade).
    local wasShown = frame and frame:IsShown()
        and not (frame.esFadeOut and frame.esFadeOut:IsPlaying())
    if not wasShown then
        state = freshState()
        finished = false
    end
    if not frame then build() end
    preview()
    Welcome.ShowStep(tonumber(step) or state.step)
    if not wasShown then UI.FadeIn(frame) end
end

-- Closes without saving (the preview is dropped in OnHide).
function Welcome.Close()
    if frame and frame:IsShown() then UI.FadeOut(frame) end
end

function Welcome.IsShown()
    return frame ~= nil and frame:IsShown()
end

-- First run: open at login until setup is done.
ns.Listen("PlayerReady", function()
    if Data.db and not Data.db.setup.done then Welcome.Open(1) end
end, "welcome login")

---------------------------------------------------------------------------
-- Probe
---------------------------------------------------------------------------

ns.Probe.Register("welcome", function(add)
    local db = Data.db
    add("setup done: %s, market: %s, built: %s, shown: %s",
        tostring(db and db.setup.done), tostring(Data.MarketKey()),
        tostring(frame ~= nil), tostring(Welcome.IsShown()))
    local guess = Data.SuggestMarket()
    add("region suggested: %s, DaylightUI AH module: %s (T1)", tostring(guess.region), tostring(daylightOn()))
    local cc = classColour()
    add("class colour for 'My class colour': %s", cc and Theme.HexOf(cc) or "none")
end)
