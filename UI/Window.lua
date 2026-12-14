-- EmberSoul Coffers: the main window (GPL-3.0, see Core.lua).
--
-- One plain, unprotected frame, EmberSoulCoffersFrame (the name is needed
-- for UISpecialFrames, so Escape closes it). Built on first show:
--   * a 2-px top edge (accentA -> accentB),
--   * a title bar: emblem, "EmberSoul Coffers" in the heading font, title
--     widgets from other modules (scan age, Full scan), gold on hand,
--     Settings and Close,
--   * a left nav built from registered pages and nav groups, with sidebar
--     cards stacked at its foot (the market card on every page; cards
--     registered with def.pages show only on those pages),
--   * the content area (a group header with a segmented control for grouped
--     pages such as the Auction House),
--   * a status bar along the bottom.
-- Position is saved on drag stop (clamped to the screen); scale and
-- background opacity follow the theme. The window resizes from a grip in
-- the bottom-right corner (MIN_W x MIN_H up to the screen); the size is
-- saved in settings.window.w/h and "WindowResized" (width, height) fires
-- when a resize ends and on show. Everything inside follows by anchors. Open and close fade (and slide) with
-- the motion tokens; page switches fade the new page in.
-- Embedded mode (Window.SetEmbedded) puts the window where the game's
-- Auction House would open. Nothing switches it on yet: it waits for the
-- owner's decision.

local ADDON, ns = ...
local Window = ns.Window
local UI = ns.UI
local Theme = ns.Theme
local Data = ns.Data

local FRAME_NAME = "EmberSoulCoffersFrame"
local MIN_W, MIN_H = 940, 600          -- smallest the window may get
local DEFAULT_W, DEFAULT_H = 1200, 760 -- first-open size (clamped to the screen)
local GRIP_SIZE = 14
local EDGE_H, TITLE_H, STATUS_H, NAV_W = 2, 40, 24, 180
local NAV_ITEM_H, NAV_GAP = 34, 4
local GROUP_HEADER_H = 30
local PAD_X, PAD_Y = 18, 14
-- Where the game opens a left-hand panel such as the Auction House
-- (UIPanelLayoutFrame.lua:3-4: TOP_OFFSET -116, LEFT_OFFSET 16).
local EMBED_LEFT, EMBED_TOP = 16, -116
-- Status segments with order >= RIGHT_ORDER sit on the right of the bar.
local RIGHT_ORDER = 1000
local STATUS_ORDER = { ah = 10, queue = 20, scan = 30, char = RIGHT_ORDER }
local STATUS_PAD_L, STATUS_PAD_R = 14, 10 + GRIP_SIZE  -- the right pad clears the grip
local STATUS_GAP, STATUS_DOT, STATUS_DOT_GAP = 18, 7, 6
local STATUS_MIN_SEG = 60   -- a segment squeezed below this many pixels is hidden
local MIDDOT = " \194\183 "

local pages = {}          -- id -> { id, def, frame, built, esVisible }
local groups = {}         -- id -> { id, def, last }
local titleWidgets = {}   -- id -> { id, order, build, frame }
local sidebars = {}       -- id -> { id, order, build, frame }
local status = {}         -- key -> { key, text, color, order }
local statusRegions = {}  -- key -> { fs, dot }
local groupNotes = {}     -- groupID -> { text, kind }

local frame               -- EmberSoulCoffersFrame once built
local current             -- id of the selected page
local closing = false     -- true while the close fade runs
local embedded            -- nil, or an anchor spec while the AH has us embedded
local strata = "MEDIUM"
local navDirty = true
local goldWidget, marketCard, keyButton

local function T() return Theme.tokens end

-- A settings-style glyph (two sliders) for the title bar's Settings button.
-- Added to the kit's glyph table; drawn with lines like the others.
if UI.GLYPHS and not UI.GLYPHS.sliders then
    UI.GLYPHS.sliders = {
        { -0.5, 0.22, 0.5, 0.22 }, { 0.2, 0.42, 0.2, 0.02 },
        { -0.5, -0.22, 0.5, -0.22 }, { -0.2, -0.02, -0.2, -0.42 },
    }
end
-- The resize grip: three diagonal strokes in the lower-right corner.
if UI.GLYPHS and not UI.GLYPHS.resizeGrip then
    UI.GLYPHS.resizeGrip = {
        { -0.5, -0.5, 0.5, 0.5 }, { -0.1, -0.5, 0.5, 0.1 }, { 0.3, -0.5, 0.5, -0.3 },
    }
end

---------------------------------------------------------------------------
-- Registries: pages, nav groups, title widgets, sidebars
---------------------------------------------------------------------------

local function byOrder(a, b)
    local oa, ob = a.order or 100, b.order or 100
    if oa ~= ob then return oa < ob end
    return tostring(a.id) < tostring(b.id)
end

local function ensureGroup(gid)
    local g = groups[gid]
    if not g then
        g = { id = gid, def = { title = gid, order = 100 } }
        groups[gid] = g
    end
    return g
end

