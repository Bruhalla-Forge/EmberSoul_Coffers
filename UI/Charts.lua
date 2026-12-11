-- EmberSoul Coffers: charts (GPL-3.0, see Core.lua).
--
-- Two small charts drawn with Line regions and tinted textures (no art):
--   Charts.Line(parent, opts)  -- lines over days (lowest vs usual price, gold over time)
--   Charts.Bars(parent, opts)  -- bars per day, optionally a second series below the line
-- Both repaint from theme tokens on every theme change (Theme.Register) and
-- redraw when their size changes. Hover is event-driven: one invisible
-- column per point catches OnEnter / OnLeave, so there is no OnUpdate.
--
-- Points are plain tables. Line: { x = day, label = optional text, [seriesKey] = number }.
-- Bars: { x = day, label = optional text, up = number, down = number }.
-- nil (or secret) values are gaps; they are never compared or drawn.
--
-- Shared options (both charts):
--   height          frame height (default 86); anchor and width are yours
--   title           small muted text top-left (e.g. "Last 14 days")
--   legend = true   coloured dot + label per series, top-right
--   formatValue(v, key, point) -> text   (default UI.FormatMoney)
--   formatX(point) -> text               (default point.label, or the day as "Dec 10")
--   emptyText       shown when there is nothing to draw
--   onHover(point, index, chart)         optional; called with nil on leave
--   xLabels = true  short labels under the plot (point.label, else the day number)

local ADDON, ns = ...
local Charts = ns.Charts
local UI = ns.UI
local Theme = ns.Theme
local G = ns.Guard

local function T() return Theme.tokens end

-- A number we may compare and draw (never a secret value).
local function valid(v)
    -- Secret check first: nothing may compare a secret value.
    if ns.IsSecret(v) then return false end
    return type(v) == "number"
end
Charts.IsDrawable = valid

local HEADER_H = 16
local XLABEL_H = 14
local DASH, GAP = 4, 3

---------------------------------------------------------------------------
-- Formatting defaults
---------------------------------------------------------------------------

local function defaultFormatValue(v)
    return UI.FormatMoney(v)
end

-- Days are floor(time() / 86400) (UTC), so the date is read in UTC too.
local function dayText(x)
    if valid(x) and x > 10000 then
        return date("!%b %d", x * 86400)
    end
    return tostring(x or "")
end

local function defaultFormatX(point)
    if point.label then return tostring(point.label) end
    return dayText(point.x)
end

local function shortX(point)
    if point.label then return tostring(point.label) end
    if valid(point.x) and point.x > 10000 then
        return date("!%d", point.x * 86400)
    end
    return tostring(point.x or "")
end

---------------------------------------------------------------------------
-- Region pools. Each draw takes what it needs; the rest are hidden.
---------------------------------------------------------------------------

local function beginDraw(c)
    c.esUsed = {}
end

-- kind: "line<s>" (Line regions per series, so later series draw on top),
-- "dot" (single points), "xl" (x labels), and plain textures with one pool
-- per role, so a pooled texture is always painted the same way: "strip"
-- (area gradient), "bar" (up-bar gradient), "dbar" (down-bar fill) and
-- "rule" (baseline and zero rule fill).
local function take(c, kind, s)
    local key = kind .. (s or "")
    local pool = c.esPools[key]
    if not pool then
        pool = {}
        c.esPools[key] = pool
    end
    local n = (c.esUsed[key] or 0) + 1
    c.esUsed[key] = n
    local r = pool[n]
    if not r then
        local plot = c.esPlot
        if kind == "line" then
            r = plot:CreateLine(nil, "ARTWORK", nil, math.min(7, s or 0))
        elseif kind == "dot" then
            r = plot:CreateTexture(nil, "OVERLAY")
            r:SetTexture(Theme.CIRCLE)
        elseif kind == "xl" then
            r = UI.Text(c, "label", "textDim", { justify = "CENTER" })
        else
            r = plot:CreateTexture(nil, "BORDER")
        end
        pool[n] = r
    end
    r:Show()
    return r
