-- EmberSoul Coffers: the shared widget kit (GPL-3.0, see Core.lua).
--
-- Every page builds from these pieces. Each widget paints itself from the
-- theme tokens (ns.Theme) and registers with Theme.Register, so it repaints
-- on every theme change. No widget does per-frame work: hover, press and
-- scroll are all event-driven; fades and slides use AnimationGroups.
--
-- All script handlers here run through ns.Guard. Callbacks you pass in
-- (onClick, onChange, ...) are called from inside those guarded handlers,
-- so a restricted AH call placed directly in an onClick runs inside the
-- click (one call per press).
--
-- Method names never reuse a native widget method (SetText, SetValue on a
-- Slider, ...): ours are SetLabel, SetOn, SetValue on plain Frames, etc.

local ADDON, ns = ...
local UI = ns.UI
local Theme = ns.Theme
local G = ns.Guard

local function T() return Theme.tokens end

-- frame:SetScript through the fail-safe.
local function script(frame, name, fn, where)
    frame:SetScript(name, G(fn, where or name))
end
UI.Script = script

---------------------------------------------------------------------------
-- Backdrop: a fill and four 1-pixel edges, painted from tokens.
---------------------------------------------------------------------------

local function onePixel(tex, horizontal)
    if PixelUtil then
        if horizontal then PixelUtil.SetHeight(tex, 1, 1) else PixelUtil.SetWidth(tex, 1, 1) end
    elseif horizontal then
        tex:SetHeight(1)
    else
        tex:SetWidth(1)
    end
end

-- Adds frame.esBg and frame.esEdges (TOP/BOTTOM/LEFT/RIGHT). Idempotent.
function UI.Backdrop(frame)
    if frame.esBg then return frame end
    local bg = frame:CreateTexture(nil, "BACKGROUND", nil, -8)
    bg:SetAllPoints()
    frame.esBg = bg
    local e = {}
    e.TOP = frame:CreateTexture(nil, "BORDER", nil, 7)
    e.TOP:SetPoint("TOPLEFT")
    e.TOP:SetPoint("TOPRIGHT")
    onePixel(e.TOP, true)
    e.BOTTOM = frame:CreateTexture(nil, "BORDER", nil, 7)
    e.BOTTOM:SetPoint("BOTTOMLEFT")
    e.BOTTOM:SetPoint("BOTTOMRIGHT")
    onePixel(e.BOTTOM, true)
    e.LEFT = frame:CreateTexture(nil, "BORDER", nil, 7)
    e.LEFT:SetPoint("TOPLEFT")
    e.LEFT:SetPoint("BOTTOMLEFT")
    onePixel(e.LEFT, false)
    e.RIGHT = frame:CreateTexture(nil, "BORDER", nil, 7)
    e.RIGHT:SetPoint("TOPRIGHT")
    e.RIGHT:SetPoint("BOTTOMRIGHT")
    onePixel(e.RIGHT, false)
    frame.esEdges = e
    return frame
end

-- bg / border: token name, colour table, or nil to hide.
function UI.PaintBackdrop(frame, bg, bgAlpha, border, borderAlpha)
    if bg then
        Theme.Fill(frame.esBg, bg, bgAlpha)
        frame.esBg:Show()
    else
        frame.esBg:Hide()
    end
    for _, edge in pairs(frame.esEdges) do
        if border then
            Theme.Fill(edge, border, borderAlpha)
            edge:Show()
        else
            edge:Hide()
        end
    end
end

---------------------------------------------------------------------------
-- Tooltips (every icon-only button gets one)
---------------------------------------------------------------------------

-- title / body: strings, or functions returning them (called on hover).
function UI.AttachTooltip(frame, title, body, anchor)
    frame.esTipTitle, frame.esTipBody, frame.esTipAnchor = title, body, anchor
    if frame.esTipHooked then return end
    frame.esTipHooked = true
    frame:HookScript("OnEnter", G(function(self)
        local tt = self.esTipTitle
        if type(tt) == "function" then tt = tt(self) end
        if not tt then return end
        local bd = self.esTipBody
        if type(bd) == "function" then bd = bd(self) end
        GameTooltip:SetOwner(self, self.esTipAnchor or "ANCHOR_RIGHT")
        GameTooltip:SetText(tostring(tt), Theme.Color("text"))
        if bd and bd ~= "" then
            local r, g, b = Theme.Color("textDim")
            GameTooltip:AddLine(tostring(bd), r, g, b, true)
        end
        GameTooltip:Show()
    end, "tooltip"))
    frame:HookScript("OnLeave", G(function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "tooltip"))
end

-- Shows a font string's full text in a tooltip while the mouse is over
-- `owner`, but only when the text is cut off (fontString:IsTruncated()).
-- owner must already take the mouse (a Button, a row, or a frame with
-- EnableMouse); this does not enable it, so it never steals clicks.
-- Several font strings may share one owner: their texts are listed in order.
-- If something else already put up a tooltip for the owner in its own
-- OnEnter (an item tooltip on a row), that one is left alone.
-- opts: { anchor (default "ANCHOR_RIGHT") }.
function UI.TruncTooltip(fontString, owner, opts)
    owner = owner or fontString:GetParent()
    owner.esTruncList = owner.esTruncList or {}
    owner.esTruncSet = owner.esTruncSet or {}
    if opts and opts.anchor then owner.esTruncAnchor = opts.anchor end
    -- Safe to call again for the same font string (e.g. from updateRow).
    if not owner.esTruncSet[fontString] then
        owner.esTruncSet[fontString] = true
        table.insert(owner.esTruncList, fontString)
    end
    if owner.esTruncHooked then return end
    owner.esTruncHooked = true
    owner:HookScript("OnEnter", G(function(self)
        if GameTooltip:IsShown() and GameTooltip:GetOwner() == self then return end
        local shown = false
        for _, fs in ipairs(self.esTruncList) do
            if fs:IsShown() and fs:IsTruncated() then
                local text = fs:GetText()
                if text and text ~= "" then
                    if not shown then
                        GameTooltip:SetOwner(self, self.esTruncAnchor or "ANCHOR_RIGHT")
                        GameTooltip:SetText(text, Theme.Color("text"))
                        shown = true
                    else
                        local r, g, b = Theme.Color("text")
                        GameTooltip:AddLine(text, r, g, b, true)
                    end
                end
            end
        end
        if shown then
            self.esTruncTip = true
            GameTooltip:Show()
        end
    end, "trunc tooltip"))
    owner:HookScript("OnLeave", G(function(self)
        if self.esTruncTip and GameTooltip:GetOwner() == self then GameTooltip:Hide() end
        self.esTruncTip = nil
    end, "trunc tooltip"))
end

---------------------------------------------------------------------------
-- Text
---------------------------------------------------------------------------

-- A font string styled by role ("body", "number", "small", "label", "head",
-- "title", "big") and colour token. opts: { text, justify, justifyV, wrap,
-- size, layer }. Restyle later with UI.SetTextStyle.
function UI.Text(parent, role, color, opts)
    opts = opts or {}
    local fs = parent:CreateFontString(nil, opts.layer or "OVERLAY")
    fs.esRole = role or "body"
    fs.esColor = color or "text"
    fs.esSize = opts.size
    Theme.Register(fs, function(self)
        Theme.ApplyFont(self, self.esRole, self.esSize)
        Theme.TextColor(self, self.esColor)
    end)
    fs:SetJustifyH(opts.justify or "LEFT")
    fs:SetJustifyV(opts.justifyV or "MIDDLE")
    fs:SetWordWrap(opts.wrap and true or false)
    if opts.text then fs:SetText(opts.text) end
    return fs
end

function UI.SetTextStyle(fs, role, color, size)
    if role then fs.esRole = role end
    if color then fs.esColor = color end
    if size then fs.esSize = size end
    Theme.ApplyFont(fs, fs.esRole, fs.esSize)
    Theme.TextColor(fs, fs.esColor)
end

