-- EmberSoul Coffers: theme tokens (GPL-3.0, see Core.lua).
--
-- Every colour, font, size and motion value our frames use is a token in
-- ns.Theme.tokens. Widgets read tokens when they paint and repaint when the
-- theme changes, so a scheme change, the Welcome preview or another addon's
-- override recolours everything live.
--
-- Layers, in order:
--   1. the brand kit (Nick's EmberSoul UI palette, Cinzel + Inter fonts),
--   2. the player's look (scheme, buttons, custom stops, gradient direction
--      and strength, opacity, corners, motion, fonts, font size, scale;
--      set on the Appearance page),
--   3. overrides from other addons (EmberSoulCoffersAPI.Theme.SetOverride),
--      in the order each source first called.
-- Derived tokens (text on coloured buttons, hover tints) are worked out after
-- the overrides, unless an override sets them itself.
-- Theme.PaintEdge / Theme.PaintWash paint the window's top edge and its
-- content wash from gradDir and washAlpha (UI/Window.lua calls them).

local ADDON, ns = ...
local Theme = ns.Theme

local MEDIA = "Interface\\AddOns\\" .. ADDON .. "\\Media\\"
Theme.MEDIA = MEDIA
Theme.FONT_HEAD = MEDIA .. "Fonts\\Cinzel.ttf"
Theme.FONT_BODY = MEDIA .. "Fonts\\Inter.ttf"
Theme.EMBLEM_TGA = MEDIA .. "emblem-64.tga"
Theme.EMBLEM_PNG = MEDIA .. "emblem-64.png"
Theme.LOGO = MEDIA .. "logo.png"
-- Our own shape art (white, alpha = coverage), drawn tinted.
Theme.SHAPES = MEDIA .. "Shapes\\"
-- A white disc (32 px), used tinted for dots, radio dots and coin markers.
Theme.CIRCLE = Theme.SHAPES .. "disc.tga"
-- A 1-unit ring for a 14-unit circle (radio buttons).
Theme.RING = Theme.SHAPES .. "ring-7.tga"
-- Corner quadrants (corner-fill-R / corner-ring-R) exist for every whole
-- radius R in this range, in UI units.
Theme.RADIUS_MIN, Theme.RADIUS_MAX = 2, 16

---------------------------------------------------------------------------
-- Colour helpers. A colour is { r =, g =, b =, a = } with 0-1 channels.
---------------------------------------------------------------------------

local function hexColor(s, a)
    s = tostring(s):gsub("#", "")
    if not s:match("^%x%x%x%x%x%x$") then return nil end
    return {
        r = tonumber(s:sub(1, 2), 16) / 255,
        g = tonumber(s:sub(3, 4), 16) / 255,
        b = tonumber(s:sub(5, 6), 16) / 255,
        a = a or 1,
    }
end
Theme.HexColor = hexColor

local function rgb(r, g, b, a)
    return { r = r, g = g, b = b, a = a or 1 }
end

-- Mixes two colours: t = 0 gives a, t = 1 gives b.
local function mix(a, b, t)
    return rgb(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, a.a or 1)
end
Theme.Mix = mix

-- Relative luminance (sRGB), as the mockups use.
local function lum(c)
    local function ch(u)
        if u <= 0.03928 then return u / 12.92 end
        return ((u + 0.055) / 1.055) ^ 2.4
    end
    return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b)
end
Theme.Luminance = lum

-- The brand palette (from the EmberSoul UI kit and the approved mockups).
local B = {
    bg0 = hexColor("#09070B"), bgHi = hexColor("#241A2B"), bg = hexColor("#100C14"),
    sunk = hexColor("#0C090F"), panel = hexColor("#1B1422"), raised = hexColor("#271C30"),
    hover = hexColor("#231A2B"), line = hexColor("#2B2032"), border = hexColor("#49334F"),
    border2 = hexColor("#654870"), text = hexColor("#F3E5D8"), text2 = hexColor("#DCCDD2"),
    muted = hexColor("#B6A5BC"), ember = hexColor("#F36A24"), emberHi = hexColor("#FFB54A"),
    soul = hexColor("#9461C2"), soulDark = hexColor("#583577"), ok = hexColor("#65B88A"),
    warn = hexColor("#FFB54A"), bad = hexColor("#E65B59"), gold = hexColor("#E9C46A"),
    silver = hexColor("#C3C9D4"), copper = hexColor("#C98A55"), dark = hexColor("#160E14"),
    ivory = hexColor("#FFF6EE"), white = hexColor("#FFFFFF"),
}
Theme.BRAND = B

