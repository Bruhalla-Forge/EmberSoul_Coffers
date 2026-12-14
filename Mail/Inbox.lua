-- EmberSoul Coffers: the Inbox page (GPL-3.0, see Core.lua).
--
-- Mailbox > Inbox in the main window. At a mailbox:
--   * a header with the gold waiting, letter and item counts, progress for
--     this visit, Collect next and Gold next (their key bindings still
--     work), a line about the next take, and the swap icon;
--   * chips for the letter kinds (Gold/Mail.lua's groups);
--   * the letter list on the left and the open letter on the right: its
--     text or auction invoice, its attachments (item tooltips; click one to
--     take it), Take gold, Take all, Reply, and Return or Delete behind a
--     confirm. COD letters ask before they pay.
-- Away from a mailbox it lists the gold waiting on each character, as last
-- seen.
--
-- Every action is one game call made inside the click (Gold/Mail.lua).
-- Letters are read live from Gold/Mail.lua; nothing is saved here.
--
-- Also Mail.ScrollArea(parent): a scrolling area with a slim thumb, used
-- here and by Mail/Send.lua.

local ADDON, ns = ...
local Mail = ns.Mail
local Data, UI, Theme = ns.Data, ns.UI, ns.Theme

Mail.Inbox = Mail.Inbox or {}
local Inbox = Mail.Inbox

local GAP = 12            -- between the list and the letter
local PAD = 12            -- inside the cards
local LIST_MIN, LETTER_MIN = 260, 320
local ICON = 36           -- attachment icon size
local MIDDOT = " \194\183 "
local KEY_TIP = "One letter per press. You can bind a key in the game's Key Bindings, under EmberSoul Coffers."

-- Kind pills: text and colour.
local KIND_PILL = {
    sale = { "AH sale", "good" }, bought = { "Bought", "accent" }, expired = { "Expired", "warn" },
    refund = { "Refund", "neutral" }, player = { "Player", "accent" }, other = { "Mail", "neutral" },
    cod = { "COD", "warn" }, gm = { "GM", "bad" },
}

local S = {
    built = false,
    shown = false,
    ui = {},
    filter = "all",       -- chip: "all" or a group key
    sel = nil,            -- the open letter: a letter from Mail.Letters
    selPos = nil,         -- its place in the list, to open the next one when it goes
    detail = nil,         -- Mail.Letter(sel)
}

local function T() return Theme.tokens end

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function money(c, opts) return UI.FormatMoney(c, opts) end

local function bool(v)
    if v == nil or ns.IsSecret(v) then return false end
    return v and true or false
end

-- Gold on hand (0 when unreadable).
local function myMoney()
    local m = GetMoney()
    if m == nil or ns.IsSecret(m) then return 0 end
    return tonumber(m) or 0
end

local function plural(n, one, many)
    return n == 1 and ("1 " .. one) or (n .. " " .. many)
end

local function ago(t)
    if not t then return "never" end
    local s = math.max(0, time() - t)
    if s < 90 then return "just now" end
    if s < 5400 then return math.floor(s / 60 + 0.5) .. " min ago" end
    if s < 129600 then return math.floor(s / 3600 + 0.5) .. " h ago" end
    return math.floor(s / 86400 + 0.5) .. " days ago"
end

-- "29 d", or "5 h 20 min" (danger) when less than a day is left
-- (MailFrame.lua:391-395). -> text, colour token
local function expiryText(days)
    if not days then return "", "textDim" end
    if days >= 1 then return math.floor(days) .. " d", "textDim" end
    local mins = math.max(0, math.floor(days * 1440))
    local h, m = math.floor(mins / 60), mins % 60
    if h > 0 then return string.format("%d h %d min", h, m), "bad" end
    return string.format("%d min", m), "bad"
end

local function replyPrefix()
    local p = _G.MAIL_REPLY_PREFIX
    if type(p) ~= "string" or p == "" then p = "RE:" end
    return p .. " "
end

---------------------------------------------------------------------------
-- A scrolling area (shared with Mail/Send.lua)
---------------------------------------------------------------------------

-- A ScrollFrame whose child (area.child) holds the content. Lay the child
-- out at area:ContentWidth(), then call area:SetContentHeight(h). The wheel
-- scrolls; a slim thumb on the right shows where you are.
-- area.esOnResize(area): called when the width changes.
function Mail.ScrollArea(parent)
    local area = CreateFrame("Frame", nil, parent)
    local sf = CreateFrame("ScrollFrame", nil, area)
    sf:SetPoint("TOPLEFT", area, "TOPLEFT", 0, 0)
    sf:SetPoint("BOTTOMRIGHT", area, "BOTTOMRIGHT", -8, 0)
    local child = CreateFrame("Frame", nil, sf)
    child:SetSize(1, 1)
    sf:SetScrollChild(child)
    area.esScroll, area.child = sf, child
    area.esOffset, area.esMax = 0, 0
    local track = CreateFrame("Frame", nil, area)
    track:SetPoint("TOPRIGHT", area, "TOPRIGHT", -1, -2)
    track:SetPoint("BOTTOMRIGHT", area, "BOTTOMRIGHT", -1, 2)
    track:SetWidth(4)
    UI.Backdrop(track, "pill")
    local thumb = CreateFrame("Frame", nil, track)
    thumb:SetWidth(4)
    thumb:SetHeight(16)
    thumb:SetPoint("TOP", track, "TOP", 0, 0)
    UI.Backdrop(thumb, "pill")
    track:Hide()
    Theme.Register(track, function()
        UI.PaintBackdrop(track, "sunk", nil, nil)
        UI.PaintBackdrop(thumb, "border2", nil, nil)
    end)

    function area:esPlaceThumb()
        local th = track:GetHeight() or 0
        local view = sf:GetHeight() or 0
        if self.esMax <= 0 or th <= 0 or view <= 0 then
            track:Hide()
            return
        end
        track:Show()
        local h = math.min(th, math.max(16, math.floor(th * view / (view + self.esMax) + 0.5)))
        thumb:SetHeight(h)
        thumb:ClearAllPoints()
        thumb:SetPoint("TOP", track, "TOP", 0, -((th - h) * self.esOffset / self.esMax))
    end
    function area:SetOffset(v)
        v = math.max(0, math.min(self.esMax, v or 0))
        self.esOffset = v
        sf:SetVerticalScroll(v)
        self:esPlaceThumb()
    end
    function area:SetContentHeight(h)
        local view = sf:GetHeight() or 0
        child:SetHeight(math.max(1, h))
        self.esMax = math.max(0, math.floor(h - view + 0.5))
        sf:UpdateScrollChildRect()
        self:SetOffset(self.esOffset)
    end
    function area:ContentWidth()
        return math.max(1, math.floor((sf:GetWidth() or 1) + 0.5))
    end
    area:EnableMouseWheel(true)
    UI.Script(area, "OnMouseWheel", function(self, delta)
        self:SetOffset(self.esOffset - delta * 40)
    end, "mail scroll wheel")
    UI.Script(sf, "OnSizeChanged", function(_, w)
        child:SetWidth(math.max(1, w or 1))
        if area.esOnResize then area.esOnResize(area) end
    end, "mail scroll size")
    return area
end

---------------------------------------------------------------------------
-- The letter list
---------------------------------------------------------------------------

local function rowHeight()
    local fs = tonumber(T().fontSize) or 13
    return math.max(46, fs * 2 + 16)
end

local function minisShown()
    local list = S.ui.list
    return list and (list:GetWidth() or 0) >= 400
end

local function createRow(row)
    row.esIconF = UI.ItemIcon(row, 30)
    row.esIconF:SetPoint("LEFT", row, "LEFT", 8, 0)
    row.esSender = UI.Text(row, "body", "text")
    row.esPill = UI.Pill(row, "", "neutral")
    row.esGold = UI.Money(row, "number", "text", { justify = "RIGHT" })
    row.esSubject = UI.Text(row, "small", "text2")
    row.esExpiry = UI.Text(row, "small", "textDim", { justify = "RIGHT" })
    row.esMinis = {}
    for k = 1, 3 do
        local t = row:CreateTexture(nil, "ARTWORK")
        t:SetSize(16, 16)
        t:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        row.esMinis[k] = t
    end
    row.esMore = UI.Text(row, "small", "textDim")
end

local function updateRow(row, h)
    local w = row:GetWidth()
    if not w or w < 50 then w = (S.ui.list and S.ui.list:GetWidth() or 300) end
    local first = h.minis and h.minis[1]
    row.esIconF:SetItem(h.icon, first and first.quality or nil)
    row.esIconF.esIcon:SetDesaturated(h.wasRead and true or false)

    -- Line 1: sender, kind pill ... minis, gold or COD.
    local pill = KIND_PILL[h.kind] or KIND_PILL.other
    row.esPill:SetPill(pill[1], pill[2])
    if h.cod > 0 then
        row.esGold:SetText("COD " .. money(h.cod, { goldOnly = true }))
        UI.SetTextStyle(row.esGold, nil, "warn")
    elseif h.money > 0 then
        row.esGold:SetMoney(h.money, { goldOnly = true })
        UI.SetTextStyle(row.esGold, nil, "text")
    else
        row.esGold:SetText("")
    end
    local top = -6
    local left = 8 + 30 + 8
    row.esGold:ClearAllPoints()
    row.esGold:SetPoint("TOPRIGHT", row, "TOPRIGHT", -10, top)
    local goldW = math.ceil(row.esGold:GetUnboundedStringWidth() or 0)
    local right = 10 + goldW + (goldW > 0 and 8 or 0)
    -- Mini icons of the attachments (a wide list), else "N items" on line 2.
    local showMinis = minisShown() and h.items > 0
    local x = right
    for k = 3, 1, -1 do
        local t = row.esMinis[k]
        local m = showMinis and h.minis and h.minis[k]
        if m then
            t:SetTexture(m.texture or 134400)
            t:ClearAllPoints()
            t:Show()
        else
            t:Hide()
        end
    end
    row.esMore:Hide()
    if showMinis then
        local extra = h.items - math.min(3, #(h.minis or {}))
        if extra > 0 then
            row.esMore:SetText("+" .. extra)
            row.esMore:ClearAllPoints()
            row.esMore:SetPoint("TOPRIGHT", row, "TOPRIGHT", -x, top - 1)
            row.esMore:Show()
            x = x + math.ceil(row.esMore:GetUnboundedStringWidth() or 0) + 4
        end
        for k = #(h.minis or {}), 1, -1 do
            local t = row.esMinis[k]
            if t and t:IsShown() then
                t:SetPoint("TOPRIGHT", row, "TOPRIGHT", -x, top)
                x = x + 18
            end
        end
        right = x + 4
    end
    row.esSender:SetText(h.sender or (UNKNOWN or "Unknown"))
    UI.SetTextStyle(row.esSender, nil, h.wasRead and "textDim" or "text")
    local pillW = row.esPill:GetWidth() or 40
    local senderNat = math.ceil(row.esSender:GetUnboundedStringWidth() or 0)
    -- A narrow row moves the kind pill to the start of line 2, so the sender
    -- keeps room on line 1.
    local pillLine2 = (w - left - right - pillW - 6) < math.min(100, senderNat)
    local senderW = math.max(20, math.min(senderNat,
        w - left - right - (pillLine2 and 0 or (pillW + 6))))
    row.esSender:ClearAllPoints()
    row.esSender:SetPoint("TOPLEFT", row, "TOPLEFT", left, top)
    row.esSender:SetWidth(senderW)
    row.esPill:ClearAllPoints()
    if not pillLine2 then row.esPill:SetPoint("LEFT", row.esSender, "RIGHT", 6, 0) end

    -- Line 2: subject ... expiry (and "N items" when there are no minis).
    local exp, expColor = expiryText(h.days)
    if h.items > 0 and not showMinis then
        exp = plural(h.items, "item", "items") .. MIDDOT .. exp
    end
    row.esExpiry:SetText(exp)
    UI.SetTextStyle(row.esExpiry, nil, expColor)
    row.esExpiry:ClearAllPoints()
    row.esExpiry:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -10, 7)
    local expW = math.ceil(row.esExpiry:GetUnboundedStringWidth() or 0)
    row.esSubject:SetText(h.subject or "(no subject)")
    UI.SetTextStyle(row.esSubject, nil, h.wasRead and "textDim" or "text2")
    row.esSubject:ClearAllPoints()
    local subLeft = left + (pillLine2 and (pillW + 6) or 0)
    row.esSubject:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", subLeft, 7)
    row.esSubject:SetWidth(math.max(20, w - subLeft - 10 - expW - 8))
    if pillLine2 then row.esPill:SetPoint("RIGHT", row.esSubject, "LEFT", -6, 0) end
end

-- Row tooltip: the item when there is one, else a short summary.
local function rowEnter(h, row)
    GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
    local shown = false
    if h.items == 1 and h.cod <= 0 then
        shown = pcall(GameTooltip.SetInboxItem, GameTooltip, h.index)
    end
    if not shown then
        GameTooltip:SetText(h.sender or "Letter", Theme.Color("text"))
        local r, g, b = Theme.Color("textDim")
        if h.subject then GameTooltip:AddLine(h.subject, r, g, b, true) end
        if h.items > 0 then GameTooltip:AddLine(plural(h.items, "item", "items"), r, g, b) end
    end
    local r, g, b = Theme.Color("text2")
    if h.money > 0 then GameTooltip:AddLine("Gold: " .. money(h.money, { style = "letters" }), r, g, b) end
    if h.cod > 0 then
        local cr, cg, cb = Theme.Color((h.cod > myMoney()) and "bad" or "warn")
        GameTooltip:AddLine("COD: " .. money(h.cod, { style = "letters" }), cr, cg, cb)
    end
    if h.days then
        local dr, dg, db = Theme.Color("textDim")
        local exp = expiryText(h.days)
        GameTooltip:AddLine((h.canDelete and "Deleted in " or "Returned in ") .. exp, dr, dg, db)
    end
    GameTooltip:Show()
end

local function rowLeave(_, row)
    if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
end

---------------------------------------------------------------------------
-- The letter view
---------------------------------------------------------------------------

local render, renderSoon   -- below

local function current() return S.sel end

-- Asks first (a small menu under the button), then runs fn inside the pick.
local function confirm(anchor, label, tooltip, fn)
    if UI.IsPopoverOpenFor(anchor) then
        UI.ClosePopover()
        return
    end
    UI.OpenPopover(anchor, {
        { value = "yes", label = label, tooltip = tooltip },
        { value = "no", label = "Cancel" },
    }, function(value)
        if value == "yes" then fn() end
    end, { width = 220 })
end

local function attachClick(self)
    local d = S.detail
    local a = self.esAttach
    if not (d and a) then return end
    local h = d.h
    if not Mail.CanAct() then return end
    if h.cod > 0 then
        if h.cod > myMoney() then return end
        local what = (a.name or "this item") .. ((a.count or 1) > 1 and (" x" .. a.count) or "")
        confirm(self, "Pay " .. money(h.cod, { style = "letters" }) .. " and take " .. what,
            "This letter is cash on delivery: taking its item pays the sender.", function()
                Mail.TakeItem(current(), a.j)
            end)
        return
    end
    Mail.TakeItem(current(), a.j)
end

local function attachEnter(self)
    local d, a = S.detail, self.esAttach
    if not (d and a) then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if not pcall(GameTooltip.SetInboxItem, GameTooltip, d.index, a.j) then
        GameTooltip:SetText(a.name or "Item", Theme.Color("text"))
    end
    if d.h.cod > 0 then
        local r, g, b = Theme.Color(d.h.cod > myMoney() and "bad" or "warn")
        GameTooltip:AddLine("COD: " .. money(d.h.cod, { style = "letters" }), r, g, b)
    end
    local r, g, b = Theme.Color("textDim")
    GameTooltip:AddLine(d.h.cod > 0 and "Click to pay and take it." or "Click to take it.", r, g, b)
    GameTooltip:Show()
end

local function attachButton(i)
    local lv = S.ui.lv
    local b = lv.attach[i]
    if b then return b end
    b = CreateFrame("Button", nil, lv.scroll.child)
    b:RegisterForClicks("AnyUp")
    b:SetSize(ICON, ICON)
    b.esIconF = UI.ItemIcon(b, ICON)
    b.esIconF:SetAllPoints()
    b.esIconF:EnableMouse(false)
    b.esCount = UI.Text(b, "small", "text", { justify = "RIGHT" })
    b.esCount:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -3, 3)
    b.esCount:SetShadowOffset(1, -1)
    UI.Script(b, "OnClick", attachClick, "inbox attachment click")
    UI.Script(b, "OnEnter", attachEnter, "inbox attachment enter")
    UI.Script(b, "OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
    end, "inbox attachment leave")
    lv.attach[i] = b
    return b