-- Small upper-case muted label (the mockups' .lbl).
function UI.Label(parent, text, opts)
    opts = opts or {}
    opts.text = text and string.upper(text) or nil
    return UI.Text(parent, "label", opts.color or "textDim", opts)
end

---------------------------------------------------------------------------
-- Drawn glyphs (lines, no art): "close", "plus", "minus", "check",
-- "chevronDown", "chevronUp", "chevronLeft", "chevronRight".
---------------------------------------------------------------------------

local GLYPHS = {
    close = { { -0.5, -0.5, 0.5, 0.5 }, { -0.5, 0.5, 0.5, -0.5 } },
    plus = { { -0.5, 0, 0.5, 0 }, { 0, -0.5, 0, 0.5 } },
    minus = { { -0.5, 0, 0.5, 0 } },
    check = { { -0.5, 0, -0.15, -0.38 }, { -0.15, -0.38, 0.5, 0.42 } },
    chevronDown = { { -0.5, 0.25, 0, -0.25 }, { 0, -0.25, 0.5, 0.25 } },
    chevronUp = { { -0.5, -0.25, 0, 0.25 }, { 0, 0.25, 0.5, -0.25 } },
    chevronLeft = { { 0.25, 0.5, -0.25, 0 }, { -0.25, 0, 0.25, -0.5 } },
    chevronRight = { { -0.25, 0.5, 0.25, 0 }, { 0.25, 0, -0.25, -0.5 } },
}
UI.GLYPHS = GLYPHS

-- Returns a small frame drawing the glyph. :SetGlyph(kind), :SetGlyphColor(token|colour, alpha).
function UI.Glyph(parent, kind, size, thickness)
    local f = CreateFrame("Frame", nil, parent)
    f:SetSize(size or 10, size or 10)
    f.esLines = {}
    f.esThickness = thickness or 1.5
    function f:SetGlyph(k)
        local segs = GLYPHS[k] or GLYPHS.close
        local s = self:GetWidth()
        for i = 1, math.max(#segs, #self.esLines) do
            local line = self.esLines[i]
            if segs[i] then
                if not line then
                    line = self:CreateLine(nil, "OVERLAY")
                    self.esLines[i] = line
                end
                local seg = segs[i]
                line:SetThickness(self.esThickness)
                line:SetStartPoint("CENTER", self, seg[1] * s, seg[2] * s)
                line:SetEndPoint("CENTER", self, seg[3] * s, seg[4] * s)
                line:Show()
            elseif line then
                line:Hide()
            end
        end
        self.esKind = k
        if self.esColor then self:SetGlyphColor(self.esColor, self.esAlpha) end
    end
    function f:SetGlyphColor(c, alpha)
        self.esColor, self.esAlpha = c, alpha
        for _, line in ipairs(self.esLines) do
            line:SetColorTexture(Theme.Color(c, alpha))
        end
    end
    f:SetGlyph(kind)
    return f
end

-- A tinted circle (dots, radio buttons).
-- UNVERIFIED (T15): the circle art is Blizzard's portrait mask used as a
-- plain texture; it is a built-in path, so a wrong look is visual only.
function UI.Dot(parent, size, color, layer)
    local tex = parent:CreateTexture(nil, layer or "ARTWORK")
    tex:SetTexture(Theme.CIRCLE)
    tex:SetSize(size, size)
    tex.esColor = color or "text"
    Theme.Register(tex, function(self)
        self:SetVertexColor(Theme.Color(self.esColor))
    end)
    return tex
end

---------------------------------------------------------------------------
-- Panel / card
---------------------------------------------------------------------------

-- opts: { bg = token (default "panel"), border = token or false (default "line"), alpha }
function UI.Panel(parent, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    UI.Backdrop(f)
    f.esBgToken = opts.bg or "panel"
    if opts.border == false then f.esBorderToken = nil else f.esBorderToken = opts.border or "line" end
    f.esAlpha = opts.alpha
    Theme.Register(f, function(self)
        UI.PaintBackdrop(self, self.esBgToken, self.esAlpha, self.esBorderToken, nil)
    end)
    return f
end

-- A 1-pixel rule. vertical = true for a vertical one.
function UI.Divider(parent, vertical, color)
    local tex = parent:CreateTexture(nil, "BORDER")
    onePixel(tex, not vertical)
    tex.esColor = color or "line"
    Theme.Register(tex, function(self) Theme.Fill(self, self.esColor) end)
    return tex
end

---------------------------------------------------------------------------
-- Buttons
---------------------------------------------------------------------------

local function paintButton(b, t)
    local hover = b.esHover and b:IsEnabled()
    local kind = b.esKind
    if kind == "primary" then
        Theme.Gradient(b.esBg, "RIGHT", t.action, t.actionHi)
        b.esBg:Show()
        for _, edge in pairs(b.esEdges) do edge:Hide() end
        b.esShine:SetShown(hover and true or false)
        b.esTextColor = "onAction"
    elseif kind == "ghost" then
        if hover then
            Theme.Fill(b.esBg, "raised")
            b.esBg:Show()
        else
            b.esBg:Hide()
        end
        for _, edge in pairs(b.esEdges) do edge:Hide() end
        b.esShine:Hide()
        b.esTextColor = hover and "text" or "textDim"
    elseif kind == "danger" then
        UI.PaintBackdrop(b, "raised", nil, "bad", hover and 1 or 0.6)
        b.esShine:Hide()
        b.esTextColor = "bad"
    else
        UI.PaintBackdrop(b, hover and "line" or "raised", nil, hover and "border2" or "border", nil)
        b.esShine:Hide()
        b.esTextColor = "text"
    end
    Theme.ApplyFont(b.esText, b.esRole or "body", b.esSize)
    Theme.TextColor(b.esText, b.esTextColor)
    if b.esGlyph then b.esGlyph:SetGlyphColor(b.esTextColor) end
    if b.esIcon and not b.esIconKeepColor then b.esIcon:SetVertexColor(Theme.Color(b.esTextColor)) end
    b:SetAlpha(b:IsEnabled() and 1 or 0.45)
    if b.esAutoWidth then b:SetWidth(b:esMeasure()) end
    if b.esLayout then b:esLayout() end
end

local function buttonBase(parent, opts)
    local b = CreateFrame("Button", opts.name, parent)
    b:RegisterForClicks("AnyUp")
    b:SetMotionScriptsWhileDisabled(true)
    UI.Backdrop(b)
    b.esShine = b:CreateTexture(nil, "ARTWORK")
    b.esShine:SetAllPoints()
    b.esShine:SetColorTexture(1, 1, 1, 0.08)
    b.esShine:Hide()
    b.esText = b:CreateFontString(nil, "OVERLAY")
    b.esText:SetWordWrap(false)
    b.esKind = opts.kind or "normal"
    b.esSize = opts.size
    b.esRole = opts.role
    b.esHover = false
    return b
end

local function hookButtonStates(b, paint)
    b:HookScript("OnEnter", G(function(self) self.esHover = true; paint(self, T()) end, "button enter"))
    b:HookScript("OnLeave", G(function(self) self.esHover = false; paint(self, T()) end, "button leave"))
    b:HookScript("OnEnable", G(function(self) paint(self, T()) end, "button enable"))
    b:HookScript("OnDisable", G(function(self) paint(self, T()) end, "button disable"))
end

-- A text button. kind: "normal" (default), "primary" (the ember action
-- button), "ghost" (no frame until hover), "danger".
-- opts: { kind, width, height, size, role, name (global name: key buttons
-- only, see UI.KeyButton), icon (file or atlas), atlas = true, tooltip, tooltipBody }.
-- onClick(self, mouseButton, down) runs guarded, directly inside the click.
-- Methods: :SetLabel(text), :SetKind(kind), :SetOnClick(fn).
function UI.Button(parent, text, onClick, opts)
    opts = opts or {}
    local b = buttonBase(parent, opts)
    b:SetHeight(opts.height or T().buttonHeight)
    if opts.icon then
        b.esIcon = b:CreateTexture(nil, "OVERLAY")
        b.esIcon:SetSize(14, 14)
        if opts.atlas then b.esIcon:SetAtlas(opts.icon) else b.esIcon:SetTexture(opts.icon) end
        b.esIconKeepColor = opts.iconKeepColor
    end
    b.esAutoWidth = not opts.width
    if opts.width then b:SetWidth(opts.width) end

    function b:esMeasure()
        local w = self.esText:GetUnboundedStringWidth() + 24
        if self.esIcon then w = w + 20 end
        return math.max(w, 28)
    end
    function b:esLayout()
        self.esText:ClearAllPoints()
        if self.esIcon then
            self.esIcon:ClearAllPoints()
            local tw = self.esText:GetUnboundedStringWidth()
            self.esIcon:SetPoint("CENTER", self, "CENTER", -(tw / 2) - 4, 0)
            self.esText:SetPoint("LEFT", self.esIcon, "RIGHT", 6, 0)
        else
            self.esText:SetPoint("LEFT", self, "LEFT", 8, 0)
            self.esText:SetPoint("RIGHT", self, "RIGHT", -8, 0)
            self.esText:SetJustifyH("CENTER")
        end
    end
    function b:SetLabel(label)
        self.esText:SetText(label or "")
        if self.esAutoWidth then self:SetWidth(self:esMeasure()) end
        self:esLayout()
    end
    function b:SetKind(kind)
        self.esKind = kind or "normal"
        paintButton(self, T())
    end
    function b:SetOnClick(fn)
        self.esOnClick = fn
    end
    b.esOnClick = onClick

    Theme.Register(b, paintButton)
    hookButtonStates(b, paintButton)
    script(b, "OnClick", function(self, mouseButton, down)
        if self.esOnClick then self.esOnClick(self, mouseButton, down) end
    end, "button click")
    if opts.tooltip then UI.AttachTooltip(b, opts.tooltip, opts.tooltipBody) end
    b:SetLabel(text)
    return b
end

-- Icon-only button. A tooltip title is required (accessibility rule).
-- icon: a file path, an atlas (opts.atlas = true) or a glyph (opts.glyph = true,
-- icon = "close" | "plus" | ...). opts: { size, iconSize, desc, kind = "ghost" | "normal" }.
-- Methods: :SetIcon(icon, atlas), :SetOnClick(fn).
function UI.IconButton(parent, icon, tooltip, onClick, opts)
    opts = opts or {}
    assert(tooltip, "UI.IconButton needs a tooltip")
    local b = buttonBase(parent, { kind = opts.kind or "ghost" })
    local size = opts.size or 28
    b:SetSize(size, size)
    local iconSize = opts.iconSize or math.floor(size * 0.5)
    if opts.glyph then
        b.esGlyph = UI.Glyph(b, icon, iconSize - 4)
        b.esGlyph:SetPoint("CENTER")
    else
        b.esIcon = b:CreateTexture(nil, "OVERLAY")
        b.esIcon:SetSize(iconSize, iconSize)
        b.esIcon:SetPoint("CENTER")
        b.esIconKeepColor = opts.keepColor
    end
    function b:SetIcon(newIcon, atlas)
        if self.esGlyph then
            self.esGlyph:SetGlyph(newIcon)
        elseif atlas then
            self.esIcon:SetAtlas(newIcon)
        else
            self.esIcon:SetTexture(newIcon)
        end
    end
    function b:SetOnClick(fn) self.esOnClick = fn end
    b.esOnClick = onClick
    if not opts.glyph then b:SetIcon(icon, opts.atlas) end
    Theme.Register(b, paintButton)
    hookButtonStates(b, paintButton)
    script(b, "OnClick", function(self, mouseButton, down)
        if self.esOnClick then self.esOnClick(self, mouseButton, down) end
    end, "icon button click")
    UI.AttachTooltip(b, tooltip, opts.desc)
    return b
end

-- A hidden button with a global name so a key binding can click it
-- ("CLICK <name>:LeftButton"). Allowed names start with "EmberSoulCoffers"
-- and end with "Button" (see the contract). For a visible key button, pass
-- opts.name to UI.Button instead. Registered for "AnyUp" only, so a key
-- press runs onClick once. UNVERIFIED (T10): key press via CLICK binding.
function UI.KeyButton(globalName, onClick)
    assert(type(globalName) == "string" and globalName:match("^EmberSoulCoffers%w+Button$"),
        "UI.KeyButton: name must be EmberSoulCoffers<Action>Button")
    local b = CreateFrame("Button", globalName, UIParent)
    b:RegisterForClicks("AnyUp")
    b:Hide()
    script(b, "OnClick", function(self, mouseButton, down) onClick(self, mouseButton, down) end, globalName)
    return b
end

---------------------------------------------------------------------------
-- Chips (toggles) and the segmented control
---------------------------------------------------------------------------

local function paintChip(b, t)
    local hover = b.esHover and b:IsEnabled()
    if b.esOn then
        UI.PaintBackdrop(b, "highlight", 0.14, "highlight", 0.6)
        Theme.TextColor(b.esText, "text")
    else
        UI.PaintBackdrop(b, "panel", nil, hover and "border2" or "border", nil)
        Theme.TextColor(b.esText, hover and "text" or "textDim")
    end
    Theme.ApplyFont(b.esText, "small")
    b:SetAlpha(b:IsEnabled() and 1 or 0.45)
    b:SetWidth(b.esText:GetUnboundedStringWidth() + 22 + (b.esDot and 13 or 0))
end

-- A pill-shaped toggle (Deals only, Usable by me, 7D/14D/30D).
-- onToggle(self, isOn). opts: { on, dot = token or colour, tooltip, tooltipBody,
-- radio = true (clicking an on chip keeps it on) }.
-- Methods: :SetOn(bool), :IsOn(), :SetLabel(text), :SetDot(color).
function UI.Chip(parent, text, onToggle, opts)
    opts = opts or {}
    local b = buttonBase(parent, {})
    b:SetHeight(T().controlHeight)
    b.esOn = opts.on and true or false
    if opts.dot then
        b.esDot = UI.Dot(b, 7, opts.dot, "OVERLAY")
        b.esDot:SetPoint("LEFT", b, "LEFT", 10, 0)
        b.esText:SetPoint("LEFT", b.esDot, "RIGHT", 6, 0)
    else
        b.esText:SetPoint("CENTER")
    end
    function b:SetOn(on)
        self.esOn = on and true or false
        paintChip(self, T())
    end
    function b:IsOn() return self.esOn end
    function b:SetLabel(label)
        self.esText:SetText(label or "")
        paintChip(self, T())
    end
    function b:SetDot(color)
        if self.esDot then
            self.esDot.esColor = color
            self.esDot:SetVertexColor(Theme.Color(color))
        end
    end
    Theme.Register(b, paintChip)   -- sets the font before any text
    b:SetLabel(text)
    hookButtonStates(b, paintChip)
    script(b, "OnClick", function(self)
        if opts.radio and self.esOn then return end
        self:SetOn(not self.esOn)
        if onToggle then onToggle(self, self.esOn) end
    end, "chip click")
    if opts.tooltip then UI.AttachTooltip(b, opts.tooltip, opts.tooltipBody) end
    return b
end

-- Segmented control (Welcome's "All my characters | Just <name>", the AH
-- Browse | Sell | My auctions tabs). items: { { value =, label =, tooltip = }, ... }.
-- onSelect(value, self) on a click. opts: { value, equal = true (same widths) }.
-- Methods: :SetValue(value) (no callback), :GetValue(), :SetItems(items).
function UI.Segmented(parent, items, onSelect, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    UI.Backdrop(f)
    f.esButtons = {}
    f.esValue = opts.value

    local function paintSeg(b)
        local on = (b.esValue == f.esValue)
        if on then
            Theme.Fill(b.esBg, "raised")
            b.esBg:Show()
            b.esUnder:Show()
            Theme.Fill(b.esUnder, "highlight")
        else
            if b.esHover then
                Theme.Fill(b.esBg, "hover")
                b.esBg:Show()
            else
                b.esBg:Hide()
            end
            b.esUnder:Hide()
        end
        Theme.ApplyFont(b.esText, "small")
        Theme.TextColor(b.esText, (on or b.esHover) and "text" or "textDim")
    end

    function f:esLayout()
        local h = T().controlHeight
        local widest = 0
        for _, b in ipairs(self.esButtons) do
            if b:IsShown() then
                widest = math.max(widest, b.esText:GetUnboundedStringWidth() + 20)
            end
        end
        local x = 2
        for _, b in ipairs(self.esButtons) do
            if b:IsShown() then
                local w = opts.equal and widest or (b.esText:GetUnboundedStringWidth() + 20)
                b:ClearAllPoints()
                b:SetPoint("TOPLEFT", self, "TOPLEFT", x, -2)
                b:SetSize(w, h - 4)
                x = x + w + 2
            end
        end
        self:SetSize(x, h)
    end

    function f:SetItems(list)
        for i, item in ipairs(list) do
            local b = self.esButtons[i]
            if not b then
                b = CreateFrame("Button", nil, self)
                b:RegisterForClicks("AnyUp")
                b.esBg = b:CreateTexture(nil, "BACKGROUND")
                b.esBg:SetAllPoints()
                b.esUnder = b:CreateTexture(nil, "ARTWORK")
                b.esUnder:SetPoint("BOTTOMLEFT")
                b.esUnder:SetPoint("BOTTOMRIGHT")
                b.esUnder:SetHeight(2)
                b.esText = b:CreateFontString(nil, "OVERLAY")
                b.esText:SetPoint("CENTER")
                b.esText:SetWordWrap(false)
                Theme.Register(b, paintSeg)
                b:HookScript("OnEnter", G(function(self2) self2.esHover = true; paintSeg(self2) end, "seg enter"))
                b:HookScript("OnLeave", G(function(self2) self2.esHover = false; paintSeg(self2) end, "seg leave"))
                script(b, "OnClick", function(self2)
                    if f.esValue == self2.esValue then return end
                    f:SetValue(self2.esValue)
                    if onSelect then onSelect(self2.esValue, f) end
                end, "seg click")
                self.esButtons[i] = b
            end
            b.esValue = item.value
            b.esText:SetText(item.label or tostring(item.value))
            if item.tooltip then UI.AttachTooltip(b, item.label, item.tooltip) end
            b:Show()
            paintSeg(b)
        end
        for i = #list + 1, #self.esButtons do self.esButtons[i]:Hide() end
        self:esLayout()
    end

    function f:SetValue(value)
        self.esValue = value
        for _, b in ipairs(self.esButtons) do paintSeg(b) end
    end
    function f:GetValue() return self.esValue end

    Theme.Register(f, function(self)
        UI.PaintBackdrop(self, "sunk", nil, "line", nil)
        for _, b in ipairs(self.esButtons) do paintSeg(b) end
        self:esLayout()
    end)
    f:SetItems(items or {})
    return f
end

---------------------------------------------------------------------------
-- Radio option cards (Welcome's scheme and AH-owner choices)
---------------------------------------------------------------------------

local function paintOption(b, t)
    local hover = b.esHover and b:IsEnabled()
    if b.esSelected then
        UI.PaintBackdrop(b, "panel", nil, "highlight", 0.75)
        b.esTint:Show()
        Theme.Fill(b.esTint, "highlight", 0.10)
        b.esRadioRing:SetVertexColor(Theme.Color("highlight"))
        b.esRadioDot:Show()
    else
        UI.PaintBackdrop(b, "panel", nil, hover and "border2" or "line", nil)
        b.esTint:Hide()
        b.esRadioRing:SetVertexColor(Theme.Color("border2"))
        b.esRadioDot:Hide()
    end
    b.esRadioHole:SetVertexColor(Theme.Color("panel"))
    b.esRadioDot:SetVertexColor(Theme.Color("highlight"))
    if b.esSwatchFn then
        local c1, c2 = b.esSwatchFn(t)
        Theme.Gradient(b.esSwatch, "RIGHT", c1, c2 or c1)
    end
    b:SetAlpha(b:IsEnabled() and 1 or 0.45)
end

-- A selectable card with a radio dot, title, description and optional
-- colour swatch. onSelect(self). opts: { height (default 56), swatch =
-- function(tokens) return colour1, colour2 end, tooltip }.
-- Methods: :SetSelected(bool), :IsSelected(), :SetTexts(title, desc), :SetSwatch(fn).
function UI.OptionCard(parent, title, desc, onSelect, opts)
    opts = opts or {}
    local b = CreateFrame("Button", nil, parent)
    b:RegisterForClicks("AnyUp")
    b:SetMotionScriptsWhileDisabled(true)
    b:SetHeight(opts.height or 56)
    UI.Backdrop(b)
    b.esTint = b:CreateTexture(nil, "BACKGROUND", nil, -7)
    b.esTint:SetAllPoints()
    b.esRadioRing = b:CreateTexture(nil, "ARTWORK", nil, 1)
    b.esRadioRing:SetTexture(Theme.CIRCLE)
    b.esRadioRing:SetSize(16, 16)
    b.esRadioRing:SetPoint("LEFT", b, "LEFT", 14, 0)
    b.esRadioHole = b:CreateTexture(nil, "ARTWORK", nil, 2)
    b.esRadioHole:SetTexture(Theme.CIRCLE)
    b.esRadioHole:SetSize(12, 12)
    b.esRadioHole:SetPoint("CENTER", b.esRadioRing)
    b.esRadioDot = b:CreateTexture(nil, "ARTWORK", nil, 3)
    b.esRadioDot:SetTexture(Theme.CIRCLE)
    b.esRadioDot:SetSize(7, 7)
    b.esRadioDot:SetPoint("CENTER", b.esRadioRing)
    local textLeft = 42
    if opts.swatch then
        b.esSwatch = b:CreateTexture(nil, "ARTWORK")
        b.esSwatch:SetSize(28, 28)
        b.esSwatch:SetPoint("LEFT", b, "LEFT", 40, 0)
        b.esSwatchFn = opts.swatch
        textLeft = 78
    end
    b.esTitle = UI.Text(b, "body", "text")
    b.esTitle:SetPoint("TOPLEFT", b, "TOPLEFT", textLeft, -10)
    b.esTitle:SetPoint("TOPRIGHT", b, "TOPRIGHT", -12, -10)
    b.esDesc = UI.Text(b, "small", "textDim", { wrap = true, justifyV = "TOP" })
    b.esDesc:SetPoint("TOPLEFT", b.esTitle, "BOTTOMLEFT", 0, -3)
    b.esDesc:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -12, 6)
    b.esSelected = false

    function b:SetSelected(on)
        self.esSelected = on and true or false
        paintOption(self, T())
    end
    function b:IsSelected() return self.esSelected end
    function b:SetTexts(t1, t2)
        self.esTitle:SetText(t1 or "")
        self.esDesc:SetText(t2 or "")
    end
    function b:SetSwatch(fn)
        if self.esSwatch then
            self.esSwatchFn = fn
            paintOption(self, T())
        end
    end

    b:SetTexts(title, desc)
    Theme.Register(b, paintOption)
    hookButtonStates(b, paintOption)
    script(b, "OnClick", function(self)
        if onSelect then onSelect(self) end
    end, "option click")
    if opts.tooltip then UI.AttachTooltip(b, title, opts.tooltip) end
    return b
end

-- A vertical stack of option cards with one selected.
-- items: { { value, title, desc, swatch = fn, disabled }, ... }.
-- onSelect(value, self). opts: { value, height (per card), gap }.
-- Methods: :SetValue(value) (no callback), :GetValue(), :GetCard(value).
-- The group sets its own height; anchor its TOPLEFT and width.
function UI.OptionGroup(parent, items, onSelect, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    f.esCards = {}
    f.esValue = opts.value
    local gap = opts.gap or 8
    local cardH = opts.height or 56
    local y = 0
    for i, item in ipairs(items) do
        local card = UI.OptionCard(f, item.title, item.desc, function()
            if f.esValue == item.value then return end
            f:SetValue(item.value)
            if onSelect then onSelect(item.value, f) end
        end, { height = cardH, swatch = item.swatch, tooltip = item.tooltip })
        card:SetPoint("TOPLEFT", f, "TOPLEFT", 0, -y)
        card:SetPoint("TOPRIGHT", f, "TOPRIGHT", 0, -y)
        card.esValue = item.value
        if item.disabled then card:Disable() end
        f.esCards[i] = card
        y = y + cardH + gap
    end
    f:SetHeight(math.max(1, y - gap))
    function f:SetValue(value)
        self.esValue = value
        for _, card in ipairs(self.esCards) do card:SetSelected(card.esValue == value) end
    end
    function f:GetValue() return self.esValue end
    function f:GetCard(value)
        for _, card in ipairs(self.esCards) do
            if card.esValue == value then return card end
        end
    end
    f:SetValue(f.esValue)
    return f
end

---------------------------------------------------------------------------
-- Checkbox
---------------------------------------------------------------------------

local function paintCheck(b, t)
    local hover = b.esHover and b:IsEnabled()
    UI.PaintBackdrop(b.esBox, b.esChecked and "highlight" or "sunk", b.esChecked and 0.25 or nil,
        b.esChecked and "highlight" or (hover and "border2" or "border"), nil)
    b.esMark:SetShown(b.esChecked)
    b.esMark:SetGlyphColor("text")
    Theme.ApplyFont(b.esText, "body")
    Theme.TextColor(b.esText, hover and "text" or "text2")
    b:SetWidth(16 + 8 + b.esText:GetUnboundedStringWidth() + 4)
    b:SetAlpha(b:IsEnabled() and 1 or 0.45)
end

-- onChange(self, checked). opts: { checked, tooltip, tooltipBody }.
-- Methods: :SetChecked(bool) (no callback), :GetChecked(), :SetLabel(text).
function UI.Check(parent, label, onChange, opts)
    opts = opts or {}
    local b = CreateFrame("Button", nil, parent)
    b:RegisterForClicks("AnyUp")
    b:SetMotionScriptsWhileDisabled(true)
    b:SetHeight(20)
    b.esBox = CreateFrame("Frame", nil, b)
    b.esBox:SetSize(16, 16)
    b.esBox:SetPoint("LEFT")
    UI.Backdrop(b.esBox)
    b.esMark = UI.Glyph(b.esBox, "check", 10, 2)
    b.esMark:SetPoint("CENTER")
    b.esText = b:CreateFontString(nil, "OVERLAY")
    b.esText:SetPoint("LEFT", b.esBox, "RIGHT", 8, 0)
    b.esText:SetWordWrap(false)
    b.esChecked = opts.checked and true or false
    function b:SetChecked(on)
        self.esChecked = on and true or false
        paintCheck(self, T())
    end
    function b:GetChecked() return self.esChecked end
    function b:SetLabel(text)
        self.esText:SetText(text or "")
        paintCheck(self, T())
    end
    Theme.Register(b, paintCheck)
    b.esText:SetText(label or "")
    paintCheck(b, T())
    hookButtonStates(b, paintCheck)
    script(b, "OnClick", function(self)
        self:SetChecked(not self.esChecked)
        if onChange then onChange(self, self.esChecked) end
    end, "check click")
    if opts.tooltip then UI.AttachTooltip(b, opts.tooltip, opts.tooltipBody) end
    return b
end

---------------------------------------------------------------------------
-- Text input and search box
---------------------------------------------------------------------------

local function paintInput(e, t)
    local focus = e:HasFocus()
    UI.PaintBackdrop(e, "sunk", nil, focus and "highlight" or "border", focus and 0.8 or nil)
    Theme.ApplyFont(e, "body")
    Theme.TextColor(e, "text")
    Theme.ApplyFont(e.esPlaceholder, "body")
    Theme.TextColor(e.esPlaceholder, "textDim", 0.8)
    if e.esClear then e.esClear.esGlyph:SetGlyphColor("textDim") end
    if e.esMagnifier then e.esMagnifier:SetVertexColor(Theme.Color("textDim")) end
end

-- An edit box. opts: { width, height, placeholder, numeric = true, maxLetters,
-- search = true (magnifier + clear button), onChange(text, userInput, self),
-- onEnter(text, self), onFocus(gained, self) }.
-- Native methods (GetText, SetText, SetFocus, ClearFocus) work as usual.
-- Extra: :SetPlaceholder(text).
function UI.Input(parent, opts)
    opts = opts or {}
    local e = CreateFrame("EditBox", nil, parent)
    e:SetAutoFocus(false)
    e:SetHeight(opts.height or T().controlHeight + 2)
    if opts.width then e:SetWidth(opts.width) end
    if opts.numeric then e:SetNumeric(true) end
    if opts.maxLetters then e:SetMaxLetters(opts.maxLetters) end
    UI.Backdrop(e)
    local left, right = 8, 8
    if opts.search then
        e.esMagnifier = e:CreateTexture(nil, "OVERLAY")
        e.esMagnifier:SetAtlas("common-search-magnifyingglass")
        e.esMagnifier:SetSize(12, 12)
        e.esMagnifier:SetPoint("LEFT", e, "LEFT", 8, 0)
        left = 26
        e.esClear = UI.IconButton(e, "close", "Clear", function()
            e:SetText("")
            e:ClearFocus()
            if opts.onChange then opts.onChange("", true, e) end
        end, { glyph = true, size = 18, iconSize = 12 })
        e.esClear:SetPoint("RIGHT", e, "RIGHT", -4, 0)
        e.esClear:Hide()
        right = 24
    end
    e:SetTextInsets(left, right, 0, 0)
    e.esPlaceholder = e:CreateFontString(nil, "OVERLAY")
    e.esPlaceholder:SetPoint("LEFT", e, "LEFT", left, 0)
    e.esPlaceholder:SetPoint("RIGHT", e, "RIGHT", -right, 0)
    e.esPlaceholder:SetJustifyH("LEFT")
    e.esPlaceholder:SetWordWrap(false)

    local function update(self)
        local empty = (self:GetText() or "") == ""
        self.esPlaceholder:SetShown(empty and not self:HasFocus())
        if self.esClear then self.esClear:SetShown(not empty) end
    end
    function e:SetPlaceholder(text)
        self.esPlaceholder:SetText(text or "")
        update(self)
    end

    Theme.Register(e, paintInput)
    e:SetPlaceholder(opts.placeholder)
    script(e, "OnEscapePressed", function(self) self:ClearFocus() end, "input escape")
    script(e, "OnEnterPressed", function(self)
        self:ClearFocus()
        if opts.onEnter then opts.onEnter(self:GetText(), self) end
    end, "input enter")
    script(e, "OnTextChanged", function(self, userInput)
        update(self)
        if opts.onChange then opts.onChange(self:GetText(), userInput, self) end
    end, "input change")
    script(e, "OnEditFocusGained", function(self)
        paintInput(self, T())
        update(self)
        if opts.onFocus then opts.onFocus(true, self) end
    end, "input focus")
    script(e, "OnEditFocusLost", function(self)
        self:HighlightText(0, 0)
        paintInput(self, T())
        update(self)
        if opts.onFocus then opts.onFocus(false, self) end
    end, "input blur")
    return e
end

---------------------------------------------------------------------------
-- Money
---------------------------------------------------------------------------

-- UNVERIFIED (T15): tinted |T markup on the circle art (format from ChatFrameUtil.lua:156).
local function coinMarkup(color, size)
    local r, g, b = Theme.Color(color)
    return string.format("|T%s:%d:%d:0:0:64:64:0:64:0:64:%d:%d:%d|t", Theme.CIRCLE, size, size,
        math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
end

local function bigNumber(n)
    if BreakUpLargeNumbers then return BreakUpLargeNumbers(n) end
    return tostring(n)
end

-- Formats copper. opts: { style = "dots" | "letters" | "plain" (default:
-- tokens.moneyStyle or "dots"), goldOnly = true (whole gold when >= 1g),
-- sign = true (+ for positive), empty = text for nil (default "-") }.
-- "dots" draws coin-coloured dots like the mockups (UNVERIFIED art, T15);
-- "letters" colours g/s/c; "plain" has no colour codes (for copying).
-- Secret values show "?" and are never compared.
function UI.FormatMoney(copper, opts)
    opts = opts or {}
    if copper == nil then return opts.empty or "-" end
    if ns.IsSecret(copper) then return "?" end
    copper = math.floor(tonumber(copper) or 0)
    local t = T()
    local style = opts.style or t.moneyStyle or "dots"
    local neg = copper < 0
    if neg then copper = -copper end
    local gold = math.floor(copper / 10000)
    local silver = math.floor(copper / 100) % 100
    local cop = copper % 100
    local dot = math.max(5, math.floor(t.fontSize * 0.55 + 0.5))
    local function part(n, token, letter)
        if style == "plain" then return n .. letter end
        if style == "letters" then return n .. Theme.Wrap(letter, token) end
        return n .. " " .. coinMarkup(token, dot)
    end
    local parts = {}
    if gold > 0 then parts[#parts + 1] = part(bigNumber(gold), "gold", "g") end
    if not (opts.goldOnly and gold > 0) then
        if silver > 0 then parts[#parts + 1] = part(silver, "silver", "s") end
        if cop > 0 or #parts == 0 then parts[#parts + 1] = part(cop, "copper", "c") end
    end
    local text = table.concat(parts, " ")
    if neg then
        text = "-" .. text
    elseif opts.sign and copper > 0 then
        text = "+" .. text
    end
    return text
end

-- A font string with :SetMoney(copper, opts). role defaults to "number".
-- The text colour is the font string's (token `color`, default "text").
function UI.Money(parent, role, color, opts)
    local fs = UI.Text(parent, role or "number", color or "text", opts)
    fs.esMoneyOpts = opts and opts.money or nil
    function fs:SetMoney(copper, moneyOpts)
        self.esCopper = copper
        if moneyOpts then self.esMoneyOpts = moneyOpts end
        self:SetText(UI.FormatMoney(copper, self.esMoneyOpts))
    end
    -- Coin colours and dot size follow the theme.
    Theme.Register(fs, function(self)
        Theme.ApplyFont(self, self.esRole, self.esSize)
        Theme.TextColor(self, self.esColor)
        if self.esCopper ~= nil then self:SetText(UI.FormatMoney(self.esCopper, self.esMoneyOpts)) end
    end)
    return fs
end

-- Three numeric boxes (gold, silver, copper). opts: { onChange(copper, self), goldWidth }.
-- Methods: :SetCopper(copper) (no callback), :GetCopper().
function UI.MoneyInput(parent, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    local h = T().controlHeight + 2
    f:SetHeight(h)
    local syncing = false
    local function changed(_, userInput)
        if syncing or not userInput then return end
        if opts.onChange then opts.onChange(f:GetCopper(), f) end
    end
    f.esGold = UI.Input(f, { width = opts.goldWidth or 64, numeric = true, maxLetters = 7, onChange = changed })
    f.esSilver = UI.Input(f, { width = 34, numeric = true, maxLetters = 2, onChange = changed })
    f.esCopper = UI.Input(f, { width = 34, numeric = true, maxLetters = 2, onChange = changed })
    f.esGold:SetPoint("LEFT", f, "LEFT", 0, 0)
    local gl = UI.Text(f, "small", "gold", { text = "g" })
    gl:SetPoint("LEFT", f.esGold, "RIGHT", 3, 0)
    f.esSilver:SetPoint("LEFT", gl, "RIGHT", 6, 0)
    local sl = UI.Text(f, "small", "silver", { text = "s" })
    sl:SetPoint("LEFT", f.esSilver, "RIGHT", 3, 0)
    f.esCopper:SetPoint("LEFT", sl, "RIGHT", 6, 0)
    local cl = UI.Text(f, "small", "copper", { text = "c" })
    cl:SetPoint("LEFT", f.esCopper, "RIGHT", 3, 0)
    f:SetWidth((opts.goldWidth or 64) + 34 + 34 + 50)
    -- Tab moves between the boxes.
    script(f.esGold, "OnTabPressed", function() f.esSilver:SetFocus() end, "money tab")
    script(f.esSilver, "OnTabPressed", function() f.esCopper:SetFocus() end, "money tab")
    script(f.esCopper, "OnTabPressed", function() f.esGold:SetFocus() end, "money tab")

    function f:SetCopper(copper)
        syncing = true
        copper = math.max(0, math.floor(tonumber(copper) or 0))
        self.esGold:SetText(tostring(math.floor(copper / 10000)))
        self.esSilver:SetText(tostring(math.floor(copper / 100) % 100))
        self.esCopper:SetText(tostring(copper % 100))
        syncing = false
    end
    function f:GetCopper()
        local g = tonumber(self.esGold:GetText()) or 0
        local s = tonumber(self.esSilver:GetText()) or 0
        local c = tonumber(self.esCopper:GetText()) or 0
        return g * 10000 + math.min(s, 99) * 100 + math.min(c, 99)
    end
    return f
end

---------------------------------------------------------------------------
-- Pills, progress bar, item icon, stepper
---------------------------------------------------------------------------

local PILL_COLOR = { good = "good", warn = "warn", bad = "bad", accent = "highlight" }

-- A small status label. kind: "good" | "warn" | "bad" | "accent" | "neutral".
-- Methods: :SetPill(text, kind).
function UI.Pill(parent, text, kind)
    local f = CreateFrame("Frame", nil, parent)
    f:SetHeight(18)
    f.esBg = f:CreateTexture(nil, "BACKGROUND")
    f.esBg:SetAllPoints()
    f.esText = f:CreateFontString(nil, "OVERLAY")
    f.esText:SetPoint("CENTER")
    f.esText:SetWordWrap(false)
    f.esKind = kind or "neutral"
    local function paint(self)
        local c = PILL_COLOR[self.esKind]
        if c then
            Theme.Fill(self.esBg, c, 0.13)
        else
            Theme.Fill(self.esBg, "raised")
        end
        Theme.ApplyFont(self.esText, "small")
        Theme.TextColor(self.esText, c or "textDim")
        self:SetWidth(self.esText:GetUnboundedStringWidth() + 14)
    end
    function f:SetPill(newText, newKind)
        if newKind then self.esKind = newKind end
        self.esText:SetText(newText or "")
        paint(self)
    end
    Theme.Register(f, paint)
    f:SetPill(text, kind)
    return f
end

-- Progress bar with the top-edge gradient. Methods: :SetProgress(0-1),
-- :SetLabel(text).
function UI.ProgressBar(parent, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    f:SetHeight(opts.height or 8)
    UI.Backdrop(f)
    f.esFill = f:CreateTexture(nil, "ARTWORK")
    f.esFill:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1)
    f.esFill:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1)
    f.esFill:SetWidth(1)
    f.esValue = 0
    f.esLabel = UI.Text(f, "small", "text", { justify = "CENTER" })
    f.esLabel:SetPoint("CENTER")
    local function size(self)
        local w = math.max(1, (self:GetWidth() - 2) * self.esValue)
        self.esFill:SetWidth(w)
        self.esFill:SetShown(self.esValue > 0)
    end
    function f:SetProgress(v)
        self.esValue = math.max(0, math.min(1, tonumber(v) or 0))
        size(self)
    end
    function f:SetLabel(text) self.esLabel:SetText(text or "") end
    Theme.Register(f, function(self)
        UI.PaintBackdrop(self, "sunk", nil, "line", nil)
        Theme.Gradient(self.esFill, "RIGHT", "accentA", "accentB")
    end)
    script(f, "OnSizeChanged", size, "progress size")
    return f
end

-- An item icon with a quality-coloured border. Methods: :SetItem(icon, quality).
function UI.ItemIcon(parent, size)
    local f = CreateFrame("Frame", nil, parent)
    f:SetSize(size or 28, size or 28)
    UI.Backdrop(f)
    f.esIcon = f:CreateTexture(nil, "ARTWORK")
    f.esIcon:SetPoint("TOPLEFT", 1, -1)
    f.esIcon:SetPoint("BOTTOMRIGHT", -1, 1)
    f.esIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local function paint(self)
        local q = self.esQuality
        if q and C_Item and C_Item.GetItemQualityColor then
            local r, g, b = C_Item.GetItemQualityColor(q)
            UI.PaintBackdrop(self, "sunk", nil, { r = r, g = g, b = b, a = 1 }, 0.9)
        else
            UI.PaintBackdrop(self, "sunk", nil, "border", nil)
        end
    end
    function f:SetItem(icon, quality)
        self.esIcon:SetTexture(icon or 134400) -- 134400: the question-mark icon
        self.esQuality = quality
        paint(self)
    end
    Theme.Register(f, paint)
    return f
end

-- Quantity stepper: [-] value [+]. Shift-click steps by 10.
-- opts: { min (1), max, step (1), value, onChange(value, self) }.
-- Methods: :SetValue(v) (no callback), :GetValue(), :SetRange(min, max).
function UI.Stepper(parent, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    local h = T().controlHeight + 4
    f:SetSize(h * 2 + 48, h)
    UI.Backdrop(f)
    f.esMin, f.esMax, f.esStep = opts.min or 1, opts.max or 9999, opts.step or 1
    f.esValue = opts.value or f.esMin
    f.esText = UI.Text(f, "number", "text", { justify = "CENTER" })
    f.esText:SetPoint("CENTER")
    local function set(v, fire)
        v = math.max(f.esMin, math.min(f.esMax, math.floor(v)))
        local changed = v ~= f.esValue
        f.esValue = v
        f.esText:SetText(tostring(v))
        f.esLess:SetEnabled(v > f.esMin)
        f.esMore:SetEnabled(v < f.esMax)
        if fire and changed and opts.onChange then opts.onChange(v, f) end
    end
    f.esLess = UI.IconButton(f, "minus", "Fewer", function()
        set(f.esValue - f.esStep * (IsShiftKeyDown() and 10 or 1), true)
    end, { glyph = true, size = h, iconSize = 12, desc = "Shift-click for 10 at a time" })
    f.esLess:SetPoint("LEFT")
    f.esMore = UI.IconButton(f, "plus", "More", function()
        set(f.esValue + f.esStep * (IsShiftKeyDown() and 10 or 1), true)
    end, { glyph = true, size = h, iconSize = 12, desc = "Shift-click for 10 at a time" })
    f.esMore:SetPoint("RIGHT")
    function f:SetValue(v) set(v, false) end
    function f:GetValue() return self.esValue end
    function f:SetRange(lo, hi)
        self.esMin, self.esMax = lo or self.esMin, hi or self.esMax
        set(self.esValue, false)
    end
    Theme.Register(f, function(self) UI.PaintBackdrop(self, "sunk", nil, "border", nil) end)
    set(f.esValue, false)
    return f
end

---------------------------------------------------------------------------
-- Scroll list with row pooling
---------------------------------------------------------------------------

local function paintRow(row)
    local list = row.esList
    local selected = list.esSelectable and row.esItem ~= nil and list:esIsSelected(row.esItem)
    if selected then
        row.esSel:Show()
        Theme.Fill(row.esSel, "highlight", 0.11)
        row.esSelBar:Show()
        Theme.Fill(row.esSelBar, "highlight")
    else
        row.esSel:Hide()
        row.esSelBar:Hide()
    end
    if row.esHover and not selected then
        row.esHoverTex:Show()
        Theme.Fill(row.esHoverTex, "rowHover")
    else
        row.esHoverTex:Hide()
    end
    Theme.Fill(row.esLine, "line")
end

-- A virtual list: only enough row frames to fill the visible height exist,
-- and they are reused as you scroll. Mouse wheel and a thin scroll bar.
-- opts: {
--   rowHeight,                       default tokens.rowHeight
--   createRow(row, list),            build the row's cells once (row is a Button)
--   updateRow(row, item, index, list), fill a row for an item
--   onClick(item, row, mouseButton, list),
--   onEnter(item, row, list) / onLeave(item, row, list)   (e.g. item tooltips)
--   selectable = true, keyOf(item) -> key (keeps the selection across SetItems),
--   emptyTitle, emptyText,           shown when there are no items
--   wheelStep (rows per wheel notch, default 3)
-- }
-- Methods: :SetItems(array), :GetItems(), :Refresh(), :ScrollToIndex(i),
-- :SetSelected(item) (no callback), :GetSelected(), :SetEmpty(title, text).
function UI.ScrollList(parent, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    f.esOpts = opts
    f.esItems = {}
    f.esRows = {}
    f.offset = 0
    f.esRowHeight = opts.rowHeight or T().rowHeight
    f.esSelectable = opts.selectable
    f:SetClipsChildren(true)
    f:EnableMouseWheel(true)

    -- Scroll bar: a Slider whose thumb we restyle.
    -- UNVERIFIED (T15): thumb set from a file path, then recoloured; nil-checked.
    local bar = CreateFrame("Slider", nil, f)
    bar:SetOrientation("VERTICAL")
    bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -2)
    bar:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 2)
    bar:SetWidth(5)
    bar.esTrack = bar:CreateTexture(nil, "BACKGROUND")
    bar.esTrack:SetAllPoints()
    bar:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Vertical")
    local thumb = bar:GetThumbTexture()
    if thumb then thumb:SetSize(5, 32) end
    bar:SetMinMaxValues(0, 0)
    bar:SetValueStep(1)
    bar:SetObeyStepOnDrag(true)
    bar:Hide()
    f.esBar = bar
    script(bar, "OnValueChanged", function(_, value)
        if f.esSyncing then return end
        f:esSetOffset(math.floor(value + 0.5))
    end, "list bar")

    -- Empty state.
    f.esEmptyTitle = UI.Text(f, "head", "text2", { justify = "CENTER" })
    f.esEmptyTitle:SetPoint("BOTTOM", f, "CENTER", 0, 4)
    f.esEmptyText = UI.Text(f, "body", "textDim", { justify = "CENTER", wrap = true })
    f.esEmptyText:SetPoint("TOP", f, "CENTER", 0, -4)
    f.esEmptyText:SetWidth(320)

    function f:esIsSelected(item)
        if self.esSelectedKey == nil then return false end
        local key = self.esOpts.keyOf and self.esOpts.keyOf(item) or item
        return key == self.esSelectedKey
    end

    function f:esVisibleRows()
        return math.max(1, math.floor(self:GetHeight() / self.esRowHeight))
    end

    function f:esMakeRow(i)
        local row = CreateFrame("Button", nil, self)
        row:RegisterForClicks("AnyUp")
        row:SetHeight(self.esRowHeight)
        row.esList = self
        row.esHoverTex = row:CreateTexture(nil, "BACKGROUND", nil, 1)
        row.esHoverTex:SetAllPoints()
        row.esSel = row:CreateTexture(nil, "BACKGROUND", nil, 2)
        row.esSel:SetAllPoints()
        row.esSelBar = row:CreateTexture(nil, "ARTWORK", nil, 7)
        row.esSelBar:SetPoint("TOPLEFT")
        row.esSelBar:SetPoint("BOTTOMLEFT")
        row.esSelBar:SetWidth(3)
        row.esLine = row:CreateTexture(nil, "BORDER")
        row.esLine:SetPoint("BOTTOMLEFT")
        row.esLine:SetPoint("BOTTOMRIGHT")
        onePixel(row.esLine, true)
        if self.esOpts.createRow then self.esOpts.createRow(row, self) end
        Theme.Register(row, paintRow)
        row:HookScript("OnEnter", G(function(r)
            r.esHover = true
            paintRow(r)
            if f.esOpts.onEnter and r.esItem ~= nil then f.esOpts.onEnter(r.esItem, r, f) end
        end, "row enter"))
        row:HookScript("OnLeave", G(function(r)
            r.esHover = false
            paintRow(r)
            if f.esOpts.onLeave and r.esItem ~= nil then f.esOpts.onLeave(r.esItem, r, f) end
        end, "row leave"))
        script(row, "OnClick", function(r, mouseButton)
            if r.esItem == nil then return end
            if f.esSelectable then
                f.esSelectedKey = f.esOpts.keyOf and f.esOpts.keyOf(r.esItem) or r.esItem
                for _, other in ipairs(f.esRows) do paintRow(other) end
            end
            if f.esOpts.onClick then f.esOpts.onClick(r.esItem, r, mouseButton, f) end
        end, "row click")
        self.esRows[i] = row
        return row
    end

    function f:esLayout()
        local need = self:esVisibleRows() + 1
        local barShown = #self.esItems > self:esVisibleRows()
        for i = 1, need do
            local row = self.esRows[i] or self:esMakeRow(i)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", self, "TOPLEFT", 0, -(i - 1) * self.esRowHeight)
            row:SetPoint("TOPRIGHT", self, "TOPRIGHT", barShown and -8 or 0, -(i - 1) * self.esRowHeight)
        end
        -- Rows past the fold (left over from a taller list) keep the bar inset too.
        for i = need + 1, #self.esRows do
            local row = self.esRows[i]
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", self, "TOPLEFT", 0, -(i - 1) * self.esRowHeight)
            row:SetPoint("TOPRIGHT", self, "TOPRIGHT", barShown and -8 or 0, -(i - 1) * self.esRowHeight)
        end
        self.esLastFit = math.ceil(self:GetHeight() / self.esRowHeight)
        self.esLastVis = self:esVisibleRows()
        self.esLastBar = barShown
        self:Refresh()
    end

    function f:esSetOffset(offset)
        local maxOffset = math.max(0, #self.esItems - self:esVisibleRows())
        offset = math.max(0, math.min(maxOffset, offset))
        if offset == self.offset then return end
        self.offset = offset
        self:Refresh()
    end

    function f:Refresh()
        local items = self.esItems
        local visible = self:esVisibleRows()
        local maxOffset = math.max(0, #items - visible)
        if self.offset > maxOffset then self.offset = maxOffset end
        for i, row in ipairs(self.esRows) do
            local index = self.offset + i
            local item = items[index]
            if item ~= nil and (i - 1) * self.esRowHeight < self:GetHeight() then
                row.esItem = item
                row.esIndex = index
                if self.esOpts.updateRow then self.esOpts.updateRow(row, item, index, self) end
                row:Show()
                paintRow(row)
            else
                row.esItem = nil
                row.esIndex = nil
                row:Hide()
            end
        end
        -- Scroll bar.
        self.esSyncing = true
        self.esBar:SetMinMaxValues(0, maxOffset)
        self.esBar:SetValue(self.offset)
        self.esSyncing = false
        self.esBar:SetShown(maxOffset > 0)
        -- Empty state.
        local empty = #items == 0
        self.esEmptyTitle:SetShown(empty)
        self.esEmptyText:SetShown(empty)
    end

    function f:SetItems(items)
        self.esItems = items or {}
        self:esLayout()
    end
    function f:GetItems() return self.esItems end

    function f:ScrollToIndex(index)
        local visible = self:esVisibleRows()
        if index <= self.offset then
            self:esSetOffset(index - 1)
        elseif index > self.offset + visible then
            self:esSetOffset(index - visible)
        end
    end

    function f:SetSelected(item)
        if item == nil then
            self.esSelectedKey = nil
        else
            self.esSelectedKey = self.esOpts.keyOf and self.esOpts.keyOf(item) or item
        end
        for _, row in ipairs(self.esRows) do paintRow(row) end
    end

    function f:GetSelected()
        if self.esSelectedKey == nil then return nil end
        for _, item in ipairs(self.esItems) do
            if self:esIsSelected(item) then return item end
        end
        return nil
    end

    function f:SetEmpty(title, text)
        self.esEmptyTitle:SetText(title or "")
        self.esEmptyText:SetText(text or "")
    end

    script(f, "OnMouseWheel", function(self, delta)
        self:esSetOffset(self.offset - delta * (self.esOpts.wheelStep or 3))
    end, "list wheel")
    -- Reflow when the height changes how many rows fit (or whether the bar
    -- shows). Width changes need nothing: rows follow by their anchors.
    -- Refresh (inside esLayout) clamps the offset, so it stays valid.
    -- Skipping same-count sizes keeps a window drag-resize cheap.
    -- Both counts matter: ceil decides how many rows exist, floor (as in
    -- esVisibleRows) decides the offset clamp and the bar range.
    script(f, "OnSizeChanged", function(self, _, height)
        height = height or self:GetHeight()
        local q = height / self.esRowHeight
        local fit = math.ceil(q)
        local vis = math.max(1, math.floor(q))
        local bar = #self.esItems > vis
        if fit == self.esLastFit and vis == self.esLastVis and bar == self.esLastBar then return end
        self.esLastFit, self.esLastVis, self.esLastBar = fit, vis, bar
        self:esLayout()
    end, "list size")
    Theme.Register(f, function(self)
        Theme.Fill(self.esBar.esTrack, "sunk")
        local th = self.esBar:GetThumbTexture()
        if th then th:SetColorTexture(Theme.Color("border2")) end
    end)
    f:SetEmpty(opts.emptyTitle, opts.emptyText)
    return f
end

---------------------------------------------------------------------------
-- Columns (tables built from rows)
---------------------------------------------------------------------------

-- Places regions in columns inside a container (a row or a header).
-- columns: { { key, label, width = number | "fill", minWidth,
--              justify = "LEFT" | "RIGHT" | "CENTER" }, ... }
-- At most one "fill" column; columns after it are anchored from the right.
-- The fill column takes whatever width is left. minWidth:
--   on the fill column: the narrowest it should get. When the container is
--     too narrow, fixed columns that have their own minWidth shrink towards
--     it (in proportion) to make room. Columns never overlap.
--   on a fixed column: how far it may shrink (default: it never shrinks).
-- A UI.HeaderRow built from the same columns table also keeps every column
-- at least as wide as its header label, in the header and in the rows.
-- Re-lays itself out when the container resizes, on theme changes and when
-- a header label's text changes. Call it once per container.
-- regions: { [key] = fontString or frame }. opts: { padLeft (10), padRight (10), gap (10) }.

local placed = setmetatable({}, { __mode = "k" })     -- containers laid out here
local headers = setmetatable({}, { __mode = "k" })    -- header rows (labels measured first)
local labelWidth = setmetatable({}, { __mode = "k" }) -- column table -> header label width

-- Works out every fixed column's width for the container's current width.
local function columnWidths(container)
    local columns, opts = container.esCols, container.esColOpts
    local padL, padR, gap = opts.padLeft or 10, opts.padRight or 10, opts.gap or 10
    local widths, floors = {}, {}
    local fill
    local used = padL + padR
    for i, col in ipairs(columns) do
        local lw = labelWidth[col] or 0
        if col.width == "fill" then
            fill = i
        else
            local w = math.max(col.width, lw)
            widths[i] = w
            floors[i] = math.max(math.min(col.minWidth or w, w), lw)
            used = used + w
        end
        if i > 1 then used = used + gap end
    end
    if fill then
        local fcol = columns[fill]
        local want = math.max(fcol.minWidth or 0, labelWidth[fcol] or 0)
        local deficit = want - ((container:GetWidth() or 0) - used)
        if deficit > 0 then
            local slack = 0
            for i, w in pairs(widths) do slack = slack + (w - floors[i]) end
            if slack > 0 then
                local share = math.min(1, deficit / slack)
                for i, w in pairs(widths) do
                    local room = w - floors[i]
                    widths[i] = w - math.min(room, math.ceil(room * share))
                end
            end
        end
    end
    -- Width left for the fill column after the (possibly shrunk) fixed ones.
    local fillW
    if fill then
        fillW = (container:GetWidth() or 0) - padL - padR - gap * math.max(0, #columns - 1)
        for _, w in pairs(widths) do fillW = fillW - w end
    end
    return widths, fill, padL, padR, gap, fillW
end

-- Anchors the regions. Skips the work when no width changed (unless forced),
-- so a drag-resize only costs a little arithmetic per row.
local function placeColumns(container, force)
    local columns, regions = container.esCols, container.esColRegions
    local widths, fill, padL, padR, gap, fillW = columnWidths(container)
    -- Too narrow for the fill column: give it one point and a 1px width
    -- instead of two crossed anchors (a negative-width region).
    local narrow = fill ~= nil and fillW < 1
    local last = container.esColWidths
    if not force and last and narrow == container.esColNarrow then
        local same = true
        for i, w in pairs(widths) do
            if last[i] ~= w then same = false break end
        end
        if same then return end
    end
    container.esColWidths = widths
    container.esColNarrow = narrow

    local function place(region, col, w, point, x)
        region:ClearAllPoints()
        region:SetPoint(point, container, point, x, 0)
        region:SetWidth(w)
        if region.SetJustifyH then region:SetJustifyH(col.justify or "LEFT") end
    end
    local x = padL
    for i = 1, (fill and fill - 1 or #columns) do
        local col = columns[i]
        local region = regions[col.key]
        if region then place(region, col, widths[i], "LEFT", x) end
        x = x + widths[i] + gap
    end
    if fill then
        local rx = padR
        for i = #columns, fill + 1, -1 do
            local col = columns[i]
            local region = regions[col.key]
            if region then place(region, col, widths[i], "RIGHT", -rx) end
            rx = rx + widths[i] + gap
        end
        local col = columns[fill]
        local region = regions[col.key]
        if region then
            region:ClearAllPoints()
            region:SetPoint("LEFT", container, "LEFT", x, 0)
            if narrow then
                region:SetWidth(1)
            else
                region:SetPoint("RIGHT", container, "RIGHT", -rx, 0)
            end
            if region.SetJustifyH then region:SetJustifyH(col.justify or "LEFT") end
        end
    end
end

-- Re-places every container that uses this columns table (all when nil).
local function replaceAll(columns)
    for c in pairs(placed) do
        if columns == nil or c.esCols == columns then placeColumns(c, true) end
    end
end

function UI.PlaceColumns(container, columns, regions, opts)
    container.esCols = columns
    container.esColRegions = regions
    container.esColOpts = opts or {}
    placeColumns(container, true)
    if not placed[container] then
        placed[container] = true
        container:HookScript("OnSizeChanged", G(function(self) placeColumns(self) end, "columns size"))
    end
end

-- A theme change can change font sizes: re-measure header labels, then re-place.
ns.Listen("ThemeChanged", function()
    for h in pairs(headers) do h:esMeasure() end
    replaceAll(nil)
end, "columns theme")

-- A table header. Columns as for UI.PlaceColumns, plus sortable = true.
-- onSort(key, ascending) when a sortable header is clicked.
-- Methods: :SetSort(key, ascending) (no callback).
-- Header labels never truncate: each column (here and in rows placed with
-- the same columns table) is kept at least as wide as its label. Changing a
-- label later (cell.esText:SetText) re-measures and re-places.
function UI.HeaderRow(parent, columns, onSort, opts)
    local f = UI.Panel(parent, { bg = "sunk", border = false })
    f:SetHeight(26)
    f.esLine = UI.Divider(f, false, "line")
    f.esLine:SetPoint("BOTTOMLEFT")
    f.esLine:SetPoint("BOTTOMRIGHT")
    f.esCells = {}

    -- Measures each label, records its width for the columns, and moves the
    -- sort arrow next to the text.
    function f:esMeasure()
        for _, col in ipairs(columns) do
            local b = self.esCells[col.key]
            if b then
                local tw = b.esText:GetUnboundedStringWidth() or 0
                b.esArrow:ClearAllPoints()
                if col.justify == "RIGHT" then
                    b.esArrow:SetPoint("RIGHT", b.esText, "RIGHT", -(tw + 6), 0)
                else
                    b.esArrow:SetPoint("LEFT", b.esText, "LEFT", tw + 6, 0)
                end
                if tw > 0 then
                    labelWidth[col] = math.ceil(tw + 2 + (col.sortable and 13 or 0))
                else
                    labelWidth[col] = nil
                end
            end
        end
    end

    for _, col in ipairs(columns) do
        local b = CreateFrame("Button", nil, f)
        b:RegisterForClicks("AnyUp")
        b:SetHeight(26)
        b.esText = UI.Label(b, col.label or "")
        b.esText:SetAllPoints()
        b.esText:SetJustifyH(col.justify or "LEFT")
        b.esArrow = UI.Glyph(b, "chevronDown", 7, 1.2)
        b.esArrow:Hide()
        b.esKey = col.key
        if col.sortable and onSort then
            script(b, "OnClick", function(self)
                local asc = true
                if f.esSortKey == self.esKey then asc = not f.esSortAsc end
                f:SetSort(self.esKey, asc)
                onSort(self.esKey, asc)
            end, "header sort")
        end
        f.esCells[col.key] = b
    end
    function f:SetSort(key, ascending)
        self.esSortKey, self.esSortAsc = key, ascending
        for k, b in pairs(self.esCells) do
            b.esArrow:SetShown(k == key)
            b.esArrow:SetGlyph(ascending and "chevronUp" or "chevronDown")
            b.esArrow:SetGlyphColor("highlight")
        end
    end
    f:esMeasure()
    headers[f] = true
    UI.PlaceColumns(f, columns, f.esCells, opts)
    -- A page that renames a column (My auctions' tabs) re-measures here.
    for _, b in pairs(f.esCells) do
        hooksecurefunc(b.esText, "SetText", G(function()
            f:esMeasure()
            replaceAll(columns)
        end, "header label"))
    end
    return f
end

---------------------------------------------------------------------------
-- Popover menu and dropdown
---------------------------------------------------------------------------

local popover
local POPOVER_SCROLL_W = 10   -- the scroll cue's column on the right edge

local function getPopover()
    if popover then return popover end
    -- A full-screen catcher closes the menu on any click outside it.
    local catcher = CreateFrame("Button", nil, UIParent)
    catcher:SetAllPoints(UIParent)
    catcher:SetFrameStrata("FULLSCREEN_DIALOG")
    catcher:RegisterForClicks("AnyUp")
    catcher:Hide()
    script(catcher, "OnClick", function() UI.ClosePopover() end, "popover catcher")

    local p = UI.Panel(UIParent, { bg = "raised", border = "border" })
    p:SetFrameStrata("FULLSCREEN_DIALOG")
    p:SetFrameLevel(catcher:GetFrameLevel() + 10)
    p:SetClampedToScreen(true)
    p:EnableMouse(true)
    p:EnableMouseWheel(true)
    p:Hide()
    p.esCatcher = catcher
    p.esRows = {}
    p.offset = 0

    function p:esScrollBy(n)
        local maxOffset = math.max(0, #self.esItems - self.esVisible)
        local offset = math.max(0, math.min(maxOffset, self.offset + n))
        if offset == self.offset then return end
        self.offset = offset
        self:esFill()
    end
    script(p, "OnMouseWheel", function(self, delta) self:esScrollBy(-delta) end, "popover wheel")

    -- Scroll cue, shown only when there are more items than rows: a slim
    -- track with a thumb in a column on the right edge, and a chevron at the
    -- top / bottom of that column while more items lie in that direction.
    -- Clicking the column above or below the thumb pages by one screen.
    local col = CreateFrame("Button", nil, p)
    col:RegisterForClicks("AnyUp")
    col:SetPoint("TOPRIGHT", p, "TOPRIGHT", -1, -1)
    col:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -1, 1)
    col:SetWidth(POPOVER_SCROLL_W)
    col:SetFrameLevel(p:GetFrameLevel() + 5)
    col:Hide()
    col.esTrack = col:CreateTexture(nil, "ARTWORK")
    col.esTrack:SetPoint("TOP", col, "TOP", 0, -12)
    col.esTrack:SetPoint("BOTTOM", col, "BOTTOM", 0, 12)
    col.esTrack:SetWidth(3)
    col.esThumb = col:CreateTexture(nil, "OVERLAY")
    col.esThumb:SetWidth(3)
    col.esUp = UI.Glyph(col, "chevronUp", 7, 1.3)
    col.esUp:SetPoint("TOP", col, "TOP", 0, -3)
    col.esDown = UI.Glyph(col, "chevronDown", 7, 1.3)
    col.esDown:SetPoint("BOTTOM", col, "BOTTOM", 0, 3)
    Theme.Register(col.esTrack, function(tex) Theme.Fill(tex, "line") end)
    Theme.Register(col.esThumb, function(tex)
        Theme.Fill(tex, col.esHover and "highlight" or "border2")
    end)
    Theme.Register(col.esUp, function(g) g:SetGlyphColor("textDim") end)
    Theme.Register(col.esDown, function(g) g:SetGlyphColor("textDim") end)
    col:HookScript("OnEnter", G(function(self)
        self.esHover = true
        Theme.Fill(self.esThumb, "highlight")
    end, "popover track enter"))
    col:HookScript("OnLeave", G(function(self)
        self.esHover = false
        Theme.Fill(self.esThumb, "border2")
    end, "popover track leave"))
    script(col, "OnClick", function(self)
        local top, bottom = self.esThumb:GetTop(), self.esThumb:GetBottom()
        if not top or not bottom then return end
        local _, cy = GetCursorPosition()
        cy = cy / self:GetEffectiveScale()
        if cy > top then
            p:esScrollBy(-p.esVisible)
        elseif cy < bottom then
            p:esScrollBy(p.esVisible)
        end
    end, "popover track click")
    p.esScroll = col

    -- Sizes and places the thumb and chevrons for the current offset.
    function p:esCue()
        local total, vis = #self.esItems, self.esVisible
        local c = self.esScroll
        if total <= vis then
            c:Hide()
            return
        end
        c:Show()
        local maxOffset = total - vis
        local trackH = math.max(1, self:GetHeight() - 2 - 24)
        local thumbH = math.min(trackH, math.max(12, math.floor(trackH * vis / total + 0.5)))
        local y = (trackH - thumbH) * self.offset / maxOffset
        c.esThumb:SetHeight(thumbH)
        c.esThumb:ClearAllPoints()
        c.esThumb:SetPoint("TOP", c.esTrack, "TOP", 0, -y)
        c.esUp:SetShown(self.offset > 0)
        c.esDown:SetShown(self.offset < maxOffset)
    end

    function p:esRow(i)
        local row = self.esRows[i]
        if row then return row end
        row = CreateFrame("Button", nil, self)
        row:RegisterForClicks("AnyUp")
        row.esBg = row:CreateTexture(nil, "BACKGROUND")
        row.esBg:SetAllPoints()
        row.esBg:Hide()
        row.esText = UI.Text(row, "body", "text")
        row.esText:SetPoint("LEFT", row, "LEFT", 10, 0)
        row.esText:SetPoint("RIGHT", row, "RIGHT", -24, 0)
        row.esCheck = UI.Glyph(row, "check", 9, 1.6)
        row.esCheck:SetPoint("RIGHT", row, "RIGHT", -10, 0)
        row:HookScript("OnEnter", G(function(r)
            r.esBg:Show()
            Theme.Fill(r.esBg, "highlight", 0.14)
            if r.esTip then
                GameTooltip:SetOwner(r, "ANCHOR_RIGHT")
                GameTooltip:SetText(r.esTip, Theme.Color("text"))
                GameTooltip:Show()
            end
        end, "popover row enter"))
        row:HookScript("OnLeave", G(function(r)
            r.esBg:Hide()
            if GameTooltip:GetOwner() == r then GameTooltip:Hide() end
        end, "popover row leave"))
        script(row, "OnClick", function(r)
            local item = r.esItem
            if not item or item.disabled then return end
            local pick = p.esOnPick
            UI.ClosePopover()
            if pick then pick(item.value, item) end
        end, "popover pick")
        self.esRows[i] = row
        return row
    end

    function p:esFill()
        local h = T().rowHeight - 4
        -- Rows stop short of the scroll cue's column when it shows.
        local right = (#self.esItems > self.esVisible) and -(1 + POPOVER_SCROLL_W) or -1
        for i = 1, self.esVisible do
            local row = self:esRow(i)
            local item = self.esItems[self.offset + i]
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", self, "TOPLEFT", 1, -1 - (i - 1) * h)
            row:SetPoint("TOPRIGHT", self, "TOPRIGHT", right, -1 - (i - 1) * h)
            row:SetHeight(h)
            row.esItem = item
            row.esTip = item and item.tooltip
            row.esText:SetText(item and item.label or "")
            UI.SetTextStyle(row.esText, nil, item and item.disabled and "textDim" or "text")
            row.esCheck:SetShown(item and item.checked and true or false)
            row.esCheck:SetGlyphColor("highlight")
            row:Show()
        end
        for i = self.esVisible + 1, #self.esRows do self.esRows[i]:Hide() end
        self:esCue()
    end

    popover = p
    return p
end

-- Opens a menu under anchor. items: { { value, label, checked, disabled, tooltip }, ... }.
-- onPick(value, item). opts: { width, maxRows }.
-- Rows shown: as many as fit between the anchor and the screen edge (at
-- least 6, at most maxRows, default 20). It opens below the anchor, or above
-- it when the list doesn't fit below and there is more room above. A longer
-- list scrolls (wheel, or click the track) and shows a scroll cue.
-- Closes on a pick, a click outside, or when the anchor hides.
function UI.OpenPopover(anchor, items, onPick, opts)
    opts = opts or {}
    local p = getPopover()
    p.esItems = items or {}
    p.esOnPick = onPick
    p.offset = 0
    local h = T().rowHeight - 4
    local total = #p.esItems
    local cap = opts.maxRows or 20

    -- Room below / above the anchor in UIParent units (the anchor may sit in
    -- a scaled window). 2 px gap to the anchor, 8 px margin to the screen edge.
    local rowsBelow, rowsAbove = cap, 0
    local ab, at = anchor:GetBottom(), anchor:GetTop()
    if ab and at then
        local k = anchor:GetEffectiveScale() / UIParent:GetEffectiveScale()
        rowsBelow = math.floor((ab * k - 12) / h)
        rowsAbove = math.floor((UIParent:GetHeight() - at * k - 12) / h)
    end
    local want = math.min(total, cap)
    local flip = rowsBelow < want and rowsAbove > rowsBelow
    local room = flip and rowsAbove or rowsBelow
    local rows = math.min(cap, math.max(math.min(6, cap), room))
    p.esVisible = math.min(total, rows)

    local widest = 0
    local measure = p:esRow(1).esText
    for _, item in ipairs(p.esItems) do
        measure:SetText(item.label or "")
        widest = math.max(widest, measure:GetUnboundedStringWidth())
    end
    local cue = (total > p.esVisible) and POPOVER_SCROLL_W or 0
    p:SetWidth(math.max(opts.width or anchor:GetWidth(), widest + 40 + cue))
    p:SetHeight(math.max(1, p.esVisible) * h + 2)
    p:ClearAllPoints()
    if flip then
        p:SetPoint("BOTTOMLEFT", anchor, "TOPLEFT", 0, 2)
    else
        p:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -2)
    end
    p.esAnchor = anchor
    if not anchor.esPopoverHooked then
        anchor.esPopoverHooked = true
        anchor:HookScript("OnHide", G(function(self)
            if popover and popover.esAnchor == self then UI.ClosePopover() end
        end, "popover anchor hide"))
    end
    p:esFill()
    p.esCatcher:Show()
    p:Show()
end

function UI.ClosePopover()
    if not popover then return end
    popover:Hide()
    popover.esCatcher:Hide()
    popover.esAnchor = nil
end

function UI.IsPopoverOpenFor(anchor)
    return popover ~= nil and popover:IsShown() and popover.esAnchor == anchor
end

-- A button that opens a popover list. items: { { value, label, tooltip, disabled }, ... }.
-- onSelect(value, item, self). opts: { width (default 160), value, placeholder }.
-- Methods: :SetItems(items), :SetValue(value) (no callback), :GetValue().
function UI.Dropdown(parent, items, onSelect, opts)
    opts = opts or {}
    local b = UI.Button(parent, "", nil, { width = opts.width or 160 })
    b.esItems = items or {}
    b.esValue = opts.value
    b.esText:ClearAllPoints()
    b.esText:SetPoint("LEFT", b, "LEFT", 10, 0)
    b.esText:SetPoint("RIGHT", b, "RIGHT", -24, 0)
    b.esText:SetJustifyH("LEFT")
    b.esChevron = UI.Glyph(b, "chevronDown", 8, 1.5)
    b.esChevron:SetPoint("RIGHT", b, "RIGHT", -10, 0)
    Theme.Register(b.esChevron, function(self) self:SetGlyphColor("textDim") end)
    -- Keep our left-aligned label when the button re-lays itself out.
    function b:esLayout() end
    local function label()
        for _, item in ipairs(b.esItems) do
            if item.value == b.esValue then return item.label end
        end
        return opts.placeholder or ""
    end
    function b:SetItems(list)
        self.esItems = list or {}
        self.esText:SetText(label())
    end
    function b:SetValue(value)
        self.esValue = value
        self.esText:SetText(label())
    end
    function b:GetValue() return self.esValue end
    b:SetOnClick(function(self)
        if UI.IsPopoverOpenFor(self) then
            UI.ClosePopover()
            return
        end
        local list = {}
        for i, item in ipairs(self.esItems) do
            list[i] = { value = item.value, label = item.label, tooltip = item.tooltip,
                        disabled = item.disabled, checked = (item.value == self.esValue) }
        end
        UI.OpenPopover(self, list, function(value, item)
            self:SetValue(value)
            if onSelect then onSelect(value, item, self) end
        end)
    end)
    b:SetValue(b.esValue)
    return b
end

---------------------------------------------------------------------------
-- Empty state
---------------------------------------------------------------------------

-- A centred block: faded emblem, title, text, optional button.
-- opts: { buttonText, onButton }. Methods: :SetTexts(title, text).
function UI.Empty(parent, title, text, opts)
    opts = opts or {}
    local f = CreateFrame("Frame", nil, parent)
    f:SetSize(360, 150)
    f.esEmblem = f:CreateTexture(nil, "ARTWORK")
    f.esEmblem:SetSize(48, 48)
    f.esEmblem:SetPoint("TOP")
    f.esEmblem:SetAlpha(0.35)
    f.esTitle = UI.Text(f, "head", "text2", { justify = "CENTER" })
    f.esTitle:SetPoint("TOP", f.esEmblem, "BOTTOM", 0, -10)
    f.esTitle:SetWidth(360)
    f.esText = UI.Text(f, "body", "textDim", { justify = "CENTER", wrap = true })
    f.esText:SetPoint("TOP", f.esTitle, "BOTTOM", 0, -6)
    f.esText:SetWidth(340)
    if opts.buttonText then
        f.esButton = UI.Button(f, opts.buttonText, opts.onButton)
        f.esButton:SetPoint("TOP", f.esText, "BOTTOM", 0, -12)
    end
    function f:SetTexts(t1, t2)
        self.esTitle:SetText(t1 or "")
        self.esText:SetText(t2 or "")
    end
    Theme.Register(f, function(self) Theme.SetEmblem(self.esEmblem) end)
    f:SetTexts(title, text)
    return f
end

---------------------------------------------------------------------------
-- Motion: fades and slides with AnimationGroups. Durations come from the
-- theme's motion tokens; with motion "off" everything is instant. The end
-- state is always set in OnFinished, so a frame never stays half-faded.
---------------------------------------------------------------------------

local function stopAnims(frame)
    if frame.esFadeIn then frame.esFadeIn:Stop() end
    if frame.esFadeOut then frame.esFadeOut:Stop() end
end

-- Shows the frame and fades it in. dy > 0 also slides it up by dy (the
-- mockups' "enter": from 8 px lower to its place). opts: { dy, onDone }.
function UI.FadeIn(frame, opts)
    opts = opts or {}
    local t = T()
    stopAnims(frame)
    frame:Show()
    if (t.fadeIn or 0) <= 0 then
        frame:SetAlpha(1)
        if opts.onDone then opts.onDone() end
        return
    end
    local group = frame.esFadeIn
    if not group then
        group = frame:CreateAnimationGroup()
        group.esJump = group:CreateAnimation("Translation")
        group.esJump:SetOrder(1)
        group.esJump:SetDuration(0.001)
        group.esHide = group:CreateAnimation("Alpha")
        group.esHide:SetOrder(1)
        group.esHide:SetDuration(0.001)
        group.esHide:SetFromAlpha(0)
        group.esHide:SetToAlpha(0)
        group.esMove = group:CreateAnimation("Translation")
        group.esMove:SetOrder(2)
        group.esMove:SetSmoothing("OUT")
        group.esAlpha = group:CreateAnimation("Alpha")
        group.esAlpha:SetOrder(2)
        group.esAlpha:SetFromAlpha(0)
        group.esAlpha:SetToAlpha(1)
        group.esAlpha:SetSmoothing("OUT")
        group:SetScript("OnFinished", G(function()
            frame:SetAlpha(1)
            if group.esOnDone then
                local done = group.esOnDone
                group.esOnDone = nil
                done()
            end
        end, "fade in"))
        frame.esFadeIn = group
    end
    local dy = opts.dy and math.min(opts.dy, t.slideDist or opts.dy) or 0
    group.esJump:SetOffset(0, -dy)
    group.esMove:SetOffset(0, dy)
    group.esMove:SetDuration(dy ~= 0 and (t.slideTime or t.fadeIn) or t.fadeIn)
    group.esAlpha:SetDuration(t.fadeIn)
    group.esOnDone = opts.onDone
    frame:SetAlpha(1)
    group:Play()
end

-- Fades the frame out, then hides it and resets its alpha. opts: { onDone }.
function UI.FadeOut(frame, opts)
    opts = opts or {}
    local t = T()
    stopAnims(frame)
    if not frame:IsShown() then
        if opts.onDone then opts.onDone() end
        return
    end
    if (t.fadeOut or 0) <= 0 then
        frame:Hide()
        frame:SetAlpha(1)
        if opts.onDone then opts.onDone() end
        return
    end
    local group = frame.esFadeOut
    if not group then
        group = frame:CreateAnimationGroup()
        group.esAlpha = group:CreateAnimation("Alpha")
        group.esAlpha:SetFromAlpha(1)
        group.esAlpha:SetToAlpha(0)
        group.esAlpha:SetSmoothing("IN")
        group:SetToFinalAlpha(true)
        group:SetScript("OnFinished", G(function()
            frame:Hide()
            frame:SetAlpha(1)
            if group.esOnDone then
                local done = group.esOnDone
                group.esOnDone = nil
                done()
            end
        end, "fade out"))
        frame.esFadeOut = group
    end
    group.esAlpha:SetDuration(t.fadeOut)
    group.esOnDone = opts.onDone
    group:Play()
end

-- The mockups' staggered page entrance: each frame in the list fades in
-- and rises slideDist, 0.04 s after the one before (only with motion on).
function UI.Enter(frames)
    local t = T()
    for i, frame in ipairs(frames) do
        if (t.fadeIn or 0) <= 0 or i == 1 then
            UI.FadeIn(frame, { dy = t.slideDist })
        else
            frame:SetAlpha(0)
            frame:Show()
            ns.After((i - 1) * 0.04, function() UI.FadeIn(frame, { dy = t.slideDist }) end, "enter")
        end
    end
end