end

local function endDraw(c)
    for key, pool in pairs(c.esPools) do
        for i = (c.esUsed[key] or 0) + 1, #pool do
            pool[i]:Hide()
        end
    end
end

---------------------------------------------------------------------------
-- Shared frame: header (title + legend), plot, empty text, hover readout.
---------------------------------------------------------------------------

-- Legend items are chained by anchors from the right edge, so a font
-- change needs no re-measuring.
local function layoutLegend(c)
    local prev
    for i = #c.esLegend, 1, -1 do
        local item = c.esLegend[i]
        item.text:ClearAllPoints()
        if prev then
            item.text:SetPoint("RIGHT", prev, "LEFT", -10, 0)
        else
            item.text:SetPoint("RIGHT", c.esHeader, "RIGHT", 0, 0)
        end
        item.dot:ClearAllPoints()
        item.dot:SetPoint("RIGHT", item.text, "LEFT", -5, 0)
        prev = item.dot
    end
end

local function buildLegend(c, entries)
    c.esLegend = c.esLegend or {}
    for i, e in ipairs(entries) do
        local item = c.esLegend[i]
        if not item then
            item = { dot = UI.Dot(c.esHeader, 7, e.color, "OVERLAY"), text = UI.Text(c.esHeader, "small", "textDim") }
            c.esLegend[i] = item
        end
        item.dot.esColor = e.color
        item.dot:SetVertexColor(Theme.Color(e.color))
        item.text:SetText(e.label or "")
        item.dot:Show()
        item.text:Show()
    end
    for i = #entries + 1, #c.esLegend do
        c.esLegend[i].dot:Hide()
        c.esLegend[i].text:Hide()
    end
    for i = #c.esLegend, #entries + 1, -1 do table.remove(c.esLegend, i) end
    layoutLegend(c)
end