end

-- Invoice lines: { label, value text, colour }.
local function invoiceLines(d)
    local inv = d.invoice
    if not inv then return nil end
    local out = {}
    local item = inv.item or "an item"
    if inv.count and inv.count > 1 then item = item .. " x" .. inv.count end
    local L = { style = "letters" }
    if inv.type == "buyer" then
        out[#out + 1] = { "Bought", item, "text" }
        if inv.player and not inv.commerce then out[#out + 1] = { "Seller", inv.player, "text2" } end
        out[#out + 1] = { "You paid", money(inv.bid or 0, L), "text" }
    elseif inv.type == "seller" then
        local bid, dep, cut = inv.bid or 0, inv.deposit or 0, inv.consignment or 0
        out[#out + 1] = { "Sold", item, "text" }
        if inv.player and not inv.commerce then out[#out + 1] = { "Buyer", inv.player, "text2" } end
        if inv.count and inv.count > 1 then
            out[#out + 1] = { "Sale price (each)", money(math.floor(bid / inv.count), L), "text2" }
        else
            out[#out + 1] = { "Sale price", money(bid, L), "text2" }
        end
        out[#out + 1] = { "Deposit back", money(dep, L), "text2" }
        out[#out + 1] = { "Auction house cut", "-" .. money(cut, L), "bad" }
        out[#out + 1] = { "You receive", money(bid + dep - cut, L), "good" }
    elseif inv.type == "seller_temp_invoice" then
        local bid, dep, cut = inv.bid or 0, inv.deposit or 0, inv.consignment or 0
        out[#out + 1] = { "Sold", item, "text" }
        out[#out + 1] = { "Coming to you", money(bid + dep - cut, L), "good" }
        if inv.etaH and inv.etaM then
            out[#out + 1] = { "Gold arrives at", string.format("%d:%02d", inv.etaH, inv.etaM), "text2" }
        end
    else
        return nil
    end
    return out
end

local function lineFS(i)
    local lv = S.ui.lv
    local pair = lv.lines[i]
    if pair then return pair end
    pair = {
        label = UI.Text(lv.scroll.child, "small", "textDim"),
        value = UI.Text(lv.scroll.child, "body", "text", { justify = "RIGHT" }),
    }
    lv.lines[i] = pair
    return pair
end

-- Lays out the scrolling middle of the letter: invoice, text, attachments.
local function layoutLetterBody()
    local lv = S.ui.lv
    local d = S.detail
    local area = lv.scroll
    local cw = area:ContentWidth()
    local y = 0
    local lines = d and invoiceLines(d) or nil
    local lineH = math.ceil((tonumber(T().fontSize) or 13) + 8)
    local n = lines and #lines or 0
    for i = 1, math.max(n, #lv.lines) do
        local pair = (i <= n) and lineFS(i) or lv.lines[i]
        if i <= n then
            local ln = lines[i]
            pair.label:SetText(ln[1])
            pair.value:SetText(ln[2])
            UI.SetTextStyle(pair.value, nil, ln[3])
            pair.label:ClearAllPoints()
            pair.label:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, -y - 2)
            pair.value:ClearAllPoints()
            pair.value:SetPoint("TOPRIGHT", area.child, "TOPRIGHT", 0, -y)
            local lw = math.ceil(pair.label:GetUnboundedStringWidth() or 0)
            pair.value:SetWidth(math.max(20, cw - lw - 12))
            pair.label:Show()
            pair.value:Show()
            y = y + lineH
        else
            pair.label:Hide()
            pair.value:Hide()
        end
    end
    if n > 0 then y = y + 8 end
    -- Body text (an AH letter usually has none).
    local body = d and d.body
    if body and body ~= "" then
        lv.body:SetText(body)
        lv.body:ClearAllPoints()
        lv.body:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, -y)
        local h = UI.FitTextHeight(lv.body, cw)
        lv.body:Show()
        y = y + h + 12
    else
        lv.body:Hide()
        if n == 0 and d then
            lv.body:SetText("This letter has no text.")
            UI.SetTextStyle(lv.body, nil, "textDim")
            lv.body:ClearAllPoints()
            lv.body:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, -y)
            y = y + UI.FitTextHeight(lv.body, cw) + 12
            lv.body:Show()
        end
    end
    if body and body ~= "" then UI.SetTextStyle(lv.body, nil, "text") end
    -- Attachments.
    local atts = d and d.attachments or {}
    if #atts > 0 then
        lv.attachLabel:SetText(string.upper(string.format("Attachments (%d)", #atts)))
        lv.attachLabel:ClearAllPoints()
        lv.attachLabel:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, -y)
        lv.attachLabel:Show()
        y = y + math.ceil(lv.attachLabel:GetStringHeight() or 12) + 6
        local per = math.max(1, math.floor((cw + 6) / (ICON + 6)))
        local cod = d.h.cod > 0
        local cantPay = cod and d.h.cod > myMoney()
        for i, a in ipairs(atts) do
            local b = attachButton(i)
            b.esAttach = a
            b.esIconF:SetItem(a.texture, a.quality)
            if a.canUse then
                b.esIconF.esIcon:SetVertexColor(1, 1, 1)
            else
                b.esIconF.esIcon:SetVertexColor(1, 0.25, 0.25)
            end
            b.esCount:SetText((a.count and a.count > 1) and tostring(a.count) or "")
            local col, row = (i - 1) % per, math.floor((i - 1) / per)
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", area.child, "TOPLEFT", col * (ICON + 6), -(y + row * (ICON + 6)))
            b:SetAlpha(cantPay and 0.5 or 1)
            b:Show()
        end
        for i = #atts + 1, #lv.attach do lv.attach[i]:Hide() end
        y = y + math.ceil(#atts / per) * (ICON + 6)
    else
        lv.attachLabel:Hide()
        for i = 1, #lv.attach do lv.attach[i]:Hide() end
    end
    area:SetContentHeight(y)
end

-- Places the letter view's header, footer and middle inside its card.
local function layoutLetter()
    local lv = S.ui.lv
    local card = S.ui.letterCard
    local w = card:GetWidth() or 0
    local hgt = card:GetHeight() or 0
    if w < 50 or hgt < 50 then return end
    local inner = w - PAD * 2
    local d = S.detail
    lv.empty:SetShown(d == nil)
    for _, r in ipairs(lv.parts) do r:SetShown(d ~= nil) end
    if not d then
        -- These follow the letter (fillLetter); none without one.
        lv.goldRow:Hide()
        lv.note:Hide()
        lv.takeAll:Hide()
        return
    end

    -- Header: sender + pill, subject (two lines at most), expiry.
    local y = PAD
    local pillW = lv.pill:GetWidth() or 40
    lv.sender:ClearAllPoints()
    lv.sender:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -y)
    lv.sender:SetWidth(math.max(20, math.min(math.ceil(lv.sender:GetUnboundedStringWidth() or 0), inner - pillW - 8)))
    lv.pill:ClearAllPoints()
    lv.pill:SetPoint("LEFT", lv.sender, "RIGHT", 8, 0)
    y = y + math.ceil(lv.sender:GetStringHeight() or 16) + 4
    lv.subject:ClearAllPoints()
    lv.subject:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -y)
    local sh = UI.FitTextHeight(lv.subject, inner)   -- two lines at most (SetMaxLines)
    y = y + sh + 2
    lv.expiry:ClearAllPoints()
    lv.expiry:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -y)
    y = y + math.ceil(lv.expiry:GetStringHeight() or 12) + 8
    lv.rule:ClearAllPoints()
    lv.rule:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -y)
    lv.rule:SetPoint("TOPRIGHT", card, "TOPRIGHT", -PAD, -y)
    y = y + 8

    -- Footer, from the bottom up: buttons (wrapping), the note, the gold row.
    local btns = {}
    for _, b in ipairs(lv.buttons) do
        if b:IsShown() then btns[#btns + 1] = b end
    end
    local bh = T().buttonHeight
    local rows, x, rowsUsed = {}, 0, 1
    for _, b in ipairs(btns) do
        local bw = b:GetWidth()
        if x > 0 and x + bw > inner then
            rowsUsed = rowsUsed + 1
            x = 0
        end
        rows[b] = { row = rowsUsed, x = x }
        x = x + bw + 8
    end
    local bottom = PAD
    local footTop = bottom + rowsUsed * bh + (rowsUsed - 1) * 6
    for _, b in ipairs(btns) do
        local r = rows[b]
        b:ClearAllPoints()
        b:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD + r.x, bottom + (rowsUsed - r.row) * (bh + 6))
    end
    if lv.note:IsShown() then
        lv.note:ClearAllPoints()
        local nh = UI.FitTextHeight(lv.note, inner)
        lv.note:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD, footTop + 8)
        footTop = footTop + 8 + nh
    end
    if lv.goldRow:IsShown() then
        lv.goldRow:ClearAllPoints()
        lv.goldRow:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD, footTop + 8)
        lv.goldRow:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -PAD, footTop + 8)
        lv.goldRow:SetHeight(bh)
        footTop = footTop + 8 + bh
    end
    lv.footRule:ClearAllPoints()
    lv.footRule:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", PAD, footTop + 8)
    lv.footRule:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -PAD, footTop + 8)

    -- Middle: scrolls.
    lv.scroll:ClearAllPoints()
    lv.scroll:SetPoint("TOPLEFT", card, "TOPLEFT", PAD, -y)
    lv.scroll:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -PAD + 6, footTop + 16)
    layoutLetterBody()
end

-- Fills the letter view from S.detail.
local function fillLetter()
    local lv = S.ui.lv
    local d = S.detail
    if not d then
        lv.scroll:SetOffset(0)
        layoutLetter()
        return
    end
    local h = d.h
    lv.sender:SetText(h.sender or (UNKNOWN or "Unknown"))
    local pill = KIND_PILL[d.kind] or KIND_PILL.other
    lv.pill:SetPill(pill[1], pill[2])
    lv.subject:SetText(h.subject or "(no subject)")
    local exp, color = expiryText(h.days)
    lv.expiry:SetText((d.canDelete and "Deleted in " or "Returned in ") .. exp)
    UI.SetTextStyle(lv.expiry, nil, color)

    local can = Mail.CanAct()
    local have = myMoney()
    -- Gold row: Take gold, or the COD to pay.
    if h.money > 0 then
        lv.goldLabel:SetText("Gold")
        lv.goldMoney:SetMoney(h.money)
        UI.SetTextStyle(lv.goldMoney, nil, "text")
        lv.takeGold:Show()
        lv.takeGold:SetEnabled(can)
        lv.goldRow:Show()
    elseif h.cod > 0 then
        lv.goldLabel:SetText("Cash on delivery")
        lv.goldMoney:SetMoney(h.cod)
        UI.SetTextStyle(lv.goldMoney, nil, h.cod > have and "bad" or "warn")
        lv.takeGold:Hide()
        lv.goldRow:Show()
    else
        lv.goldRow:Hide()
    end
    -- A note: a COD we can't pay, or the game's confirm (the last press's
    -- note shows in the header).
    local st = Mail.NextState()
    local text, color2
    if h.cod > 0 and h.cod > have then
        text, color2 = "You need " .. money(h.cod, { style = "letters" }) .. " to pay this COD.", "bad"
    elseif st and st.confirm then
        text, color2 = "Confirm in the game's dialog.", "warn"
    end
    lv.note:SetText(text or "")
    UI.SetTextStyle(lv.note, nil, color2 or "text2")
    lv.note:SetShown(text ~= nil)

    -- Buttons.
    local hasStuff = h.money > 0 or #d.attachments > 0
    if h.cod > 0 and #d.attachments > 0 then
        lv.takeAll:SetLabel("Pay and take")
    else
        lv.takeAll:SetLabel("Take all")
    end
    lv.takeAll:SetShown(hasStuff)
    lv.takeAll:SetEnabled(can and hasStuff and not (h.cod > 0 and h.cod > have))
    local me = UnitName("player")
    local canReply = h.canReply and h.sender ~= nil and h.sender ~= me
    lv.reply:SetEnabled(canReply and Mail.IsOpen())
    lv.remove:SetLabel(d.canDelete and "Delete" or "Return")
    lv.remove:SetEnabled(can)
    layoutLetter()
end

local function onTakeAll(self)
    local d = S.detail
    if not d then return end
    local h = d.h
    if h.cod > 0 and #d.attachments > 0 then
        confirm(self, "Pay " .. money(h.cod, { style = "letters" }) .. " and take the first item",
            "This letter is cash on delivery: taking an item pays the sender. The rest come free on the next presses.", function()
                Mail.TakeAll(current())
            end)
        return
    end
    Mail.TakeAll(current())
end

local function onRemove(self)
    local d = S.detail
    if not d then return end
    local h = d.h
    local inside = {}
    if h.money > 0 then inside[#inside + 1] = money(h.money, { style = "letters" }) end
    if #d.attachments > 0 then inside[#inside + 1] = plural(#d.attachments, "item", "items") end
    if d.canDelete then
        local tip = (#inside > 0) and ("Everything in it goes too: " .. table.concat(inside, " and ") .. ".")
            or "It can't be brought back."
        confirm(self, #inside > 0 and "Delete it and what's in it" or "Delete this letter", tip, function()
            Mail.Delete(current())
        end)
    else
        confirm(self, "Return it to " .. (h.sender or "the sender"),
            "It goes back with everything in it.", function()
                Mail.Return(current())
            end)
    end
end

local function onReply()
    local d = S.detail
    if not d then return end
    local h = d.h
    local subject = h.subject or ""
    local prefix = replyPrefix()
    if subject:sub(1, #prefix) ~= prefix then subject = prefix .. subject end
    call(Mail.Send, "Prefill", { to = h.sender, subject = subject, reply = { index = h.index, sig = h.sig } })
    ns.OpenPage("send")
end

local function buildLetter(card)
    local lv = { attach = {}, lines = {}, parts = {}, buttons = {} }
    S.ui.lv = lv
    lv.empty = UI.Text(card, "body", "textDim", { justify = "CENTER", wrap = true,
        text = "Pick a letter to read it." })
    lv.empty:SetPoint("LEFT", card, "LEFT", PAD, 0)
    lv.empty:SetPoint("RIGHT", card, "RIGHT", -PAD, 0)
    lv.sender = UI.Text(card, "head", "text")
    lv.pill = UI.Pill(card, "", "neutral")
    lv.subject = UI.Text(card, "body", "text2", { wrap = true, justifyV = "TOP" })
    lv.subject:SetMaxLines(2)
    lv.expiry = UI.Text(card, "small", "textDim")
    lv.rule = UI.Divider(card, false, "line")
    lv.footRule = UI.Divider(card, false, "line")
    lv.scroll = Mail.ScrollArea(card)
    lv.scroll.esOnResize = function() if S.detail then layoutLetterBody() end end
    lv.body = UI.Text(lv.scroll.child, "body", "text", { wrap = true, justifyV = "TOP" })
    lv.attachLabel = UI.Label(lv.scroll.child, "Attachments")

    lv.goldRow = CreateFrame("Frame", nil, card)
    lv.goldLabel = UI.Text(lv.goldRow, "small", "textDim")
    lv.goldLabel:SetPoint("LEFT", lv.goldRow, "LEFT", 0, 0)
    lv.goldMoney = UI.Money(lv.goldRow, "number", "text")
    lv.goldMoney:SetPoint("LEFT", lv.goldLabel, "RIGHT", 10, 0)
    lv.takeGold = UI.Button(lv.goldRow, "Take gold", function()
        Mail.TakeMoney(current())
    end, { tooltip = "Take gold", tooltipBody = "Takes this letter's gold only." })
    lv.takeGold:SetPoint("RIGHT", lv.goldRow, "RIGHT", 0, 0)
    lv.note = UI.Text(card, "small", "text2", { wrap = true, justifyV = "TOP" })

    lv.takeAll = UI.Button(card, "Take all", onTakeAll, { kind = "primary", tooltip = "Take all",
        tooltipBody = "The letter's gold and every item, in one press. On cash on delivery, one item per press." })
    lv.reply = UI.Button(card, "Reply", onReply, { tooltip = "Reply",
        tooltipBody = "Opens Send with the sender and subject filled in." })
    lv.remove = UI.Button(card, "Delete", onRemove, { kind = "danger", tooltip = "Delete or return",
        tooltipBody = "Asks first. Letters from players go back to them; others can only be deleted." })
    lv.buttons = { lv.takeAll, lv.reply, lv.remove }
    -- Shown with any letter; the gold row, the note and Take all follow the letter.
    lv.parts = { lv.sender, lv.pill, lv.subject, lv.expiry, lv.rule, lv.footRule, lv.scroll,
                 lv.reply, lv.remove }
    UI.Script(card, "OnSizeChanged", function() layoutLetter() end, "inbox letter size")
end

---------------------------------------------------------------------------
-- Away from a mailbox: gold waiting per character
---------------------------------------------------------------------------

local function awayRows()
    local out = {}
    for _, e in ipairs(Data.CharsOnMarket() or {}) do
        local copper, count, at = Mail.Waiting(e.charKey)
        if copper then
            out[#out + 1] = { name = e.name, class = e.class, isMe = e.isMe, copper = copper, count = count or 0, at = at }
        end
    end
    table.sort(out, function(a, b)
        if a.copper ~= b.copper then return a.copper > b.copper end
        return tostring(a.name) < tostring(b.name)
    end)
    return out
end

local function buildAway(parent)
    local f = CreateFrame("Frame", nil, parent)
    S.ui.away = f
    f.esCard = UI.Panel(f, { bg = "panel", border = "line" })
    f.esCard:SetAllPoints()
    f.esTitle = UI.Text(f.esCard, "head", "text", { text = "Visit a mailbox to read and collect your mail." })
    f.esTitle:SetPoint("TOPLEFT", f.esCard, "TOPLEFT", PAD, -PAD)
    f.esTitle:SetPoint("RIGHT", f.esCard, "RIGHT", -PAD, 0)
    f.esText = UI.Text(f.esCard, "small", "textDim", { wrap = true, justifyV = "TOP",
        text = "Gold waiting in the mail on your characters, as each last saw it." })
    f.esList = UI.ScrollList(f.esCard, {
        rowHeight = T().rowHeight + 4,
        emptyTitle = "Nothing known yet",
        emptyText = "Open a mailbox on each character once, and its mail shows here.",
        createRow = function(row)
            row.esName = UI.Text(row, "body", "text")
            row.esName:SetPoint("LEFT", row, "LEFT", 10, 0)
            row.esValue = UI.Text(row, "body", "text", { justify = "RIGHT" })
            row.esValue:SetPoint("RIGHT", row, "RIGHT", -10, 0)
            row.esSeen = UI.Text(row, "small", "textDim", { justify = "RIGHT" })
        end,
        updateRow = function(row, e)
            local name = e.name or "?"
            if e.isMe then name = name .. " (you)" end
            row.esName:SetText(name)
            local color = e.class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[e.class]
            if color then row.esName:SetTextColor(color.r, color.g, color.b) else UI.SetTextStyle(row.esName, nil, "text") end
            local v = (e.copper > 0) and (money(e.copper, { goldOnly = true }) .. " in " .. plural(e.count, "letter", "letters"))
                or (e.count > 0 and plural(e.count, "letter", "letters") or "Nothing waiting")
            row.esValue:SetText(v)
            row.esSeen:SetText("seen " .. ago(e.at))
            row.esSeen:ClearAllPoints()
            row.esSeen:SetPoint("RIGHT", row.esValue, "LEFT", -12, 0)
            local w = row:GetWidth() or 300
            local vw = math.ceil(row.esValue:GetUnboundedStringWidth() or 0)
            local sw = math.ceil(row.esSeen:GetUnboundedStringWidth() or 0)
            row.esSeen:SetShown(w - vw - sw - 40 > 120)
            row.esName:SetWidth(math.max(40, w - vw - (row.esSeen:IsShown() and (sw + 12) or 0) - 40))
        end,
    })
    return f
end

local function layoutAway()
    local f = S.ui.away
    local w = f:GetWidth() or 0
    if w < 50 then return end
    local inner = w - PAD * 2
    local y = PAD + math.ceil(UI.FitTextHeight(f.esTitle, inner)) + 6
    f.esText:ClearAllPoints()
    f.esText:SetPoint("TOPLEFT", f.esCard, "TOPLEFT", PAD, -y)
    y = y + UI.FitTextHeight(f.esText, inner) + 10
    f.esList:ClearAllPoints()
    f.esList:SetPoint("TOPLEFT", f.esCard, "TOPLEFT", 6, -y)
    f.esList:SetPoint("BOTTOMRIGHT", f.esCard, "BOTTOMRIGHT", -6, 6)
end

---------------------------------------------------------------------------
-- Page layout
---------------------------------------------------------------------------

local function chipCounts(letters)
    local n = { all = #letters }
    for _, h in ipairs(letters) do n[h.group] = (n[h.group] or 0) + 1 end
    return n
end

local function layout()
    local ui = S.ui
    local pf = ui.page
    if not pf then return end
    local W, H = pf:GetWidth() or 0, pf:GetHeight() or 0
    if W < 100 or H < 100 then return end
    local open = Mail.IsOpen()
    local y = 0

    -- Row 1: summary, Load more, swap.
    local swapW = ui.swap:IsShown() and (ui.swap:GetWidth() + 6) or 0
    ui.swap:ClearAllPoints()
    ui.swap:SetPoint("TOPRIGHT", pf, "TOPRIGHT", 0, 0)
    local moreW = 0
    if ui.more:IsShown() then
        ui.more:ClearAllPoints()
        ui.more:SetPoint("TOPRIGHT", pf, "TOPRIGHT", -swapW, 0)
        moreW = ui.more:GetWidth() + 8
    end
    local row1 = math.max(28, math.ceil(ui.summary:GetStringHeight() or 16))
    ui.summary:ClearAllPoints()
    ui.summary:SetPoint("LEFT", pf, "TOPLEFT", 0, -row1 / 2)
    ui.summary:SetWidth(math.max(40, W - swapW - moreW - 8))
    y = row1 + 8

    if open then
        -- Row 2: progress bar and the two buttons (they wrap under it when narrow).
        local bh = T().buttonHeight
        local btnW = ui.collect:GetWidth() + 8 + ui.gold:GetWidth()
        local barW = W - btnW - 14
        ui.gold:ClearAllPoints()
        ui.collect:ClearAllPoints()
        ui.bar:ClearAllPoints()
        if barW >= 180 then
            ui.bar:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -(y + math.floor((bh - 18) / 2)))
            ui.bar:SetWidth(barW)
            ui.gold:SetPoint("TOPRIGHT", pf, "TOPRIGHT", 0, -y)
            ui.collect:SetPoint("RIGHT", ui.gold, "LEFT", -8, 0)
            y = y + bh + 8
        else
            ui.bar:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -y)
            ui.bar:SetWidth(W)
            y = y + 18 + 8
            ui.collect:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -y)
            ui.gold:SetPoint("LEFT", ui.collect, "RIGHT", 8, 0)
            y = y + bh + 8
        end
        -- The next take, and the last press's note.
        ui.status:ClearAllPoints()
        ui.status:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -y)
        local sh = UI.FitTextHeight(ui.status, W)
        if sh > 0 then y = y + sh + 8 end
        -- Chips (wrap).
        local ch = T().controlHeight
        local x = 0
        local any = false
        for _, chip in ipairs(ui.chips) do
            if chip:IsShown() then
                local cw = chip:GetWidth()
                if x > 0 and x + cw > W then
                    x = 0
                    y = y + ch + 6
                end
                chip:ClearAllPoints()
                chip:SetPoint("TOPLEFT", pf, "TOPLEFT", x, -y)
                x = x + cw + 6
                any = true
            end
        end
        if any then y = y + ch + 10 end

        -- Body: the list and the letter.
        local bodyH = math.max(60, H - y)
        local listW
        if W >= LIST_MIN + LETTER_MIN + GAP then
            listW = math.max(LIST_MIN, math.min(math.floor(W * 0.44), W - LETTER_MIN - GAP))
        else
            listW = math.floor((W - GAP) / 2)
        end
        ui.listCard:ClearAllPoints()
        ui.listCard:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -y)
        ui.listCard:SetSize(listW, bodyH)
        ui.letterCard:ClearAllPoints()
        ui.letterCard:SetPoint("TOPLEFT", pf, "TOPLEFT", listW + GAP, -y)
        ui.letterCard:SetSize(W - listW - GAP, bodyH)
    else
        ui.away:ClearAllPoints()
        ui.away:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, -y)
        ui.away:SetPoint("BOTTOMRIGHT", pf, "BOTTOMRIGHT", 0, 0)
        layoutAway()
    end
end

---------------------------------------------------------------------------
-- Render
---------------------------------------------------------------------------

local function filtered(letters)
    if S.filter == "all" then return letters end
    local out = {}
    for _, h in ipairs(letters) do
        if h.group == S.filter then out[#out + 1] = h end
    end
    return out
end

local function indexOf(list, h)
    if not h then return nil end
    -- Same sig and index first (letters can share a sig), then the sig alone.
    local loose
    for i, x in ipairs(list) do
        if x.sig == h.sig then
            if x == h or x.index == h.index then return i end
            loose = loose or i
        end
    end
    return loose
end

-- Keeps the open letter across inbox updates. When it went (an emptied AH
-- letter vanishes), the next letter at the same place opens: Take all,
-- next letter, Take all.
local function keepSelection(letters, items)
    if not S.sel then return end
    -- Letters can share a sig (a batch of "Auction expired: X"): prefer the
    -- one at the same inbox index, else the same sig nearest that index.
    local want = tonumber(S.sel.index) or 0
    local best, bestD
    for _, h in ipairs(letters) do
        if h.sig == S.sel.sig then
            local d = math.abs((tonumber(h.index) or 0) - want)
            if not best or d < bestD then best, bestD = h, d end
            if d == 0 then break end
        end
    end
    if best then
        S.sel = best
        S.selPos = indexOf(items, best) or S.selPos
        return
    end
    local pos = math.min(S.selPos or 1, #items)
    S.sel = items[pos]
    S.selPos = S.sel and pos or nil
end

local function renderHeader(open)
    local ui = S.ui
    if open then
        local sum = Mail.Summary()
        if not Mail.IsReady() or not sum then
            ui.summary:SetText("Reading your mail...")
        else
            local parts = { money(sum.money, { goldOnly = true }) .. " waiting",
                            plural(sum.total, "letter", "letters") }
            if sum.items > 0 then parts[#parts + 1] = plural(sum.items, "item", "items") end
            ui.summary:SetText(table.concat(parts, MIDDOT))
        end
        local more = sum and sum.total > sum.shown
        ui.more:SetShown(more and true or false)
        if more then
            local canCheck = false
            if C_Mail and C_Mail.CanCheckInbox then canCheck = bool(C_Mail.CanCheckInbox()) end
            ui.more:SetEnabled(canCheck)
        end
        local done, all = Mail.Progress()
        if all > 0 and Mail.IsReady() then
            ui.bar:SetProgress(done / all)
            ui.bar:SetLabel(string.format("%d of %d taken", done, all))
        else
            ui.bar:SetProgress(0)
            ui.bar:SetLabel(Mail.IsReady() and "Nothing to take" or "")
        end
        local st = Mail.NextState()
        local note, kind = Mail.Note()
        local text = st.nextText or ""
        local color = st.confirm and "warn" or "text2"
        if note then
            text = note .. "  " .. text
            if kind == "warn" then color = "warn" end
        end
        ui.status:SetText(text)
        UI.SetTextStyle(ui.status, nil, color)
        ui.collect:SetEnabled(st.canPress and st.target ~= nil)
        ui.gold:SetEnabled(st.canPress and st.goldTarget ~= nil)
    else
        local copper, count = Mail.TotalWaiting()
        if (copper or 0) > 0 or (count or 0) > 0 then
            ui.summary:SetText(money(copper or 0, { goldOnly = true }) .. " waiting" .. MIDDOT ..
                plural(count or 0, "letter", "letters") .. " on your characters")
        else
            ui.summary:SetText("No mail known to be waiting")
        end
        ui.more:Hide()
    end
    ui.swap:SetShown(call(Mail.Takeover, "Wanted") ~= nil)
end

render = function()
    if not (S.built and S.shown) then return end
    local ui = S.ui
    local open = Mail.IsOpen()
    for _, r in ipairs(ui.openParts) do r:SetShown(open) end
    ui.away:SetShown(not open)
    renderHeader(open)
    if open then
        local letters = Mail.Letters()
        local counts = chipCounts(letters)
        if S.filter ~= "all" and (counts[S.filter] or 0) == 0 then S.filter = "all" end
        for _, chip in ipairs(ui.chips) do
            local n = counts[chip.esKey] or 0
            chip:SetLabel(chip.esText0 .. " " .. n)
            chip:SetShown(chip.esKey == "all" or n > 0)
            chip:SetOn(chip.esKey == S.filter)
        end
        local items = filtered(letters)
        keepSelection(letters, items)
        ui.list:SetEmpty(Mail.IsReady() and "No letters" or "Reading your mail...",
            Mail.IsReady() and "Your mailbox is empty." or nil)
        ui.list:SetItems(items)
        ui.list:SetSelected(S.sel)
        S.detail = S.sel and Mail.Letter(S.sel) or nil
        if not S.detail then S.sel, S.selPos = nil, nil end
        fillLetter()
    else
        S.sel, S.selPos, S.detail = nil, nil, nil
        ui.away.esList:SetItems(awayRows())
    end
    layout()
end

renderSoon = function()
    if not (S.built and S.shown) then return end
    ns.Debounce("inbox render", 0.05, render, "inbox render")
end

---------------------------------------------------------------------------
-- Build
---------------------------------------------------------------------------

local function build(pf)
    local ui = S.ui
    ui.page = pf
    ui.summary = UI.Text(pf, "body", "text")
    ui.swap = UI.IconButton(pf, "swap", "Use the game's mailbox", function(self)
        call(Mail.Takeover, "SwapMenu", self)
    end, { glyph = true, size = 28, desc = "Asks first. Switch back with the Coffers button on the game's window, or in Settings." })
    ui.more = UI.Button(pf, "Load more", function()
        if type(CheckInbox) == "function" then CheckInbox() end
        ui.more:Disable()
    end, { kind = "ghost", tooltip = "Load more letters",
           tooltipBody = "The game sends 50 letters at a time; more arrive as you take these. This asks for them now." })
    ui.more:Hide()

    ui.bar = UI.ProgressBar(pf, { height = 18 })
    ui.collect = UI.Button(pf, "Collect next", function() Mail.CollectNextClick() end,
        { kind = "primary", tooltip = "Collect next", tooltipBody =
          "Takes the next letter's gold, else its next item. Skips COD and GM letters. " .. KEY_TIP })
    ui.gold = UI.Button(pf, "Gold next", function() Mail.GoldNextClick() end,
        { tooltip = "Gold next", tooltipBody = "Takes the next gold only. " .. KEY_TIP })
    ui.status = UI.Text(pf, "small", "text2", { wrap = true, justifyV = "TOP" })

    ui.chips = {}
    local defs = { { key = "all", label = "All", tip = "Every letter." } }
    for _, g in ipairs(Mail.GROUPS or {}) do defs[#defs + 1] = g end
    for _, g in ipairs(defs) do
        local chip = UI.Chip(pf, g.label, function(self)
            S.filter = self.esKey
            for _, c in ipairs(ui.chips) do c:SetOn(c.esKey == S.filter) end
            if ui.list then ui.list:ScrollToIndex(1) end
            render()
        end, { radio = true, on = g.key == "all", tooltip = g.label, tooltipBody = g.tip })
        chip.esKey, chip.esText0 = g.key, g.label
        ui.chips[#ui.chips + 1] = chip
    end

    ui.listCard = UI.Panel(pf, { bg = "panel", border = "line" })
    ui.list = UI.ScrollList(ui.listCard, {
        rowHeight = rowHeight(),
        selectable = true,
        keyOf = function(h) return tostring(h.sig) .. "#" .. tostring(h.index) end,
        createRow = createRow,
        updateRow = updateRow,
        onEnter = rowEnter,
        onLeave = rowLeave,
        onClick = function(h, _, _, list)
            S.sel = h
            S.selPos = indexOf(list:GetItems(), h)
            S.ui.lv.scroll:SetOffset(0)
            render()
        end,
        emptyTitle = "No letters",
        emptyText = "Your mailbox is empty.",
    })
    ui.list:SetPoint("TOPLEFT", ui.listCard, "TOPLEFT", 4, -4)
    ui.list:SetPoint("BOTTOMRIGHT", ui.listCard, "BOTTOMRIGHT", -4, 4)
    -- Row widths decide whether the mini icons fit: redraw when it changes.
    UI.Script(ui.listCard, "OnSizeChanged", function()
        if ui.list:GetItems()[1] then ui.list:Refresh() end
    end, "inbox list size")

    ui.letterCard = UI.Panel(pf, { bg = "panel", border = "line" })
    buildLetter(ui.letterCard)
    buildAway(pf)

    ui.openParts = { ui.bar, ui.collect, ui.gold, ui.status, ui.listCard, ui.letterCard }
    for _, c in ipairs(ui.chips) do ui.openParts[#ui.openParts + 1] = c end
    UI.Script(pf, "OnSizeChanged", function() layout() end, "inbox size")
    S.built = true
end

---------------------------------------------------------------------------
-- Page, signals
---------------------------------------------------------------------------

if ns.Window and ns.Window.RegisterPage then
    Inbox.page = ns.Window.RegisterPage("inbox", {
        title = "Inbox",
        navGroup = "mail",
        order = 10,
        build = build,
        onShow = function()
            S.shown = true
            render()
        end,
        onHide = function()
            S.shown = false
            UI.ClosePopover()
        end,
    })
end

ns.Listen("MailChanged", function() renderSoon() end, "inbox mail changed")
ns.Listen("OwnerChanged", function(what) if what == "mail" then renderSoon() end end, "inbox owner")
ns.Listen("SetupDone", function() renderSoon() end, "inbox setup")
ns.On("PLAYER_MONEY", function()
    if S.shown and S.detail and S.detail.h.cod > 0 then renderSoon() end
end, "inbox money")

-- Font changes move every height and width: rows, then the layout.
ns.Listen("ThemeChanged", function()
    if not S.built then return end
    local list = S.ui.list
    local h = rowHeight()
    if list.esRowHeight ~= h then
        list.esRowHeight = h
        for _, row in ipairs(list.esRows) do row:SetHeight(h) end
        list:SetItems(list:GetItems())
    end
    if S.shown then render() end
end, "inbox theme")

---------------------------------------------------------------------------
-- Probe (read-only)
---------------------------------------------------------------------------

ns.Probe.Register("inbox", function(add)
    add("page built: %s, shown: %s, filter: %s, letters listed: %d", tostring(S.built), tostring(S.shown),
        S.filter, S.built and #S.ui.list:GetItems() or 0)
    local d = S.detail
    if d then
        add("open letter: #%d %s, kind %s, %d attachments, invoice %s, can delete %s", d.index,
            tostring(d.h.sender), tostring(d.kind), #d.attachments, tostring(d.invoice and d.invoice.type),
            tostring(d.canDelete))
    else
        add("open letter: none")
    end
    add("CheckInbox %s, CanCheckInbox %s, GameTooltip:SetInboxItem %s (T50)", type(CheckInbox),
        type(C_Mail and C_Mail.CanCheckInbox), type(GameTooltip and GameTooltip.SetInboxItem))
end)