-- The pages of a group, sorted by order.
local function groupPages(gid)
    local list = {}
    for _, page in pairs(pages) do
        if page.def.navGroup == gid then
            list[#list + 1] = { id = page.id, order = page.def.order, page = page }
        end
    end
    table.sort(list, byOrder)
    for i = 1, #list do list[i] = list[i].page end
    return list
end

-- Nav entries: top-level pages and groups that have pages, sorted by order.
local function navEntries()
    local list = {}
    local seen = {}
    for _, page in pairs(pages) do
        local gid = page.def.navGroup
        if gid then
            if not seen[gid] then
                seen[gid] = true
                local g = ensureGroup(gid)
                list[#list + 1] = { kind = "group", id = gid, order = g.def.order, title = g.def.title or gid,
                                    icon = g.def.icon, atlas = g.def.atlas, bottom = g.def.navBottom and true or false }
            end
        else
            list[#list + 1] = { kind = "page", id = page.id, order = page.def.order, title = page.def.title or page.id,
                                icon = page.def.icon, atlas = page.def.atlas, bottom = page.def.navBottom and true or false }
        end
    end
    table.sort(list, byOrder)
    return list
end

-- A page id from a page id, a group id, or nil (the saved page, else the
-- first page by nav order).
local function resolve(id)
    if id and pages[id] then return id end
    if id and groups[id] then
        local g = groups[id]
        if g.last and pages[g.last] then return g.last end
        local list = groupPages(id)
        if list[1] then return list[1].id end
    end
    if id == nil then
        local saved = Data.Get("window.page")
        if saved and saved ~= id then
            -- A noRemember page saved by an older version is skipped too.
            local skip = pages[saved] and pages[saved].def.noRemember
            local r = (pages[saved] or groups[saved]) and not skip and resolve(saved)
            if r then return r end
        end
    end
    local first = navEntries()[1]
    if not first then return nil end
    if first.kind == "page" then return first.id end
    local list = groupPages(first.id)
    return list[1] and list[1].id or nil
end

local refreshNav, refreshTitleWidgets, refreshSidebars -- defined below

-- def: { title, icon, atlas, order, navGroup, navBottom, noRemember, build(parent, page), onShow(page), onHide(page) }
-- noRemember = true: the window does not save this page as the one to
-- reopen on (settings.window.page keeps the page before it).
-- navBottom = true puts a top-level page in the nav's bottom slot, just
-- above the sidebar cards (Appearance, order 890, sits above Settings, 900).
function Window.RegisterPage(id, def)
    if type(id) ~= "string" or type(def) ~= "table" then
        ns.Print("a page was registered without an id or definition; skipped.")
        return nil
    end
    local page = pages[id]
    if page then
        if page.built then return page end
        page.def = def
    else
        page = { id = id, def = def, frame = nil, built = false }
        pages[id] = page
    end
    if def.navGroup then ensureGroup(def.navGroup) end
    navDirty = true
    if frame then refreshNav() end
    return page
end

-- def: { title, icon, atlas, order, navBottom }
function Window.RegisterNavGroup(id, def)
    if type(id) ~= "string" then return nil end
    local g = ensureGroup(id)
    g.def = type(def) == "table" and def or { title = id }
    navDirty = true
    if frame then refreshNav() end
    return g
end

-- def: { order, build(parent) -> frame }. Right side of the title bar.
function Window.RegisterTitleWidget(id, def)
    if type(id) ~= "string" or type(def) ~= "table" then return end
    local old = titleWidgets[id]
    if old and old.frame then return end
    titleWidgets[id] = { id = id, order = def.order, build = def.build }
    if frame then refreshTitleWidgets() end
end

-- def: { order, pages, build(parent) -> frame }. Stacked at the foot of the
-- nav; the frame sets its own height, Window sets its width.
-- pages = a set of page ids ({ recipes = true }) the card shows on; nil means
-- every page (the market card). On each page switch only the matching cards
-- show and the stack is relaid (highest order lowest, so the market card,
-- order 100, stays at the foot). Hidden cards keep their frames.
function Window.RegisterSidebar(id, def)
    if type(id) ~= "string" or type(def) ~= "table" then return end
    local old = sidebars[id]
    if old and old.frame then return end
    local pageSet = type(def.pages) == "table" and def.pages or nil
    sidebars[id] = { id = id, order = def.order, build = def.build, pages = pageSet }
    if frame then refreshSidebars() end
end

function Window.GetPage(id)
    return pages[id]
end

function Window.CurrentPage()
    return current
end

---------------------------------------------------------------------------
-- Position, scale, strata, embedded mode
---------------------------------------------------------------------------

local function applyPosition()
    if not frame then return end
    frame:ClearAllPoints()
    if embedded then
        local s = frame:GetScale()
        if not s or s <= 0 then s = 1 end
        local e = embedded
        local point = e.point or "TOPLEFT"
        frame:SetPoint(point, e.relativeTo or UIParent, e.relativePoint or point,
            e.x or (EMBED_LEFT / s), e.y or (EMBED_TOP / s))
        return
    end
    local w = Data.Get("window")
    local point = (w and type(w.point) == "string") and w.point or "CENTER"
    local x = (w and tonumber(w.x)) or 0
    local y = (w and tonumber(w.y)) or 0
    frame:SetPoint(point, UIParent, point, x, y)
end

-- Saves the position as an offset of our centre from UIParent's centre.
local function savePosition()
    if not frame then return end
    frame:SetUserPlaced(false)   -- we keep the position, not the client's layout file
    if embedded then return end  -- a move while embedded is not saved
    local cx, cy = frame:GetCenter()
    local ux, uy = UIParent:GetCenter()
    if not (cx and ux) then return end
    local ratio = UIParent:GetEffectiveScale() / frame:GetEffectiveScale()
    local x = math.floor(cx - ux * ratio + 0.5)
    local y = math.floor(cy - uy * ratio + 0.5)
    frame:ClearAllPoints()
    frame:SetPoint("CENTER", UIParent, "CENTER", x, y)
    local w = Data.Get("window")
    if type(w) == "table" then
        w.point, w.x, w.y = "CENTER", x, y
    end
end

-- Size limits in the window's own coordinates: at least MIN_W x MIN_H, at
-- most the screen (UIParent's size, allowing for our scale). On a screen
-- smaller than the minimum, the screen wins.
local function sizeBounds()
    local ratio = UIParent:GetEffectiveScale() / frame:GetEffectiveScale()
    local maxW = math.floor((UIParent:GetWidth() or MIN_W) * ratio)
    local maxH = math.floor((UIParent:GetHeight() or MIN_H) * ratio)
    if maxW <= 0 then maxW = MIN_W end
    if maxH <= 0 then maxH = MIN_H end
    return math.min(MIN_W, maxW), math.min(MIN_H, maxH), maxW, maxH
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Applies the saved size (or the default), clamped to the bounds. A saved
-- size that no longer fits is shown clamped; the saved value is kept, so a
-- smaller scale later gets it back.
local function applySize()
    if not frame then return end
    local minW, minH, maxW, maxH = sizeBounds()
    frame:SetResizeBounds(minW, minH, maxW, maxH)
    local w = Data.Get("window")
    local sw = (type(w) == "table" and tonumber(w.w)) or DEFAULT_W
    local sh = (type(w) == "table" and tonumber(w.h)) or DEFAULT_H
    frame:SetSize(clamp(math.floor(sw + 0.5), minW, maxW), clamp(math.floor(sh + 0.5), minH, maxH))
end

local function saveSize()
    if not frame then return end
    local w = Data.Get("window")
    if type(w) == "table" then
        w.w = math.floor(frame:GetWidth() + 0.5)
        w.h = math.floor(frame:GetHeight() + 0.5)
    end
end

local function fireResized()
    if not frame then return end
    ns.Fire("WindowResized", frame:GetWidth(), frame:GetHeight())
end

-- Puts the window back in the middle of the screen at the default size.
function Window.ResetPosition()
    local w = Data.Get("window")
    if type(w) == "table" then
        w.point, w.x, w.y = "CENTER", 0, 0
        w.w, w.h = DEFAULT_W, DEFAULT_H
    end
    if frame then
        applySize()
        fireResized()
    end
    if not embedded then applyPosition() end
end

-- /coffers reset now also resets the size (replaces Core's default entry).
ns.RegisterSlash("reset", function()
    Window.ResetPosition()
    ns.Print("window position and size reset.")
end, "put the window back in the middle of the screen at its default size")

-- Takeover: "HIGH" while the AH is open, "MEDIUM" after.
function Window.SetStrata(newStrata)
    strata = newStrata or "MEDIUM"
    if frame then frame:SetFrameStrata(strata) end
end

-- Embedded mode: on = true puts the window where the game opens its
-- Auction House (top-left panel slot); where = { point, relativeTo,
-- relativePoint, x, y } overrides the spot. on = false goes back to the
-- saved position. Moves made while embedded are not saved.
function Window.SetEmbedded(on, where)
    if on then
        embedded = type(where) == "table" and where or {}
    else
        embedded = nil
    end
    applyPosition()
end

function Window.IsEmbedded()
    return embedded ~= nil
end

---------------------------------------------------------------------------
-- Pages
---------------------------------------------------------------------------

local function pageHost(page)
    if page.def.navGroup then return frame.esGroupHost end
    return frame.esContent
end

local function ensureBuilt(page)
    if not page.frame then
        local host = pageHost(page)
        local pf = CreateFrame("Frame", nil, host)
        pf:SetAllPoints(host)
        pf:Hide()
        page.frame = pf
    end
    if not page.built then
        page.built = true
        if page.def.build then
            ns.Call(page.def.build, "page " .. page.id, page.frame, page)
        end
    end
end

local function pageVisible(page)
    if page.esVisible then return end
    page.esVisible = true
    if page.def.onShow then ns.Call(page.def.onShow, "page " .. page.id, page) end
    ns.Fire("PageShown", page.id)
end

local function pageHidden(page)
    if not page.esVisible then return end
    page.esVisible = false
    if page.def.onHide then ns.Call(page.def.onHide, "page " .. page.id, page) end
    ns.Fire("PageHidden", page.id)
end

local function updateGroupNote(gid)
    local gh = frame.esGroupHeader
    local note = groupNotes[gid]
    if note and note.text and note.text ~= "" then
        gh.esNote:SetPill(note.text, note.kind or "neutral")
        gh.esNote:Show()
    else
        gh.esNote:Hide()
    end
end

local function updateGroupHeader(page)
    local gh = frame.esGroupHeader
    local gid = page and page.def.navGroup
    if not gid then
        gh:Hide()
        return
    end
    local g = ensureGroup(gid)
    gh.esTitle:SetText(g.def.title or gid)
    local items = {}
    for _, p in ipairs(groupPages(gid)) do
        items[#items + 1] = { value = p.id, label = p.def.title or p.id }
    end
    gh.esSeg:SetItems(items)
    gh.esSeg:SetValue(page.id)
    updateGroupNote(gid)
    gh:Show()
end

-- The right-aligned note in a group's header, e.g. "Live · at the
-- auctioneer". kind: a UI.Pill kind ("good", "warn", "bad", "accent",
-- "neutral"; default "neutral"). nil text removes it.
function Window.SetGroupNote(groupID, text, kind)
    if text == nil then
        groupNotes[groupID] = nil
    else
        groupNotes[groupID] = { text = tostring(text), kind = kind }
    end
    if frame and current and pages[current] and pages[current].def.navGroup == groupID then
        updateGroupNote(groupID)
    end
end

local function selectPage(id)
    local page = pages[id]
    if not page then return end
    local prev = current and pages[current]
    if page.def.navGroup then ensureGroup(page.def.navGroup).last = id end
    local shown = frame:IsShown()
    if prev and prev ~= page then
        pageHidden(prev)
        if prev.frame then prev.frame:Hide() end
    end
    current = id
    -- def.noRemember (Settings): not saved, so the window reopens on the
    -- last page that was.
    local w = Data.Get("window")
    if type(w) == "table" and not page.def.noRemember then w.page = id end
    frame.esEmpty:Hide()
    updateGroupHeader(page)
    refreshNav()
    refreshSidebars()   -- page-scoped cards (def.pages) follow the page
    ensureBuilt(page)
    if ns.dead then return end
    if shown then
        if not page.frame:IsShown() then
            UI.FadeIn(page.frame, { dy = T().slideDist })
        end
        pageVisible(page)
    else
        page.frame:Show()   -- becomes visible in the window's OnShow
    end
end

---------------------------------------------------------------------------
-- Nav
---------------------------------------------------------------------------

local function paintNavItem(b, t)
    local on = b.esActive
    if on then
        b.esHl:PaintGradient("RIGHT", "highlight", "highlight", 0.16, 0.02)
        b.esHl:Show()
        b.esMarker:PaintGradient("DOWN", "highlight", "highlight2")
        b.esMarker:Show()
    elseif b.esHover then
        b.esHl:Paint("hover")
        b.esHl:Show()
        b.esMarker:Hide()
    else
        b.esHl:Hide()
        b.esMarker:Hide()
    end
    Theme.ApplyFont(b.esText, "body")
    Theme.TextColor(b.esText, (on or b.esHover) and "text" or "textDim")
    if b.esIcon:IsShown() then
        b.esIcon:SetVertexColor(Theme.Color(on and "highlight" or (b.esHover and "text" or "textDim")))
    end
end

local function navItem(i)
    local nav = frame.esNav
    local b = nav.esItems[i]
    if b then return b end
    b = CreateFrame("Button", nil, nav)
    b:RegisterForClicks("AnyUp")
    b:SetHeight(NAV_ITEM_H)   -- placed by refreshNav (top) or layoutNavBottom
    -- Selected / hover background: a rounded rect at the control radius.
    b.esHl = UI.RoundRect(b, { role = "control" })
    -- Selected marker: a 3-unit bar on the nav's left edge, its right-hand
    -- corners rounded (the mockup's 0 3px 3px 0; square when corners are sharp).
    local mf = CreateFrame("Frame", nil, b)
    mf:SetWidth(3)
    mf:SetPoint("TOPLEFT", b, "TOPLEFT", -8, -8)
    mf:SetPoint("BOTTOMLEFT", b, "BOTTOMLEFT", -8, 8)
    b.esMarker = UI.RoundRect(mf, { role = "small", corners = "RIGHT", layer = "ARTWORK" })
    b.esIcon = b:CreateTexture(nil, "ARTWORK")
    b.esIcon:SetSize(16, 16)
    b.esIcon:SetPoint("LEFT", b, "LEFT", 12, 0)
    b.esIcon:Hide()
    b.esText = b:CreateFontString(nil, "OVERLAY")
    b.esText:SetJustifyH("LEFT")
    b.esText:SetWordWrap(false)
    b.esHover = false
    Theme.Register(b, paintNavItem)   -- sets the font before any text
    UI.Script(b, "OnEnter", function(self) self.esHover = true; paintNavItem(self, T()) end, "nav enter")
    UI.Script(b, "OnLeave", function(self) self.esHover = false; paintNavItem(self, T()) end, "nav leave")
    UI.Script(b, "OnClick", function(self) Window.Show(self.esTarget) end, "nav click")
    nav.esItems[i] = b
    return b
end

-- The bottom-slot entries (navBottom) stack upward from just above the
-- topmost sidebar card (or the nav's foot), the highest order lowest.
local function layoutNavBottom()
    if not frame then return end
    local nav = frame.esNav
    local list = nav.esBottom or {}
    local below = nav.esSideTop
    for k = #list, 1, -1 do
        local b = list[k]
        b:ClearAllPoints()
        if below then
            local gap = (below == nav.esSideTop) and 8 or NAV_GAP
            b:SetPoint("BOTTOMLEFT", below, "TOPLEFT", 0, gap)
            b:SetPoint("BOTTOMRIGHT", below, "TOPRIGHT", 0, gap)
        else
            b:SetPoint("BOTTOMLEFT", nav, "BOTTOMLEFT", 8, 10)
            b:SetPoint("BOTTOMRIGHT", nav, "BOTTOMRIGHT", -8, 10)
        end
        below = b
    end
end

refreshNav = function()
    if not frame then return end
    navDirty = false
    local entries = navEntries()
    local curPage = current and pages[current]
    local curGroup = curPage and curPage.def.navGroup
    local nav = frame.esNav
    local bottom, top = {}, 0
    for i, e in ipairs(entries) do
        local b = navItem(i)
        if e.bottom then
            bottom[#bottom + 1] = b
        else
            top = top + 1
            local y = -12 - (top - 1) * (NAV_ITEM_H + NAV_GAP)
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", nav, "TOPLEFT", 8, y)
            b:SetPoint("TOPRIGHT", nav, "TOPRIGHT", -8, y)
        end
        b.esTarget = e.id
        if e.kind == "group" then
            b.esActive = (curGroup == e.id)
        else
            b.esActive = (current == e.id)
        end
        b.esText:ClearAllPoints()
        if e.icon then
            if e.atlas then b.esIcon:SetAtlas(e.icon) else b.esIcon:SetTexture(e.icon) end
            b.esIcon:Show()
            b.esText:SetPoint("LEFT", b.esIcon, "RIGHT", 10, 0)
        else
            b.esIcon:Hide()
            b.esText:SetPoint("LEFT", b, "LEFT", 12, 0)
        end
        b.esText:SetPoint("RIGHT", b, "RIGHT", -8, 0)
        b.esText:SetText(e.title)
        paintNavItem(b, T())
        b:Show()
    end
    for i = #entries + 1, #nav.esItems do
        nav.esItems[i]:Hide()
    end
    nav.esBottom = bottom
    layoutNavBottom()
end

refreshSidebars = function()
    if not frame then return end
    local nav = frame.esNav
    local list = {}
    for _, s in pairs(sidebars) do
        if not s.frame and not s.failed and s.build then
            local f = ns.Call(s.build, "sidebar " .. s.id, nav)
            if f then s.frame = f else s.failed = true end
        end
        if s.frame then
            if not s.pages or (current and s.pages[current]) then
                list[#list + 1] = s
            else
                s.frame:Hide()
            end
        end
    end
    table.sort(list, byOrder)
    -- Highest order at the bottom, the rest stacked above it.
    local prev
    for i = #list, 1, -1 do
        local f = list[i].frame
        f:ClearAllPoints()
        if prev then
            f:SetPoint("BOTTOMLEFT", prev, "TOPLEFT", 0, 8)
            f:SetPoint("BOTTOMRIGHT", prev, "TOPRIGHT", 0, 8)
        else
            f:SetPoint("BOTTOMLEFT", nav, "BOTTOMLEFT", 8, 10)
            f:SetPoint("BOTTOMRIGHT", nav, "BOTTOMRIGHT", -8, 10)
        end
        f:Show()
        prev = f
    end
    nav.esSideTop = prev   -- bottom-slot nav entries sit above it
    layoutNavBottom()
end

refreshTitleWidgets = function()
    if not frame then return end
    local bar = frame.esBar
    local list = {}
    for _, w in pairs(titleWidgets) do
        if not w.frame and not w.failed and w.build then
            local f = ns.Call(w.build, "title widget " .. w.id, bar)
            if f then w.frame = f else w.failed = true end
        end
        if w.frame then list[#list + 1] = w end
    end
    table.sort(list, byOrder)
    -- Highest order nearest the Settings button, the rest to its left.
    local prev = bar.esSettings
    for i = #list, 1, -1 do
        local f = list[i].frame
        f:ClearAllPoints()
        f:SetPoint("RIGHT", prev, "LEFT", -8, 0)
        f:Show()
        prev = f
    end
end

---------------------------------------------------------------------------
-- Status bar. Segments are chained by anchors, so a font change needs no
-- re-measuring. Left: ascending order; right (order >= 1000): from the edge.
---------------------------------------------------------------------------

local function regionsFor(key)
    local r = statusRegions[key]
    if not r then
        local sb = frame.esStatusBar
        r = { dot = UI.Dot(sb, 7, "textDim", "OVERLAY"), fs = UI.Text(sb, "small", "textDim") }
        statusRegions[key] = r
    end
    return r
end

-- The text width a segment gets in `room` pixels (dot included): its
-- natural width, or less (ellipsis), or nil when under STATUS_MIN_SEG.
local function fitStatus(r, room)
    local textRoom = room - r.dotW
    if textRoom >= r.textW then return r.textW end
    if textRoom >= STATUS_MIN_SEG then return math.floor(textRoom) end
    return nil
end

local function hideStatus(r)
    r.dot:Hide()
    r.fs:Hide()
end

-- Segments never overlap: right segments (order >= 1000) take their
-- natural width from the right edge, then the left ones share what is left
-- in order. A segment that does not fit is cut to one line with an
-- ellipsis; one that would be narrower than STATUS_MIN_SEG is hidden.
-- Hovering the bar shows every segment in full.
local function layoutStatus()
    if not frame then return end
    local sb = frame.esStatusBar
    local list = {}
    for _, s in pairs(status) do list[#list + 1] = { id = s.key, order = s.order, s = s } end
    table.sort(list, byOrder)
    for key, r in pairs(statusRegions) do
        if not status[key] then hideStatus(r) end
    end
    local left, right = {}, {}
    for _, item in ipairs(list) do
        local s = item.s
        local r = regionsFor(s.key)
        r.fs:SetText(s.text)
        r.fs:ClearAllPoints()
        r.dot:ClearAllPoints()
        if s.color then
            r.dot.esColor = s.color
            r.dot:SetVertexColor(Theme.Color(s.color))
        end
        r.dotW = s.color and (STATUS_DOT + STATUS_DOT_GAP) or 0
        r.textW = math.ceil(r.fs:GetUnboundedStringWidth() or 0) + 1
        if s.order >= RIGHT_ORDER then
            table.insert(right, 1, { s = s, r = r })   -- highest order first (rightmost)
        else
            left[#left + 1] = { s = s, r = r }
        end
    end
    local barW = sb:GetWidth() or 0
    if barW <= 0 then barW = frame:GetWidth() - 2 end
    local room = barW - STATUS_PAD_L - STATUS_PAD_R

    local prev
    for _, e in ipairs(right) do
        local r = e.r
        local tw = fitStatus(r, room)
        if tw then
            r.fs:SetWidth(tw)
            if prev then
                r.fs:SetPoint("RIGHT", prev, "LEFT", -STATUS_GAP, 0)
            else
                r.fs:SetPoint("RIGHT", sb, "RIGHT", -STATUS_PAD_R, 0)
            end
            r.fs:Show()
            prev = r.fs
            if e.s.color then
                r.dot:SetPoint("RIGHT", r.fs, "LEFT", -STATUS_DOT_GAP, 0)
                r.dot:Show()
                prev = r.dot
            else
                r.dot:Hide()
            end
            room = room - r.dotW - tw - STATUS_GAP
        else
            hideStatus(r)
        end
    end

    prev = nil
    for _, e in ipairs(left) do
        local r = e.r
        local tw = fitStatus(r, room)
        if tw then
            local first = r.fs
            r.fs:SetWidth(tw)
            if e.s.color then
                r.dot:Show()
                first = r.dot
            else
                r.dot:Hide()
            end
            if prev then
                first:SetPoint("LEFT", prev, "RIGHT", STATUS_GAP, 0)
            else
                first:SetPoint("LEFT", sb, "LEFT", STATUS_PAD_L, 0)
            end
            if e.s.color then r.fs:SetPoint("LEFT", r.dot, "RIGHT", STATUS_DOT_GAP, 0) end
            r.fs:Show()
            prev = r.fs
            room = room - r.dotW - tw - STATUS_GAP
        else
            hideStatus(r)
        end
    end
end

-- Tooltip on the status bar: every segment's full text, left to right.
local function statusTooltip(sb)
    local list = {}
    for _, s in pairs(status) do list[#list + 1] = { id = s.key, order = s.order, s = s } end
    if #list == 0 then return end
    table.sort(list, byOrder)
    GameTooltip:SetOwner(sb, "ANCHOR_TOP")
    GameTooltip:SetText("Status", Theme.Color("text"))
    local r, g, b = Theme.Color("textDim")
    for _, item in ipairs(list) do
        GameTooltip:AddLine(item.s.text, r, g, b, true)
    end
    GameTooltip:Show()
end

-- key: "ah", "queue", "scan", "char" or your own. text nil removes the
-- segment. color: a token or colour for a dot before the text (optional).
-- order: left-to-right position; 1000 and up sit on the right.
function Window.SetStatus(key, text, color, order)
    if type(key) ~= "string" then return end
    if text == nil then
        status[key] = nil
    else
        local s = status[key] or { key = key }
        s.text = tostring(text)
        s.color = color
        s.order = tonumber(order) or s.order or STATUS_ORDER[key] or 50
        status[key] = s
    end
    layoutStatus()
end

---------------------------------------------------------------------------
-- Window's own widgets: gold on hand, the market card, "Name · Class".
---------------------------------------------------------------------------

local function updateGold()
    if not goldWidget then return end
    local m = goldWidget.esMoney
    m:SetMoney(GetMoney())
    goldWidget:SetWidth(math.floor(m:GetUnboundedStringWidth() + 14 + 0.5))
end

-- The market card's height follows its two lines (the font size is a
-- setting): never shorter than the 50 px it has at the usual sizes.
local function sizeMarketCard()
    if not marketCard then return end
    local lh = marketCard.esLabel:GetStringHeight() or 0
    local vh = marketCard.esValue:GetStringHeight() or 0
    marketCard:SetHeight(math.max(50, math.ceil(9 + lh + 4 + vh + 9)))
end

local function updateMarket()
    if not marketCard then return end
    marketCard.esValue:SetText(Data.MarketLabel(Data.MarketKey()))
    sizeMarketCard()
end

local function updateChar()
    local me = Data.Me()
    if not me or not me.name then return end
    local color
    if me.classFile and C_ClassColor and C_ClassColor.GetClassColor then
        local c = C_ClassColor.GetClassColor(me.classFile)
        if c and c.r then color = { r = c.r, g = c.g, b = c.b, a = 1 } end
    end
    local text = me.name
    if me.class then text = text .. MIDDOT .. me.class end
    Window.SetStatus("char", text, color or "highlight")
end

Window.RegisterTitleWidget("gold", { order = 100, build = function(parent)
    local w = CreateFrame("Frame", nil, parent)
    w:SetHeight(24)
    local rule = UI.Divider(w, true, "border")
    rule:SetPoint("TOPLEFT", w, "TOPLEFT", 0, -2)
    rule:SetPoint("BOTTOMLEFT", w, "BOTTOMLEFT", 0, 2)
    local m = UI.Money(w, "number", "text", { money = { goldOnly = true } })
    m:SetPoint("RIGHT", w, "RIGHT", -2, 0)
    w.esMoney = m
    UI.AttachTooltip(w, "Gold on hand", "This character's gold.")
    w:EnableMouse(true)
    goldWidget = w
    updateGold()
    return w
end })

Window.RegisterSidebar("market", { order = 100, build = function(parent)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card:SetHeight(50)
    local label = UI.Label(card, "Market")
    label:SetPoint("TOPLEFT", card, "TOPLEFT", 10, -9)
    local value = UI.Text(card, "body", "text")
    -- Both points share one y, so the height comes from the text (a RIGHT
    -- point would pin the vertical centre and squash the string).
    value:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 10, 9)
    value:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -10, 9)
    card.esLabel = label
    card.esValue = value
    marketCard = card
    updateMarket()
    return card
end })

-- The Auction House group; the AH files register its pages.
Window.RegisterNavGroup("ah", { title = "Auction House", order = 20 })

---------------------------------------------------------------------------
-- Building the frame (once, on first show)
---------------------------------------------------------------------------

-- Fits the window's chrome to its corner radius (re-read on every paint,
-- since the radius follows the look):
--   * the 2-px top edge stops where the rounded top corners begin: a few
--     pixels in from the curve's start, so it never pokes past the ring,
--   * the resize grip moves in a little on larger radii,
--   * the "fit" shapes (title glow, nav, status bar) re-check which of
--     their corners sit inside the window's rounded corners.
local function layoutChrome(f)
    local r = UI.GetRadius(f)
    local inset = 0
    if r > 0 then inset = r - math.floor(math.sqrt(r - 1)) end
    f.esEdge:ClearAllPoints()
    f.esEdge:SetPoint("TOPLEFT", f, "TOPLEFT", inset, 0)
    f.esEdge:SetPoint("TOPRIGHT", f, "TOPRIGHT", -inset, 0)
    local g = 3 + math.floor(r / 6)
    f.esGrip:ClearAllPoints()
    f.esGrip:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -g, g)
    f.esBar.esGlow:Relayout()
    f.esNav.esBd:Relayout()
    f.esStatusBar.esBd:Relayout()
end

local function paintWindow(f, t)
    local scale = math.max(0.5, math.min(2, tonumber(t.scale) or 1))
    if math.abs(f:GetScale() - scale) > 0.001 then
        f:SetScale(scale)
        applySize()   -- the screen holds a different size at another scale
        applyPosition()
    end
    UI.PaintBackdrop(f, "bg", t.bgAlpha, "border", nil)
    -- Top edge and content wash follow the look's gradient (Theme.lua).
    if type(Theme.PaintEdge) == "function" then
        Theme.PaintEdge(f.esEdge)
    else
        Theme.Gradient(f.esEdge, "RIGHT", t.accentA, t.accentB)
    end
    if type(Theme.PaintWash) == "function" then
        Theme.PaintWash(f.esWash)
        f.esWash:Show()
    else
        f.esWash:Hide()
    end
    local bar = f.esBar
    bar.esGlow:PaintGradient("DOWN", "highlight", "highlight", 0.08, 0)
    f.esEmblemFile = Theme.SetEmblem(bar.esEmblem)
    UI.PaintBackdrop(f.esNav, "sunk", t.bgAlpha, nil)
    UI.PaintBackdrop(f.esStatusBar, "sunk", t.bgAlpha, nil)
    layoutChrome(f)
end

local function build()
    if frame then return frame end
    local f = CreateFrame("Frame", FRAME_NAME, UIParent)
    f:Hide()
    f:SetSize(DEFAULT_W, DEFAULT_H)   -- applySize below sets the saved, clamped size
    f:SetFrameStrata(strata)
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:SetResizable(true)
    f:EnableMouse(true)
    UI.Backdrop(f, "window")
    frame = f
    Window.frame = f
    tinsert(UISpecialFrames, FRAME_NAME)
    -- Fail-safe: our window goes away with the rest of us (never removed).
    ns.AddUndo("hide window", function() f:Hide() end)

    -- Top edge.
    f.esEdge = f:CreateTexture(nil, "ARTWORK")
    f.esEdge:SetPoint("TOPLEFT")
    f.esEdge:SetPoint("TOPRIGHT")
    f.esEdge:SetHeight(EDGE_H)

    -- Title bar (drag handle).
    local bar = CreateFrame("Frame", nil, f)
    bar:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -EDGE_H)
    bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -EDGE_H)
    bar:SetHeight(TITLE_H)
    bar:EnableMouse(true)
    bar:RegisterForDrag("LeftButton")
    -- The glow follows the window's rounded top corners ("fit").
    bar.esGlow = UI.RoundRect(bar, { role = "fit" })
    local rule = UI.Divider(bar, false, "line")
    rule:SetPoint("BOTTOMLEFT")
    rule:SetPoint("BOTTOMRIGHT")
    bar.esEmblem = bar:CreateTexture(nil, "ARTWORK")
    bar.esEmblem:SetSize(26, 26)
    bar.esEmblem:SetPoint("LEFT", bar, "LEFT", 12, 0)
    bar.esName = UI.Text(bar, "head", "text", { text = "EmberSoul" })
    bar.esName:SetPoint("LEFT", bar.esEmblem, "RIGHT", 8, 0)
    bar.esName2 = UI.Text(bar, "head", "textDim", { text = "Coffers" })
    bar.esName2:SetPoint("LEFT", bar.esName, "RIGHT", 5, 0)
    bar.esClose = UI.IconButton(bar, "close", "Close", function() Window.Hide() end,
        { glyph = true, size = 30, desc = "Escape also closes the window." })
    bar.esClose:SetPoint("RIGHT", bar, "RIGHT", -6, 0)
    bar.esSettings = UI.IconButton(bar, "sliders", "Settings", function() ns.OpenSettings() end,
        { glyph = true, size = 30, desc = "Open the EmberSoul Coffers settings." })
    bar.esSettings:SetPoint("RIGHT", bar.esClose, "LEFT", -2, 0)
    UI.Script(bar, "OnDragStart", function()
        if f:IsMovable() then f:StartMoving() end
    end, "window drag")
    UI.Script(bar, "OnDragStop", function()
        f:StopMovingOrSizing()
        savePosition()
    end, "window drop")
    f.esBar = bar

    -- Status bar.
    local sb = CreateFrame("Frame", nil, f)
    sb:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1)
    sb:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 1)
    sb:SetHeight(STATUS_H - 1)
    UI.Backdrop(sb, "fit")   -- rounded only in the window's bottom corners
    local sbRule = UI.Divider(sb, false, "line")
    sbRule:SetPoint("TOPLEFT")
    sbRule:SetPoint("TOPRIGHT")
    sb:EnableMouse(true)
    UI.Script(sb, "OnEnter", statusTooltip, "status tooltip")
    UI.Script(sb, "OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "status tooltip")
    -- Cheap (a handful of strings), so it follows a live resize directly.
    UI.Script(sb, "OnSizeChanged", function() layoutStatus() end, "status resize")
    f.esStatusBar = sb

    -- Resize grip, bottom-right corner, above the status bar.
    local grip = CreateFrame("Button", nil, f)
    grip:SetSize(GRIP_SIZE, GRIP_SIZE)
    grip:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -3, 3)
    grip:SetFrameLevel(sb:GetFrameLevel() + 5)
    grip:RegisterForClicks("AnyUp")
    grip.esGlyph = UI.Glyph(grip, "resizeGrip", GRIP_SIZE - 4, 1)
    grip.esGlyph:SetPoint("CENTER")
    grip.esGlyph:SetGlyphColor("textDim")
    Theme.Register(grip.esGlyph, function(g) g:SetGlyphColor(g.esColor, g.esAlpha) end)
    UI.Script(grip, "OnEnter", function(self) self.esGlyph:SetGlyphColor("highlight") end, "grip enter")
    UI.Script(grip, "OnLeave", function(self)
        if not f.esSizing then self.esGlyph:SetGlyphColor("textDim") end
    end, "grip leave")
    -- After the scripts above: AttachTooltip hooks them, SetScript would not keep a hook.
    UI.AttachTooltip(grip, "Drag to resize", nil, "ANCHOR_TOPLEFT")
    UI.Script(grip, "OnMouseDown", function(self, button)
        if button ~= "LeftButton" then return end
        applySize()   -- fresh bounds in case the screen changed
        f.esSizing = true
        GameTooltip:Hide()
        -- Pin the top-left corner while sizing so the grip tracks the cursor
        -- (a CENTER anchor could grow both ways). Offsets are in our scale;
        -- OnMouseUp/OnHide put the anchor back into our centre form.
        local left, top = f:GetLeft(), f:GetTop()
        local uTop = UIParent:GetTop()
        if left and top and uTop then
            local ratio = UIParent:GetEffectiveScale() / f:GetEffectiveScale()
            f:ClearAllPoints()
            f:SetPoint("TOPLEFT", UIParent, "TOPLEFT", left, top - uTop * ratio)
        end
        f:StartSizing("BOTTOMRIGHT")
    end, "grip down")
    UI.Script(grip, "OnMouseUp", function(self)
        if not f.esSizing then return end
        f.esSizing = false
        f:StopMovingOrSizing()
        saveSize()
        savePosition()   -- sizing re-anchors the frame; keep our centre form
        if embedded then applyPosition() end
        if not self:IsMouseOver() then self.esGlyph:SetGlyphColor("textDim") end
        fireResized()
    end, "grip up")
    f.esGrip = grip

    -- Nav.
    local nav = CreateFrame("Frame", nil, f)
    nav:SetPoint("TOPLEFT", bar, "BOTTOMLEFT", 0, 0)
    nav:SetPoint("BOTTOMLEFT", sb, "TOPLEFT", 0, 0)
    nav:SetWidth(NAV_W)
    UI.Backdrop(nav, "fit")   -- square unless it reaches a window corner
    local navRule = UI.Divider(nav, true, "line")
    navRule:SetPoint("TOPRIGHT")
    navRule:SetPoint("BOTTOMRIGHT")
    nav.esItems = {}
    f.esNav = nav

    -- Content wash: a faint accent gradient behind the pages, right of the
    -- nav and between the title and status bars, so it never reaches the
    -- window's rounded corners. Painted by Theme.PaintWash (clear at
    -- gradient strength 0).
    f.esWash = f:CreateTexture(nil, "BACKGROUND", nil, 1)
    f.esWash:SetPoint("TOPLEFT", nav, "TOPRIGHT", 0, 0)
    f.esWash:SetPoint("BOTTOMRIGHT", sb, "TOPRIGHT", 0, 0)

    -- Content area, group header, and the host for grouped pages.
    local content = CreateFrame("Frame", nil, f)
    content:SetPoint("TOPLEFT", nav, "TOPRIGHT", PAD_X, -PAD_Y)
    content:SetPoint("BOTTOMRIGHT", sb, "TOPRIGHT", -PAD_X, PAD_Y)
    f.esContent = content

    local gh = CreateFrame("Frame", nil, content)
    gh:SetPoint("TOPLEFT")
    gh:SetPoint("TOPRIGHT")
    gh:SetHeight(GROUP_HEADER_H)
    gh.esTitle = UI.Text(gh, "title", "text")
    gh.esTitle:SetPoint("LEFT", gh, "LEFT", 0, 0)
    gh.esSeg = UI.Segmented(gh, {}, function(value) Window.Show(value) end)
    gh.esSeg:SetPoint("LEFT", gh.esTitle, "RIGHT", 16, 0)
    gh.esNote = UI.Pill(gh, "", "neutral")
    gh.esNote:SetPoint("RIGHT", gh, "RIGHT", 0, 0)
    gh.esNote:Hide()
    gh:Hide()
    f.esGroupHeader = gh

    local gHost = CreateFrame("Frame", nil, content)
    gHost:SetPoint("TOPLEFT", gh, "BOTTOMLEFT", 0, -12)
    gHost:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT", 0, 0)
    f.esGroupHost = gHost

    f.esEmpty = UI.Empty(content, "Nothing here yet", "No pages are loaded. Try /reload.")
    f.esEmpty:SetPoint("CENTER")
    f.esEmpty:Hide()

    -- Visibility signals come from the frame itself, so Escape
    -- (UISpecialFrames hides us directly) and the fail-safe count too.
    UI.Script(f, "OnShow", function()
        closing = false
        applySize()   -- the screen or UI scale may have changed while hidden
        layoutChrome(f)   -- positions are known now, so "fit" corners resolve
        local page = current and pages[current]
        if page and page.built then pageVisible(page) end
        ns.Fire("WindowShown")
        fireResized()
    end, "window show")
    UI.Script(f, "OnHide", function()
        if f.esSizing then
            -- Closed mid-drag (Escape): finish the resize so it is kept.
            f.esSizing = false
            f:StopMovingOrSizing()
            saveSize()
            savePosition()
            if embedded then applyPosition() end
            f.esGrip.esGlyph:SetGlyphColor("textDim")
        end
        closing = false
        local page = current and pages[current]
        if page then pageHidden(page) end
        ns.Fire("WindowHidden")
    end, "window hide")

    Theme.Register(f, paintWindow)
    applySize()
    applyPosition()
    refreshNav()
    refreshTitleWidgets()
    refreshSidebars()
    layoutStatus()
    updateChar()
    ns.On("PLAYER_MONEY", updateGold, "window gold")
    return f
end

---------------------------------------------------------------------------
-- Show / hide
---------------------------------------------------------------------------

function Window.Show(pageID)
    if ns.dead then return end
    if not ns.Call(build, "window build") then return end
    if navDirty then refreshNav() end
    local id = resolve(pageID)
    if id then
        selectPage(id)
    elseif not current then
        frame.esEmpty:Show()
    end
    if ns.dead then return end
    if not frame:IsShown() or closing then
        closing = false
        UI.FadeIn(frame, { dy = T().slideDist })
    end
end

function Window.Hide()
    if not frame or not frame:IsShown() then return end
    closing = true
    UI.FadeOut(frame, { onDone = function() closing = false end })
end

function Window.IsShown()
    return frame ~= nil and frame:IsShown() and not closing
end

function Window.Toggle()
    if Window.IsShown() then
        Window.Hide()
    else
        Window.Show()
    end
end

-- Plays the opening motion again (Appearance's Replay): the window fades and
-- slides in from alpha 0, then the current page enters. Uses the motion the
-- look has now, so "Off" shows nothing moving. No-op while hidden or closing.
function Window.Replay()
    if not frame or not Window.IsShown() then return end
    UI.FadeIn(frame, { dy = T().slideDist })
    local page = current and pages[current]
    if page and page.frame and page.frame:IsShown() then
        UI.Enter({ page.frame })
    end
end

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

ns.Listen("PlayerReady", function()
    -- The key-binding target exists from login, before the first open.
    if not keyButton then
        keyButton = UI.KeyButton("EmberSoulCoffersToggleButton", function() ns.ToggleMain() end)
    end
    updateChar()
end, "window player")

ns.Listen("MarketChanged", updateMarket, "window market")
ns.Listen("SetupDone", updateMarket, "window setup")
-- Widths that depend on the font are measured after every repaint.
ns.Listen("ThemeChanged", updateGold, "window theme")
ns.Listen("ThemeChanged", layoutStatus, "window status theme")
ns.Listen("ThemeChanged", sizeMarketCard, "window market theme")

-- A new resolution or UI scale changes how big the window may be.
local function screenChanged()
    if not frame then return end
    applySize()
    if not embedded then applyPosition() end
    if frame:IsShown() then fireResized() end
end
ns.On("DISPLAY_SIZE_CHANGED", screenChanged, "window display size")
ns.On("UI_SCALE_CHANGED", screenChanged, "window ui scale")

-- Embedded mode is not wired to AHOpened/AHClosed: moving the window off
-- its saved spot during AH visits is not in the approved plan (owner to
-- decide).

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("window", function(add)
    local function yesno(v) return v and "yes" or "no" end
    add("built: %s, shown: %s, embedded: %s, strata: %s", yesno(frame), yesno(frame and frame:IsShown()),
        yesno(embedded), frame and frame:GetFrameStrata() or strata)
    local w = Data.Get("window")
    if type(w) == "table" then
        add("saved: %s %s, %s; page %s (step 2: position kept)", tostring(w.point), tostring(w.x),
            tostring(w.y), tostring(w.page))
    else
        add("saved window settings: none yet")
    end
    if frame then
        local p, _, rp, x, y = frame:GetPoint(1)
        add("anchor now: %s to %s %s, %s", tostring(p), tostring(rp), tostring(x), tostring(y))
        local minW, minH, maxW, maxH = sizeBounds()
        add("size %dx%d (saved %s x %s, bounds %dx%d to %dx%d)", math.floor(frame:GetWidth() + 0.5),
            math.floor(frame:GetHeight() + 0.5), tostring(w and w.w), tostring(w and w.h), minW, minH, maxW, maxH)
        add("scale %.2f (look %s), background alpha %s", frame:GetScale(), tostring(T().scale), tostring(T().bgAlpha))
        add("emblem file in title bar: %s (T15)", tostring(frame.esEmblemFile and frame.esEmblemFile:match("[^\\]+$")))
    end
    add("current page: %s", tostring(current))
    local inSpecial = false
    for _, name in ipairs(UISpecialFrames or {}) do
        if name == FRAME_NAME then inSpecial = true end
    end
    add("in UISpecialFrames: %s (step 2: Escape)", yesno(inSpecial))
    local ids = {}
    for id, page in pairs(pages) do
        ids[#ids + 1] = id .. (page.built and "*" or "") .. (page.def.navGroup and ("@" .. page.def.navGroup) or "")
    end
    table.sort(ids)
    add("pages (* built): %s", #ids > 0 and table.concat(ids, ", ") or "none")
    add("toggle key button: %s (T10)", yesno(keyButton))
    local t = T()
    add("heading font %s loaded: %s; body font %s loaded: %s (T15)",
        tostring(t.fontHead and t.fontHead:match("[^\\]+$")), tostring(Theme.fontStatus[t.fontHead]),
        tostring(t.fontBody and t.fontBody:match("[^\\]+$")), tostring(Theme.fontStatus[t.fontBody]))
end)