local function makeBase(parent, opts)
    local c = CreateFrame("Frame", nil, parent)
    c:SetHeight(opts.height or 86)
    c.esOpts = opts
    c.esPoints = {}
    c.esPools = {}
    c.esUsed = {}
    c.esCols = {}
    c.esFormatValue = opts.formatValue or defaultFormatValue
    c.esFormatX = opts.formatX or defaultFormatX

    local hasHeader = (opts.title ~= nil) or opts.legend
    c.esHeader = CreateFrame("Frame", nil, c)
    c.esHeader:SetPoint("TOPLEFT")
    c.esHeader:SetPoint("TOPRIGHT")
    c.esHeader:SetHeight(hasHeader and HEADER_H or 1)
    c.esHeader:SetShown(hasHeader and true or false)
    c.esTitle = UI.Text(c.esHeader, "small", "textDim", { text = opts.title })
    c.esTitle:SetPoint("LEFT")

    local plot = CreateFrame("Frame", nil, c)
    plot:SetPoint("TOPLEFT", c, "TOPLEFT", 0, hasHeader and -(HEADER_H + 4) or 0)
    plot:SetPoint("BOTTOMRIGHT", c, "BOTTOMRIGHT", 0, opts.xLabels and XLABEL_H or 0)
    c.esPlot = plot

    c.esEmpty = UI.Text(plot, "small", "textDim", { justify = "CENTER", text = opts.emptyText or "No data yet" })
    c.esEmpty:SetPoint("CENTER")

    -- Hover readout: a guide line, one dot per series, and a small box.
    c.esGuide = plot:CreateTexture(nil, "OVERLAY", nil, 1)
    c.esGuide:SetWidth(1)
    c.esGuide:Hide()
    c.esHoverDots = {}
    -- A small rounded readout box (control radius, like the mockup's tooltip).
    local box = UI.Panel(c, { bg = "raised", border = "border2", role = "control" })
    box:SetFrameLevel(c:GetFrameLevel() + 20)
    box:Hide()
    box.esTitle = UI.Text(box, "small", "textDim")
    box.esTitle:SetPoint("TOPLEFT", box, "TOPLEFT", 8, -6)
    box.esRows = {}
    c.esBox = box

    function c:SetTitle(text)
        self.esTitle:SetText(text or "")
    end
    function c:SetEmpty(text)
        self.esOpts.emptyText = text
        self.esEmpty:SetText(text or "")
    end
    function c:SetPoints(points)
        self.esPoints = points or {}
        self:esDraw()
    end
    function c:GetPoints()
        return self.esPoints
    end

    UI.Script(plot, "OnSizeChanged", function() c:esDraw() end, "chart size")
    return c
end

-- Fills the readout box with rows { color, label, value }.
local function showBox(c, title, rows, guideX)
    local box = c.esBox
    box.esTitle:SetText(title or "")
    local width = box.esTitle:GetUnboundedStringWidth()
    local y = -6 - 14
    for i, row in ipairs(rows) do
        local r = box.esRows[i]
        if not r then
            r = {
                dot = UI.Dot(box, 7, row.color, "OVERLAY"),
                label = UI.Text(box, "small", "textDim"),
                value = UI.Text(box, "small", "text", { justify = "RIGHT" }),
            }
            box.esRows[i] = r
        end
        r.dot.esColor = row.color
        r.dot:SetVertexColor(Theme.Color(row.color))
        r.dot:ClearAllPoints()
        r.dot:SetPoint("TOPLEFT", box, "TOPLEFT", 8, y - 4)
        r.label:ClearAllPoints()
        r.label:SetPoint("LEFT", r.dot, "RIGHT", 5, 0)
        r.label:SetText(row.label or "")
        r.value:ClearAllPoints()
        r.value:SetPoint("RIGHT", box, "TOPRIGHT", -8, y - 7.5)   -- same middle as the dot
        r.value:SetText(row.value or "")
        r.dot:Show()
        r.label:Show()
        r.value:Show()
        width = math.max(width, 12 + r.label:GetUnboundedStringWidth() + 14 + r.value:GetUnboundedStringWidth())
        y = y - 15
    end
    for i = #rows + 1, #box.esRows do
        local r = box.esRows[i]
        r.dot:Hide()
        r.label:Hide()
        r.value:Hide()
    end
    box:SetSize(math.floor(width + 16 + 0.5), -y + 6)
    -- Beside the guide, on whichever side has room.
    box:ClearAllPoints()
    local plotW = c.esPlot:GetWidth()
    if guideX + 10 + box:GetWidth() <= plotW then
        box:SetPoint("TOPLEFT", c.esPlot, "TOPLEFT", guideX + 10, -2)
    else
        box:SetPoint("TOPRIGHT", c.esPlot, "TOPLEFT", guideX - 10, -2)
    end
    box:Show()
end

local function hideHover(c)
    c.esGuide:Hide()
    for _, d in pairs(c.esHoverDots) do d:Hide() end
    c.esBox:Hide()
    c.esHoverIndex = nil
end

-- One invisible column per point. They take mouse motion only, so clicks
-- still reach whatever is under the chart.
local function placeColumns(c, n, x0Of, x1Of)
    for i = 1, n do
        local col = c.esCols[i]
        if not col then
            col = CreateFrame("Frame", nil, c.esPlot)
            if col.SetMouseClickEnabled then
                col:SetMouseClickEnabled(false)
                col:SetMouseMotionEnabled(true)
            else
                col:EnableMouse(true)
            end
            col.esIndex = i
            col:SetScript("OnEnter", G(function(self) c:esHover(self.esIndex) end, "chart hover"))
            col:SetScript("OnLeave", G(function() c:esHover(nil) end, "chart leave"))
            c.esCols[i] = col
        end
        local a, b = x0Of(i), x1Of(i)
        col:ClearAllPoints()
        col:SetPoint("TOPLEFT", c.esPlot, "TOPLEFT", a, 0)
        col:SetPoint("BOTTOMLEFT", c.esPlot, "BOTTOMLEFT", a, 0)
        col:SetWidth(math.max(1, b - a))
        col:Show()
    end
    for i = n + 1, #c.esCols do c.esCols[i]:Hide() end
end

local function hoverDot(c, s, color, x, y)
    local d = c.esHoverDots[s]
    if not d then
        d = c.esPlot:CreateTexture(nil, "OVERLAY", nil, 2)
        d:SetTexture(Theme.CIRCLE)
        d:SetSize(8, 8)
        c.esHoverDots[s] = d
    end
    d:SetVertexColor(Theme.Color(color))
    d:ClearAllPoints()
    d:SetPoint("CENTER", c.esPlot, "BOTTOMLEFT", x, y)
    d:Show()
end

local function drawXLabels(c, n, centerOf)
    if not c.esOpts.xLabels or n == 0 then return end
    local W = c.esPlot:GetWidth()
    local slot = W / n
    local step = math.max(1, math.ceil(28 / math.max(slot, 1)))
    for i = 1, n do
        if (n - i) % step == 0 then
            local fs = take(c, "xl")
            fs:ClearAllPoints()
            fs:SetPoint("TOP", c.esPlot, "BOTTOMLEFT", centerOf(i), -2)
            fs:SetText(shortX(c.esPoints[i]))
        end
    end
end

---------------------------------------------------------------------------
-- Line chart
---------------------------------------------------------------------------

-- opts (besides the shared ones):
--   series = { { key, label, color = token (default "highlight"), thickness (2),
--                dashed = true, area = true (soft fill under the line), alpha,
--                z = draw order 0-7 (higher on top; default the series' position) }, ... }
--   fromZero = true   the value axis starts at 0 (gold over time)
--   baseline = false  no bottom rule (default: drawn in "line")
-- Methods: :SetPoints(points), :SetSeries(series), :SetTitle(text),
--   :SetEmpty(text), :GetPoints().
function Charts.Line(parent, opts)
    opts = opts or {}
    local c = makeBase(parent, opts)
    c.esSeries = opts.series or {
        { key = "value", label = "value", color = "highlight", thickness = 2, area = true },
    }

    local function legendEntries()
        local list = {}
        for _, s in ipairs(c.esSeries) do
            list[#list + 1] = { color = s.color or "highlight", label = s.label or s.key }
        end
        return list
    end
    if opts.legend then buildLegend(c, legendEntries()) end

    function c:SetSeries(series)
        self.esSeries = series or {}
        if opts.legend then buildLegend(self, legendEntries()) end
        self:esDraw()
    end

    function c:esDraw()
        local plot = self.esPlot
        local W, H = plot:GetWidth(), plot:GetHeight()
        local pts = self.esPoints
        local n = #pts
        beginDraw(self)
        hideHover(self)

        -- Value range over every drawable value.
        local lo, hi
        for i = 1, n do
            for _, s in ipairs(self.esSeries) do
                local v = pts[i][s.key]
                if valid(v) then
                    if not lo or v < lo then lo = v end
                    if not hi or v > hi then hi = v end
                end
            end
        end
        if not lo or W < 2 or H < 2 then
            self.esEmpty:SetShown(not lo)
            placeColumns(self, 0)
            endDraw(self)
            return
        end
        self.esEmpty:Hide()

        local pad = (hi - lo) * 0.06
        if pad <= 0 then pad = math.max(1, math.abs(hi) * 0.05) end
        lo, hi = lo - pad, hi + pad
        if opts.fromZero and lo > 0 then lo = 0 end
        local top = H - 2  -- keep thick lines inside the plot
        local function X(i)
            if n == 1 then return W / 2 end
            return (i - 1) / (n - 1) * W
        end
        local function Y(v)
            return 1 + (v - lo) / (hi - lo) * (top - 1)
        end
        self.esX, self.esY = X, Y

        local stripW = math.max(2, W / 120)
        for s, ser in ipairs(self.esSeries) do
            local color = ser.color or "highlight"
            local thick = ser.thickness or 2
            for i = 1, n do
                local a = pts[i][ser.key]
                local b = (i < n) and pts[i + 1][ser.key] or nil
                local okA, okB = valid(a), valid(b)
                if okA and okB then
                    local x0, y0, x1, y1 = X(i), Y(a), X(i + 1), Y(b)
                    -- Soft fill under the line, in thin vertical strips.
                    if ser.area then
                        local x = x0
                        while x < x1 - 0.01 do
                            local w = math.min(stripW, x1 - x)
                            local h = y0 + (y1 - y0) * ((x + w / 2 - x0) / (x1 - x0))
                            local tex = take(self, "strip")
                            tex:ClearAllPoints()
                            tex:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", x, 0)
                            tex:SetSize(w, math.max(0.5, h))
                            Theme.Gradient(tex, "DOWN", color, color, 0.22, 0)
                            x = x + w
                        end
                    end
                    local dx, dy = x1 - x0, y1 - y0
                    local len = math.sqrt(dx * dx + dy * dy)
                    if ser.dashed and len > 0 then
                        local t = 0
                        while t < len do
                            local t2 = math.min(t + DASH, len)
                            local line = take(self, "line", ser.z or s)
                            line:SetThickness(thick)
                            line:SetColorTexture(Theme.Color(color, ser.alpha))
                            line:SetStartPoint("BOTTOMLEFT", plot, x0 + dx * t / len, y0 + dy * t / len)
                            line:SetEndPoint("BOTTOMLEFT", plot, x0 + dx * t2 / len, y0 + dy * t2 / len)
                            t = t2 + GAP
                        end
                    else
                        local line = take(self, "line", ser.z or s)
                        line:SetThickness(thick)
                        line:SetColorTexture(Theme.Color(color, ser.alpha))
                        line:SetStartPoint("BOTTOMLEFT", plot, x0, y0)
                        line:SetEndPoint("BOTTOMLEFT", plot, x1, y1)
                    end
                elseif okA then
                    -- A point with no drawable neighbour on either side: a dot.
                    local prev = (i > 1) and pts[i - 1][ser.key] or nil
                    if not valid(prev) then
                        local d = take(self, "dot")
                        local size = thick + 3
                        d:SetSize(size, size)
                        d:SetVertexColor(Theme.Color(color, ser.alpha))
                        d:ClearAllPoints()
                        d:SetPoint("CENTER", plot, "BOTTOMLEFT", X(i), Y(a))
                    end
                end
            end
        end

        if opts.baseline ~= false then
            local base = take(self, "rule")
            base:ClearAllPoints()
            base:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", 0, 0)
            base:SetPoint("BOTTOMRIGHT", plot, "BOTTOMRIGHT", 0, 0)
            base:SetHeight(1)
            Theme.Fill(base, "line")
        end

        -- Hover columns: from the midpoint before to the midpoint after.
        local function colLeft(i)
            if n == 1 then return 0 end
            return (i == 1) and 0 or (X(i - 1) + X(i)) / 2
        end
        local function colRight(i)
            if n == 1 then return W end
            return (i == n) and W or (X(i) + X(i + 1)) / 2
        end
        placeColumns(self, n, colLeft, colRight)
        drawXLabels(self, n, X)
        endDraw(self)
    end

    function c:esHover(i)
        local point = i and self.esPoints[i]
        if not point or not self.esX then
            hideHover(self)
            if opts.onHover then opts.onHover(nil, nil, self) end
            return
        end
        self.esHoverIndex = i
        local x = self.esX(i)
        local guide = self.esGuide
        guide:ClearAllPoints()
        guide:SetPoint("TOP", self.esPlot, "TOPLEFT", x, 0)
        guide:SetPoint("BOTTOM", self.esPlot, "BOTTOMLEFT", x, 0)
        Theme.Fill(guide, "text", 0.35)
        guide:Show()
        local rows = {}
        for s, ser in ipairs(self.esSeries) do
            local v = point[ser.key]
            local color = ser.color or "highlight"
            if valid(v) then
                hoverDot(self, s, color, x, self.esY(v))
                rows[#rows + 1] = { color = color, label = ser.label or ser.key,
                                    value = self.esFormatValue(v, ser.key, point) }
            else
                if self.esHoverDots[s] then self.esHoverDots[s]:Hide() end
                rows[#rows + 1] = { color = color, label = ser.label or ser.key, value = "-" }
            end
        end
        showBox(self, self.esFormatX(point), rows, x)
        if opts.onHover then opts.onHover(point, i, self) end
    end

    -- Repaint on every theme change (colours are read while drawing).
    Theme.Register(c, function(self) self:esDraw() end)
    return c
end

---------------------------------------------------------------------------
-- Bar chart
---------------------------------------------------------------------------

-- opts (besides the shared ones):
--   up = { label, color = "highlight", color2 = "highlight2" }   bars above the line
--   down = { label, color = "warn" }                              bars below the line (optional)
--   downShare = 0.3   share of the height below the line when any down value exists
--   maxBarWidth = 26
-- Points: { x, label, up = number, down = number } (down drawn as a positive size below the line).
-- Methods: :SetPoints(points), :SetTitle(text), :SetEmpty(text), :GetPoints().
function Charts.Bars(parent, opts)
    opts = opts or {}
    opts.up = opts.up or { label = "in" }
    local c = makeBase(parent, opts)
    c.esUpBars, c.esDownBars = {}, {}

    if opts.legend then
        local entries = { { color = opts.up.color or "highlight", label = opts.up.label or "in" } }
        if opts.down then
            entries[2] = { color = opts.down.color or "warn", label = opts.down.label or "out" }
        end
        buildLegend(c, entries)
    end

    function c:esDraw()
        local plot = self.esPlot
        local W, H = plot:GetWidth(), plot:GetHeight()
        local pts = self.esPoints
        local n = #pts
        beginDraw(self)
        hideHover(self)
        wipe(self.esUpBars)
        wipe(self.esDownBars)

        local upMax, downMax = 0, 0
        for i = 1, n do
            local u, d = pts[i].up, pts[i].down
            if valid(u) and u > upMax then upMax = u end
            if valid(d) and d > downMax then downMax = d end
        end
        if (upMax <= 0 and downMax <= 0) or W < 2 or H < 2 then
            self.esEmpty:SetShown(upMax <= 0 and downMax <= 0)
            placeColumns(self, 0)
            endDraw(self)
            return
        end
        self.esEmpty:Hide()

        local share = (downMax > 0) and (opts.downShare or 0.3) or 0
        local base = math.floor(H * share + 0.5)
        -- One scale for both directions, so a 10g bar is the same size up or down.
        local perUnit = math.huge
        if upMax > 0 then perUnit = math.min(perUnit, (H - base - 1) / upMax) end
        if downMax > 0 then perUnit = math.min(perUnit, (base - 1) / downMax) end
        self.esBase = base

        local slot = W / n
        local bw = math.max(2, math.min(slot * 0.7, opts.maxBarWidth or 26))
        local upC = opts.up.color or "highlight"
        local upC2 = opts.up.color2 or "highlight2"
        local downC = (opts.down and opts.down.color) or "warn"
        local function center(i) return (i - 0.5) * slot end
        self.esCenter = center

        for i = 1, n do
            local u, d = pts[i].up, pts[i].down
            if valid(u) and u > 0 then
                local tex = take(self, "bar")
                tex:ClearAllPoints()
                tex:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", center(i) - bw / 2, base)
                tex:SetSize(bw, math.max(1, u * perUnit))
                Theme.Gradient(tex, "DOWN", upC, upC2)
                tex:SetAlpha(1)
                self.esUpBars[i] = tex
            end
            if valid(d) and d > 0 then
                local h = math.max(1, d * perUnit)
                local tex = take(self, "dbar")
                tex:ClearAllPoints()
                tex:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", center(i) - bw / 2, base - h)
                tex:SetSize(bw, h)
                Theme.Fill(tex, downC, 0.85)
                tex:SetAlpha(1)
                self.esDownBars[i] = tex
            end
        end

        local rule = take(self, "rule")
        rule:ClearAllPoints()
        rule:SetPoint("BOTTOMLEFT", plot, "BOTTOMLEFT", 0, base)
        rule:SetPoint("BOTTOMRIGHT", plot, "BOTTOMLEFT", W, base)
        rule:SetHeight(1)
        Theme.Fill(rule, "border")
        rule:SetAlpha(1)

        placeColumns(self, n, function(i) return (i - 1) * slot end, function(i) return i * slot end)
        drawXLabels(self, n, center)
        endDraw(self)
    end

    local function dimOthers(self, keep)
        for i, tex in pairs(self.esUpBars) do tex:SetAlpha((keep and i ~= keep) and 0.45 or 1) end
        for i, tex in pairs(self.esDownBars) do tex:SetAlpha((keep and i ~= keep) and 0.45 or 1) end
    end

    function c:esHover(i)
        local point = i and self.esPoints[i]
        if not point or not self.esCenter then
            hideHover(self)
            dimOthers(self, nil)
            if opts.onHover then opts.onHover(nil, nil, self) end
            return
        end
        self.esHoverIndex = i
        dimOthers(self, i)
        local rows = {}
        rows[1] = { color = opts.up.color or "highlight", label = opts.up.label or "in",
                    value = valid(point.up) and self.esFormatValue(point.up, "up", point) or "-" }
        if opts.down then
            rows[2] = { color = opts.down.color or "warn", label = opts.down.label or "out",
                        value = valid(point.down) and self.esFormatValue(point.down, "down", point) or "-" }
        end
        showBox(self, self.esFormatX(point), rows, self.esCenter(i))
        if opts.onHover then opts.onHover(point, i, self) end
    end

    Theme.Register(c, function(self) self:esDraw() end)
    return c
end

---------------------------------------------------------------------------
-- Price history for the Browse detail chart (and the tooltip later):
-- lowest each per day, and the usual price as it stood on that day
-- (median of the last 14 lows with at least 3 of them, else that day's
-- low). Older days may draw on weekly points from Prices.GetHistory, so
-- today's point takes Prices.GetUsual itself, to match the table, tooltip
-- and Sell rules.
-- Returns { { x = day, low = copper|nil, usual = copper|nil }, ... } for
-- the last `days` days (default 14), oldest first; empty without Prices.
---------------------------------------------------------------------------

local USUAL_WINDOW = 14

function Charts.PricePoints(itemID, days)
    days = days or 14
    local out = {}
    if not itemID or not ns.Prices.GetHistory then return out end
    local history = ns.Prices.GetHistory(itemID, days + USUAL_WINDOW - 1) or {}
    local byDay = {}
    for _, h in ipairs(history) do
        local day = h.day or h[1]
        local low = h.min or h[2]
        if valid(day) and valid(low) then byDay[day] = low end
    end
    local today = ns.Data.Day()
    local window = {}
    for day = today - days + 1, today do
        wipe(window)
        for d = day - USUAL_WINDOW + 1, day do
            if byDay[d] then window[#window + 1] = byDay[d] end
        end
        local usual
        if #window >= 3 then
            table.sort(window)
            local m = #window
            if m % 2 == 1 then
                usual = window[(m + 1) / 2]
            else
                usual = math.floor((window[m / 2] + window[m / 2 + 1]) / 2 + 0.5)
            end
        else
            usual = byDay[day]
        end
        if day == today and ns.Prices.GetUsual then
            local u = ns.Prices.GetUsual(itemID)
            usual = valid(u) and u or nil
        end
        out[#out + 1] = { x = day, low = byDay[day], usual = usual }
    end
    return out
end

-- The series Browse uses with PricePoints (lowest vs usual, as in the mockup).
function Charts.PriceSeries()
    return {
        { key = "low", label = "lowest", color = "highlight", thickness = 2, area = true, z = 2 },
        { key = "usual", label = "usual", color = "textDim", thickness = 1.5, dashed = true, z = 1 },
    }
end