-- Dark or ivory text for a coloured background, chosen by brightness, so
-- Priest white and Rogue yellow buttons stay readable.
local function onColor(c)
    if lum(c) > 0.28 then return B.dark end
    return B.ivory
end
Theme.OnColor = onColor

-- Every token that holds a colour (overrides for these are normalised).
local COLOR_TOKENS = {
    "bg0", "bgHi", "bg", "sunk", "panel", "raised", "hover", "row", "rowHover", "line",
    "border", "border2", "text", "text2", "textDim", "highlight", "highlight2", "highlightHi",
    "onHighlight", "accentA", "accentB", "action", "actionHi", "onAction", "good", "warn",
    "bad", "gold", "silver", "copper", "ember", "emberHi", "soul", "soulDark", "dark", "ivory",
}
local IS_COLOR = {}
for _, k in ipairs(COLOR_TOKENS) do IS_COLOR[k] = true end
Theme.COLOR_TOKENS = COLOR_TOKENS

-- Corner radii by look.corner, in UI units: the window, cards and panels,
-- controls (buttons, inputs, dropdowns, popovers) and small things (tags,
-- row highlights). Pill-shaped things (chips, segmented controls, status
-- pills) are fully round: radiusPill only caps them (half their height wins).
local RADII = {
    sharp = { window = 0, card = 0, control = 0, small = 0, pill = 0 },
    soft = { window = 10, card = 8, control = 6, small = 4, pill = 99 },
    round = { window = 14, card = 12, control = 8, small = 6, pill = 99 },
}

-- Motion levels (plan section 4). Seconds and pixels.
local MOTION = {
    off = { fadeIn = 0, fadeOut = 0, slideDist = 0, slideTime = 0 },
    subtle = { fadeIn = 0.12, fadeOut = 0.12, slideDist = 4, slideTime = 0.12 },
    full = { fadeIn = 0.18, fadeOut = 0.14, slideDist = 10, slideTime = 0.22 },
}

-- Gradient directions (plan decision 3): the window's top edge and the
-- content wash run accentA -> accentB this way. Looks saved before 0.3.0
-- hold "HORIZONTAL" (read as RIGHT) or "VERTICAL" (read as DOWN).
local DIRS = { RIGHT = "RIGHT", LEFT = "LEFT", DOWN = "DOWN", UP = "UP",
               HORIZONTAL = "RIGHT", VERTICAL = "DOWN" }

-- A look's dir as RIGHT / LEFT / DOWN / UP (RIGHT when unknown).
local function normalDir(dir)
    return DIRS[dir] or "RIGHT"
end
Theme.NormalDir = normalDir

-- The content wash at full gradient strength (100): its alpha at the
-- accentA end; the accentB end fades to WASH_FADE of that.
local WASH_MAX = 0.18
local WASH_FADE = 0.25

-- Font size offsets from tokens.fontSize, by role. Heading roles use
-- tokens.fontHead (Cinzel), the rest tokens.fontBody (Inter).
Theme.ROLE_OFFSET = { body = 0, number = 0, small = -1, label = -2, head = 2, title = 6, big = 9 }
Theme.HEAD_ROLES = { head = true, title = true }

---------------------------------------------------------------------------
-- Building the tokens
---------------------------------------------------------------------------

local overrides = {}       -- source -> normalised table
local overrideOrder = {}   -- sources, first call first
local preview = nil        -- look fields Welcome previews without saving
local classColorCache = nil

local function classColor()
    local _, classFile = UnitClass("player")
    if not classFile or ns.IsSecret(classFile) then return nil end
    local c = C_ClassColor and C_ClassColor.GetClassColor(classFile)
    if c and c.r then return rgb(c.r, c.g, c.b, 1) end
    return nil
end

local function stop(t, fallback)
    if type(t) == "table" and t[1] then return rgb(t[1], t[2] or 0, t[3] or 0, 1) end
    return fallback
end

-- The look being shown: saved look, with Welcome's preview on top.
local function currentLook()
    local look = (ns.Data.ready and ns.Data.Look()) or ns.Data.LOOK_DEFAULTS
    if not preview then return look end
    local merged = {}
    for k, v in pairs(look) do merged[k] = v end
    for k, v in pairs(preview) do merged[k] = v end
    return merged
end

-- The game's own font, used for the "Game font" choice and as the fallback
-- when one of our font files fails to load.
local function gameFont()
    return STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
end

local function build()
    local look = currentLook()
    local t = {}

    -- Brand surfaces and text (every scheme keeps them).
    t.bg0, t.bgHi, t.bg, t.sunk = B.bg0, B.bgHi, B.bg, B.sunk
    t.panel, t.raised, t.hover = B.panel, B.raised, B.hover
    t.row, t.rowHover = B.panel, B.hover
    t.line, t.border, t.border2 = B.line, B.border, B.border2
    t.text, t.text2, t.textDim = B.text, B.text2, B.muted
    t.good, t.warn, t.bad = B.ok, B.warn, B.bad
    t.gold, t.silver, t.copper = B.gold, B.silver, B.copper
    t.ember, t.emberHi, t.soul, t.soulDark = B.ember, B.emberHi, B.soul, B.soulDark
    t.dark, t.ivory = B.dark, B.ivory

    -- Scheme: highlight, top-edge stops, action buttons.
    local scheme = look.scheme
    t.scheme = scheme
    t.buttons = look.buttons
    t.action, t.actionHi = B.ember, B.emberHi
    if scheme == "class" then
        classColorCache = classColor()
        local cc = classColorCache or B.soul
        t.highlight, t.highlight2 = cc, B.soul
        t.accentA, t.accentB = cc, B.soul
        t.bgHi = mix(B.bgHi, cc, 0.10)
        if look.buttons == "class" then
            t.action, t.actionHi = cc, mix(cc, B.white, 0.25)
        end
    elseif scheme == "custom" then
        local a = stop(look.a, B.ember)
        local b = stop(look.b, B.soul)
        t.highlight, t.highlight2 = b, mix(b, B.soulDark, 0.5)
        t.accentA, t.accentB = a, b
        if look.buttons == "class" then
            t.action, t.actionHi = a, mix(a, B.white, 0.25)
        end
    else
        t.scheme = "embersoul"
        t.highlight, t.highlight2 = B.soul, B.soulDark
        t.accentA, t.accentB = B.ember, B.soul
    end

    -- Look numbers.
    t.bgAlpha = math.max(0, math.min(1, (tonumber(look.opacity) or 95) / 100))
    t.gradStrength = math.max(0, math.min(1, (tonumber(look.strength) or 60) / 100))
    t.gradDir = normalDir(look.dir)
    -- The content wash: none at strength 0, WASH_MAX at 100.
    t.washAlpha = t.gradStrength * WASH_MAX
    t.corner = RADII[look.corner] and look.corner or "soft"
    local rad = RADII[t.corner]
    t.radiusWindow, t.radiusCard, t.radiusControl = rad.window, rad.card, rad.control
    t.radiusSmall, t.radiusPill = rad.small, rad.pill
    t.scale = tonumber(look.scale) or 1

    -- Fonts: tokens so another addon (Nick's EmberSoul UI) can swap them.
    -- The look picks "brand" (Cinzel / Inter) or "game"; an API override
    -- from a UI addon is applied after this and still wins.
    t.fontHead = (look.fontHead == "game") and gameFont() or Theme.FONT_HEAD
    t.fontBody = (look.fontBody == "game") and gameFont() or Theme.FONT_BODY
    t.fontHeadFlags = ""
    t.fontBodyFlags = ""
    t.fontSize = tonumber(look.fontSize) or 13
    t.fontShadow = true

    -- Motion.
    local m = MOTION[look.motion] or MOTION.full
    t.motion = MOTION[look.motion] and look.motion or "full"
    t.fadeIn, t.fadeOut, t.slideDist, t.slideTime = m.fadeIn, m.fadeOut, m.slideDist, m.slideTime

    -- Sizes (UI units).
    t.rowHeight = 30
    t.buttonHeight = 28
    t.controlHeight = 24
    t.pad = 12
    t.gap = 8

    -- Art and money style ("dots" like the mockups, "letters", "plain").
    t.emblem = Theme.EMBLEM_TGA
    t.logo = Theme.LOGO
    t.moneyStyle = "dots"

    -- Other addons' overrides.
    local set = {}
    for _, source in ipairs(overrideOrder) do
        local o = overrides[source]
        if o then
            for k, v in pairs(o) do
                t[k] = v
                set[k] = true
            end
        end
    end

    -- Derived tokens, unless an override set them.
    if not set.highlightHi then t.highlightHi = mix(t.highlight, B.white, 0.35) end
    if not set.onHighlight then t.onHighlight = onColor(t.highlight) end
    if not set.onAction then t.onAction = onColor(mix(t.action, t.actionHi, 0.5)) end
    return t
end

Theme.tokens = build()

-- The live token table. Read it at paint time; do not modify it.
function Theme.Get()
    return Theme.tokens
end

-- A deep copy (for other addons).
function Theme.GetCopy()
    local out = {}
    for k, v in pairs(Theme.tokens) do
        if type(v) == "table" then
            out[k] = { r = v.r, g = v.g, b = v.b, a = v.a }
        else
            out[k] = v
        end
    end
    return out
end

---------------------------------------------------------------------------
-- Repaint registry. Widgets register a paint function once; it runs now
-- and on every theme change. Weak keys: released frames drop out.
---------------------------------------------------------------------------

local painted = setmetatable({}, { __mode = "k" })

-- paint(obj, tokens). Runs immediately and on every theme change.
function Theme.Register(obj, paint)
    painted[obj] = paint
    paint(obj, Theme.tokens)
end

function Theme.Unregister(obj)
    painted[obj] = nil
end

-- Rebuilds the tokens, repaints every widget, then fires ThemeChanged.
function Theme.Refresh()
    Theme.tokens = build()
    local t = Theme.tokens
    for obj, paint in pairs(painted) do
        paint(obj, t)
    end
    ns.Fire("ThemeChanged", t)
end
Theme.Repaint = Theme.Refresh

-- A live recolour from look fields shown but not saved (Welcome's scheme
-- step, Appearance's import preview).
function Theme.SetPreview(fields)
    preview = fields
    Theme.Refresh()
end

function Theme.ClearPreview()
    if not preview then return end
    preview = nil
    Theme.Refresh()
end

-- True while SetPreview fields are on screen.
function Theme.IsPreviewing()
    return preview ~= nil
end

---------------------------------------------------------------------------
-- Overrides from other addons
---------------------------------------------------------------------------

local function normaliseColor(v)
    if type(v) == "string" then return hexColor(v) end
    if type(v) == "table" then
        local r, g, b, a = v.r or v[1], v.g or v[2], v.b or v[3], v.a or v[4] or 1
        if type(r) == "number" and type(g) == "number" and type(b) == "number" then
            return rgb(r, g, b, a)
        end
    end
    return nil
end

-- Returns true, ignoredKeys (array; empty when all were used).
function Theme.SetOverride(source, tbl)
    local base = build()
    local clean, ignored = {}, {}
    for k, v in pairs(tbl) do
        if IS_COLOR[k] then
            local c = normaliseColor(v)
            if c then clean[k] = c else ignored[#ignored + 1] = tostring(k) end
        elseif base[k] ~= nil and type(base[k]) == type(v) then
            clean[k] = v
        else
            ignored[#ignored + 1] = tostring(k)
        end
    end
    if not overrides[source] then overrideOrder[#overrideOrder + 1] = source end
    overrides[source] = clean
    Theme.Refresh()
    return true, ignored
end

function Theme.ClearOverride(source)
    if not overrides[source] then return false end
    overrides[source] = nil
    for i = #overrideOrder, 1, -1 do
        if overrideOrder[i] == source then table.remove(overrideOrder, i) end
    end
    Theme.Refresh()
    return true
end

---------------------------------------------------------------------------
-- Paint helpers
---------------------------------------------------------------------------

-- Accepts a token name or a colour table.
local function resolve(c)
    if type(c) == "string" then return Theme.tokens[c] or B.text end
    return c or B.text
end
Theme.Resolve = resolve

-- r, g, b, a of a token or colour; alpha multiplies the colour's own alpha.
function Theme.Color(c, alpha)
    c = resolve(c)
    return c.r, c.g, c.b, (c.a or 1) * (alpha or 1)
end

-- Solid fill on a texture.
function Theme.Fill(tex, c, alpha)
    tex:SetColorTexture(Theme.Color(c, alpha))
end

-- Text colour on a font string (or edit box).
function Theme.TextColor(fs, c, alpha)
    fs:SetTextColor(Theme.Color(c, alpha))
end

-- "ffRRGGBB" for |c codes.
function Theme.HexOf(c)
    c = resolve(c)
    return string.format("ff%02x%02x%02x", math.floor(c.r * 255 + 0.5),
        math.floor(c.g * 255 + 0.5), math.floor(c.b * 255 + 0.5))
end

-- Wraps text in a colour code.
function Theme.Wrap(text, c)
    return "|c" .. Theme.HexOf(c) .. tostring(text) .. "|r"
end

Theme.gradientOK = nil -- false once SetGradient has failed (T15)

-- Two-stop gradient on a texture. dir: "RIGHT" (c1 left -> c2 right),
-- "LEFT", "DOWN" (c1 top -> c2 bottom), "UP". The plan's "HORIZONTAL" means
-- RIGHT and "VERTICAL" means DOWN. alpha1/alpha2 default to the colours' own.
-- Texture:SetGradient(orientation, minColor, maxColor) with ColorMixin stops
-- (SimpleTextureBaseAPIDocumentation.lua:439). UNVERIFIED (T15): for VERTICAL, minColor is the
-- bottom (checked in game by T15). Falls back to a flat c1 fill.
function Theme.Gradient(tex, dir, c1, c2, alpha1, alpha2)
    c1, c2 = resolve(c1), resolve(c2)
    local a1 = (alpha1 or 1) * (c1.a or 1)
    local a2 = (alpha2 or 1) * (c2.a or 1)
    local orient, minC, minA, maxC, maxA
    if dir == "LEFT" then
        orient, minC, minA, maxC, maxA = "HORIZONTAL", c2, a2, c1, a1
    elseif dir == "DOWN" or dir == "VERTICAL" then
        orient, minC, minA, maxC, maxA = "VERTICAL", c2, a2, c1, a1
    elseif dir == "UP" then
        orient, minC, minA, maxC, maxA = "VERTICAL", c1, a1, c2, a2
    else
        orient, minC, minA, maxC, maxA = "HORIZONTAL", c1, a1, c2, a2
    end
    if Theme.gradientOK ~= false then
        tex:SetColorTexture(1, 1, 1, 1)
        local ok = pcall(tex.SetGradient, tex, orient,
            CreateColor(minC.r, minC.g, minC.b, minA), CreateColor(maxC.r, maxC.g, maxC.b, maxA))
        if ok then
            Theme.gradientOK = true
            return true
        end
        Theme.gradientOK = false
    end
    tex:SetColorTexture(c1.r, c1.g, c1.b, a1)
    return false
end

-- The window's top edge: accentA -> accentB along the horizontal part of
-- the look's direction (LEFT runs right to left; RIGHT, DOWN and UP run
-- left to right, as a 2-px line has no vertical part). Safe any time.
function Theme.PaintEdge(tex)
    if type(tex) ~= "table" or type(tex.SetColorTexture) ~= "function" then return false end
    local t = Theme.tokens
    local dir = (normalDir(t.gradDir) == "LEFT") and "LEFT" or "RIGHT"
    return Theme.Gradient(tex, dir, t.accentA, t.accentB)
end

-- The content wash: accentA -> accentB along the look's direction at
-- tokens.washAlpha, fading towards the accentB end. Clear (alpha 0) when the
-- gradient strength is 0. Safe any time.
function Theme.PaintWash(tex)
    if type(tex) ~= "table" or type(tex.SetColorTexture) ~= "function" then return false end
    local t = Theme.tokens
    local a = tonumber(t.washAlpha) or 0
    if a <= 0 then
        tex:SetColorTexture(0, 0, 0, 0)
        return false
    end
    a = math.min(1, a)
    return Theme.Gradient(tex, normalDir(t.gradDir), t.accentA, t.accentB, a, a * WASH_FADE)
end

---------------------------------------------------------------------------
-- Fonts. Cinzel and Inter are variable fonts; how WoW renders their weight
-- UNVERIFIED (T15): SetFont is pcall-checked and the game font is the fallback.
---------------------------------------------------------------------------

Theme.fontStatus = {} -- file -> true (loaded) / false (failed, game font used)

Theme.GameFont = gameFont -- defined above build()

-- Sets a font string's (or edit box's) font for a role: "body", "number",
-- "small", "label", "head", "title", "big". size: absolute size, or nil for
-- tokens.fontSize + the role's offset. Returns true if our font loaded.
function Theme.ApplyFont(fs, role, size)
    local t = Theme.tokens
    role = role or "body"
    local head = Theme.HEAD_ROLES[role]
    local file = head and t.fontHead or t.fontBody
    local flags = (head and t.fontHeadFlags or t.fontBodyFlags) or ""
    size = math.max(6, math.floor((size or (t.fontSize + (Theme.ROLE_OFFSET[role] or 0))) + 0.5))
    local loaded = false
    if Theme.fontStatus[file] ~= false then
        local ok, result = pcall(fs.SetFont, fs, file, size, flags)
        if ok and result ~= false then
            Theme.fontStatus[file] = true
            loaded = true
        else
            Theme.fontStatus[file] = false
        end
    end
    if not loaded then
        pcall(fs.SetFont, fs, gameFont(), size, flags)
    end
    if t.fontShadow then
        fs:SetShadowOffset(1, -1)
        fs:SetShadowColor(0, 0, 0, 0.6)
    else
        fs:SetShadowOffset(0, 0)
    end
    return loaded
end

-- Sets the emblem on a texture: TGA first, then PNG. Returns the file used.
function Theme.SetEmblem(tex)
    local t = Theme.tokens
    local ok = tex:SetTexture(t.emblem)
    if ok ~= false then return t.emblem end
    tex:SetTexture(Theme.EMBLEM_PNG)
    return Theme.EMBLEM_PNG
end

---------------------------------------------------------------------------
-- Keep the tokens current
---------------------------------------------------------------------------

ns.Listen("DataReady", function() Theme.Refresh() end, "Theme data")
ns.Listen("PlayerReady", function() Theme.Refresh() end, "Theme player")
ns.Listen("LookChanged", function() Theme.Refresh() end, "Theme look")
ns.Listen("MarketChanged", function() Theme.Refresh() end, "Theme market")

---------------------------------------------------------------------------
-- Probe: fonts, emblem files, gradient with alpha, class colour (T15).
---------------------------------------------------------------------------

ns.Probe.Register("theme", function(add)
    local t = Theme.tokens
    add("scheme %s, buttons %s, class colour: %s, motion %s, font size %s",
        tostring(t.scheme), tostring(t.buttons),
        classColorCache and Theme.HexOf(classColorCache) or "n/a", tostring(t.motion), tostring(t.fontSize))
    local f = CreateFrame("Frame")
    f:Hide()
    local fs = f:CreateFontString(nil, "OVERLAY")
    for _, file in ipairs({ Theme.FONT_HEAD, Theme.FONT_BODY }) do
        local ok, result = pcall(fs.SetFont, fs, file, 13, "")
        local got = fs:GetFont()
        add("font %s: SetFont ok=%s result=%s GetFont=%s", file:match("[^\\]+$"),
            tostring(ok), tostring(result), tostring(got and got:match("[^\\]+$")))
    end
    add("fonts in use: head %s, body %s (look at the window: is Cinzel semibold or thin?)",
        tostring(Theme.fontStatus[t.fontHead]), tostring(Theme.fontStatus[t.fontBody]))
    local tex = f:CreateTexture(nil, "ARTWORK")
    add("emblem TGA SetTexture: %s", tostring(tex:SetTexture(Theme.EMBLEM_TGA)))
    add("emblem PNG SetTexture: %s", tostring(tex:SetTexture(Theme.EMBLEM_PNG)))
    add("logo PNG SetTexture: %s", tostring(tex:SetTexture(Theme.LOGO)))
    local ok, err = pcall(tex.SetGradient, tex, "HORIZONTAL", CreateColor(1, 0, 0, 0.2), CreateColor(0, 0, 1, 0.9))
    add("gradient with alpha: %s%s (T15)", tostring(ok), ok and "" or (" " .. tostring(err)))
end)
