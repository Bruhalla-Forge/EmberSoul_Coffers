-- EmberSoul Coffers: the Send page (GPL-3.0, see Core.lua).
--
-- Mailbox > Send in the main window, at a mailbox:
--   * To, with suggestions: your characters on this market first, then the
--     game's own name suggestions (friends, guild, group, recent);
--   * Subject (filled from the first attachment when left empty, like the
--     game's window), and a message box;
--   * Send gold, or cash on delivery when an item is attached;
--   * up to 12 attachments: click a bag item in the list on the right, drop
--     an item on a slot or the message box, or right-click a bag item while
--     this page shows (the game's own send-form flag); right-click a slot to
--     take its item back;
--   * postage, and Send.
-- The attachments live in the game's send form (ClickSendMailItemButton);
-- this page only shows them. Sending is one SendMail call inside the
-- player's click. The gold sent and the postage are booked under "Mail from
-- players" (D4).
--
-- API: Mail.Send.IsPending(), Mail.Send.Prefill({ to, subject, reply }).

local ADDON, ns = ...
local Mail = ns.Mail
local Data, UI, Theme = ns.Data, ns.UI, ns.Theme

Mail.Send = Mail.Send or {}
local Send = Mail.Send

local PAD = 12
local GAP = 12
local SLOT = 36
local MAX_SEND = 12          -- ATTACHMENTS_MAX_SEND (MailFrame.lua)
local MAX_COD_GOLD = 10000   -- MAX_COD_AMOUNT (MailFrame.lua)
local SEND_TIMEOUT = 15
local CONFIRM_CLOSED_WAIT = 6  -- after the game's send confirm closes
local CONFIRM_CAP = 120        -- matches the ledger Retime while confirming
local SUGGEST_MAX = 8

local S = {
    built = false,
    shown = false,
    ui = {},
    mode = "gold",           -- "gold" | "cod"
    prevItemTitle = "",      -- the subject we filled from an attachment
    reply = nil,             -- { index, sig } of the letter being answered
    sending = nil,           -- { tag, to, at, reply, confirm, token }
    note = nil, noteKind = nil,
    lastError = nil, lastErrorAt = 0,
    search = "",
    token = 0,
}

local function T() return Theme.tokens end

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function money(c, opts) return UI.FormatMoney(c, opts) end

local function plain(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return v
end

local function myMoney()
    local m = plain(GetMoney())
    return tonumber(m) or 0
end

local function trim(s)
    return ((s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function eventValid(name)
    if C_EventUtils and C_EventUtils.IsEventValid then return C_EventUtils.IsEventValid(name) end
    return false
end

local function setNote(text, kind)
    S.note, S.noteKind = text, kind
end

function Send.IsPending() return S.sending ~= nil end

---------------------------------------------------------------------------
-- The game's send form
---------------------------------------------------------------------------

-- The attachments: array of { i, name, itemID, texture, count, quality }.
local function attachments()
    local out = {}
    if type(HasSendMailItem) ~= "function" or type(GetSendMailItem) ~= "function" then return out end
    for i = 1, MAX_SEND do
        local ok, has = pcall(HasSendMailItem, i)
        if ok and plain(has) then
            local ok2, name, itemID, tex, count, quality = pcall(GetSendMailItem, i)
            if ok2 then
                out[#out + 1] = { i = i, name = plain(name), itemID = plain(itemID), texture = plain(tex),
                                  count = tonumber(plain(count)) or 1, quality = plain(quality) }
            end
        end
    end
    return out
end

local function postage()
    if type(GetSendMailPrice) ~= "function" then return 0 end
    local ok, p = pcall(GetSendMailPrice)
    return ok and tonumber(plain(p)) or 0
end

local function codEnabled()
    if not (C_Mail and C_Mail.IsCODEnabled) then return true end
    local ok, on = pcall(C_Mail.IsCODEnabled)
    return ok and plain(on) == true
end

-- The subject the game's window would give: the first item's name (count).
local function itemTitle(atts)
    local a = atts[1]
    if not (a and a.name) then return "" end
    if a.count and a.count > 1 then return a.name .. " (" .. a.count .. ")" end
    return a.name
end

-- Our To box must keep the keyboard: the game's send form focuses its own
-- To box after a letter goes out (SendMailFrame_Reset, MailFrame.lua:1426).
local function releaseGameFocus()
    local box = _G.SendMailNameEditBox
    if type(box) == "table" and box.HasFocus and box:HasFocus() then box:ClearFocus() end
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

local render, renderSoon
local armSendTimeout

-- Form state the Send button needs. -> ok, reason
local function canSend(atts)
    local ui = S.ui
    if not Mail.IsOpen() then return false, "Visit a mailbox to send." end
    if S.sending then return false, S.sending.confirm and "Confirm in the game's dialog." or "Sending..." end
    if call(Mail, "Busy") then return false, "Waiting for the mailbox..." end
    local to = trim(ui.to:GetText())
    if to == "" then return false, "Who is it to?" end
    if trim(ui.subject:GetText()) == "" then return false, "Add a subject." end
    local copper = ui.money:GetCopper()
    local post = postage()
    if S.mode == "cod" then
        if #atts == 0 then return false, "Cash on delivery needs an item." end
        if copper <= 0 then return false, "Set the amount to collect." end
        if copper > MAX_COD_GOLD * 10000 then
            return false, "Cash on delivery can't be over " .. MAX_COD_GOLD .. " gold."
        end
        if post > myMoney() then return false, "You can't pay the postage." end
    else
        if copper + post > myMoney() then return false, "You don't have that much gold, with postage." end
    end
    return true
end

local function renderSlots(atts)
    local ui = S.ui
    local byI = {}
    for _, a in ipairs(atts) do byI[a.i] = a end
    for i = 1, MAX_SEND do
        local b = ui.slots[i]
        local a = byI[i]
        b.esAttach = a
        if a then
            b.esIconF:SetItem(a.texture, a.quality)
            b.esIconF.esIcon:Show()
            b.esCount:SetText((a.count and a.count > 1) and tostring(a.count) or "")
        else
            b.esIconF:SetItem(nil, nil)
            b.esIconF.esIcon:Hide()
            b.esCount:SetText("")
        end
    end
    ui.attachLabel:SetText(string.upper(string.format("Attachments (%d of %d)", #atts, MAX_SEND)))
end

-- Bag items that could go in the mail, filtered by the search.
local function bagRows()
    local out = {}
    local inv = ns.Inv
    if not (inv and inv.BagSlots) then return out end
    local q = string.lower(trim(S.search))
    for _, s in ipairs(inv.BagSlots()) do
        if not s.bound then
            local locked = s.locked
            if C_Container and C_Container.GetContainerItemInfo then
                local info = C_Container.GetContainerItemInfo(s.bag, s.slot)
                local l = info and plain(info.isLocked)
                locked = l == true
                if info and plain(info.isBound) == true then locked = true end
            end
            if not locked then
                local name = s.link and s.link:match("%[(.-)%]") or nil
                if not name and C_Item and C_Item.GetItemNameByID then
                    name = plain(C_Item.GetItemNameByID(s.itemID))
                end
                name = name or ("Item " .. tostring(s.itemID))
                if q == "" or string.find(string.lower(name), q, 1, true) then
                    out[#out + 1] = { bag = s.bag, slot = s.slot, itemID = s.itemID, count = s.count, link = s.link,
                                      quality = s.quality, icon = s.icon, name = name }
                end
            end
        end
    end
    table.sort(out, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        if a.bag ~= b.bag then return a.bag < b.bag end
        return a.slot < b.slot
    end)
    return out
end

local function layout()
    local ui = S.ui
    local pf = ui.page
    if not pf then return end
    local W, H = pf:GetWidth() or 0, pf:GetHeight() or 0
    if W < 100 or H < 100 then return end
    local open = Mail.IsOpen()
    ui.away:SetShown(not open)
    ui.formCard:SetShown(open)
    ui.attachCard:SetShown(open)
    if not open then
        ui.away:ClearAllPoints()
        ui.away:SetPoint("CENTER", pf, "CENTER", 0, 20)
        return
    end
    -- Two cards: the letter on the left, the attachments on the right.
    local slotsW = 6 * SLOT + 5 * 6
    local rightW = math.max(slotsW + PAD * 2, math.min(math.floor(W * 0.42), 360))
    if W - rightW - GAP < 330 then rightW = math.max(slotsW + PAD * 2, W - GAP - 330) end
    local leftW = W - rightW - GAP
    ui.formCard:ClearAllPoints()
    ui.formCard:SetPoint("TOPLEFT", pf, "TOPLEFT", 0, 0)
    ui.formCard:SetSize(leftW, H)
    ui.attachCard:ClearAllPoints()
    ui.attachCard:SetPoint("TOPLEFT", pf, "TOPLEFT", leftW + GAP, 0)
    ui.attachCard:SetSize(rightW, H)

    -- Left card, top down: To, Subject, then from the bottom up: Send,
    -- status, postage, amount, mode; the message box takes what is left.
    local inner = leftW - PAD * 2
    local y = PAD
    local function field(label, box)
        label:ClearAllPoints()
        label:SetPoint("TOPLEFT", ui.formCard, "TOPLEFT", PAD, -y)
        y = y + math.ceil(label:GetStringHeight() or 12) + 4
        box:ClearAllPoints()
        box:SetPoint("TOPLEFT", ui.formCard, "TOPLEFT", PAD, -y)
        box:SetWidth(inner)
        y = y + box:GetHeight() + 10
    end
    field(ui.toLabel, ui.to)
    field(ui.subjectLabel, ui.subject)
    ui.msgLabel:ClearAllPoints()
    ui.msgLabel:SetPoint("TOPLEFT", ui.formCard, "TOPLEFT", PAD, -y)
    y = y + math.ceil(ui.msgLabel:GetStringHeight() or 12) + 4
    local msgTop = y

    local bh = T().buttonHeight
    local bottom = PAD
    ui.sendBtn:ClearAllPoints()
    ui.sendBtn:SetPoint("BOTTOMRIGHT", ui.formCard, "BOTTOMRIGHT", -PAD, bottom)
    ui.clearBtn:ClearAllPoints()
    ui.clearBtn:SetPoint("RIGHT", ui.sendBtn, "LEFT", -8, 0)
    ui.postage:ClearAllPoints()
    ui.postage:SetPoint("BOTTOMLEFT", ui.formCard, "BOTTOMLEFT", PAD, bottom + math.floor((bh - 14) / 2))
    ui.postage:SetWidth(math.max(40, inner - ui.sendBtn:GetWidth() - ui.clearBtn:GetWidth() - 20))
    bottom = bottom + bh + 8
    ui.status:ClearAllPoints()
    local sh = UI.FitTextHeight(ui.status, inner)
    ui.status:SetPoint("BOTTOMLEFT", ui.formCard, "BOTTOMLEFT", PAD, bottom)
    if sh > 0 then bottom = bottom + sh + 8 end
    -- Mode and amount: one row when they fit, else two.
    local ch = T().controlHeight + 2
    local segW, moneyW = ui.mode:GetWidth() or 160, ui.money:GetWidth() or 200
    ui.money:ClearAllPoints()
    ui.mode:ClearAllPoints()
    if segW + 12 + moneyW <= inner then
        ui.mode:SetPoint("BOTTOMLEFT", ui.formCard, "BOTTOMLEFT", PAD, bottom + 1)
        ui.money:SetPoint("BOTTOMRIGHT", ui.formCard, "BOTTOMRIGHT", -PAD, bottom)
        bottom = bottom + ch + 10
    else
        ui.money:SetPoint("BOTTOMLEFT", ui.formCard, "BOTTOMLEFT", PAD, bottom)
        bottom = bottom + ch + 8
        ui.mode:SetPoint("BOTTOMLEFT", ui.formCard, "BOTTOMLEFT", PAD, bottom)
        bottom = bottom + ch + 10
    end
    ui.msgBox:ClearAllPoints()
    ui.msgBox:SetPoint("TOPLEFT", ui.formCard, "TOPLEFT", PAD, -msgTop)
    ui.msgBox:SetPoint("BOTTOMRIGHT", ui.formCard, "BOTTOMRIGHT", -PAD, bottom)

    -- Right card: label, the 12 slots, then the bag list with its search.
    local rinner = rightW - PAD * 2
    local per = math.max(1, math.min(MAX_SEND, math.floor((rinner + 6) / (SLOT + 6))))
    local ry = PAD
    ui.attachLabel:ClearAllPoints()
    ui.attachLabel:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", PAD, -ry)
    ry = ry + math.ceil(ui.attachLabel:GetStringHeight() or 12) + 6
    for i = 1, MAX_SEND do
        local b = ui.slots[i]
        local col, row = (i - 1) % per, math.floor((i - 1) / per)
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", PAD + col * (SLOT + 6), -(ry + row * (SLOT + 6)))
    end
    ry = ry + math.ceil(MAX_SEND / per) * (SLOT + 6) + 4
    ui.slotHint:ClearAllPoints()
    ui.slotHint:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", PAD, -ry)
    ry = ry + UI.FitTextHeight(ui.slotHint, rinner) + 10
    ui.bagLabel:ClearAllPoints()
    ui.bagLabel:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", PAD, -ry)
    ry = ry + math.ceil(ui.bagLabel:GetStringHeight() or 12) + 4
    ui.search:ClearAllPoints()
    ui.search:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", PAD, -ry)
    ui.search:SetWidth(rinner)
    ry = ry + ui.search:GetHeight() + 6
    ui.bags:ClearAllPoints()
    ui.bags:SetPoint("TOPLEFT", ui.attachCard, "TOPLEFT", 4, -ry)
    ui.bags:SetPoint("BOTTOMRIGHT", ui.attachCard, "BOTTOMRIGHT", -4, 4)
end

render = function()
    if not (S.built and S.shown) then return end
    local ui = S.ui
    local open = Mail.IsOpen()
    local atts = open and attachments() or {}

    -- Subject follows the first item while the player hasn't typed one.
    if open then
        local title = itemTitle(atts)
        local subj = ui.subject:GetText() or ""
        if #atts > 0 then
            if subj == "" or subj == S.prevItemTitle then
                ui.subject:SetText(title)
                S.prevItemTitle = title
            end
        else
            if subj ~= "" and subj == S.prevItemTitle then ui.subject:SetText("") end
            S.prevItemTitle = ""
        end
    end

    -- Cash on delivery only with an item, and only when the game allows it.
    local codOK = #atts > 0 and codEnabled()
    if not codOK and S.mode == "cod" then S.mode = "gold" end
    local wantItems = codOK and 2 or 1
    if ui.modeCount ~= wantItems then
        ui.modeCount = wantItems
        local items = { { value = "gold", label = "Send gold", tooltip = "The gold goes with the letter." } }
        if codOK then
            items[2] = { value = "cod", label = "Cash on delivery",
                         tooltip = "They pay this much to take the items. Up to " .. MAX_COD_GOLD .. " gold." }
        end
        ui.mode:SetItems(items)
    end
    ui.mode:SetValue(S.mode)

    renderSlots(atts)
    local post = postage()
    ui.postage:SetText("Postage " .. money(post, { style = "letters" }))
    UI.SetTextStyle(ui.postage, nil, post > myMoney() and "bad" or "textDim")

    local ok, why = canSend(atts)
    ui.sendBtn:SetEnabled(ok)
    local text, color = S.note, (S.noteKind == "warn" and "warn") or (S.noteKind == "good" and "good") or "text2"
    if not text and not ok and why and (trim(ui.to:GetText()) ~= "" or #atts > 0 or ui.money:GetCopper() > 0) then
        text, color = why, "textDim"
    end
    if S.sending then text, color = why, "warn" end
    ui.status:SetText(text or "")
    UI.SetTextStyle(ui.status, nil, color)

    local full = #atts >= MAX_SEND
    ui.bagsFull = full
    ui.bags:SetEmpty(full and "All 12 slots are full" or "Nothing to attach",
        full and "Take an item out to add another." or
        (trim(S.search) ~= "" and "No bag item matches that search." or "Items you can mail show here."))
    ui.bags:SetItems((open and not full) and bagRows() or {})
    layout()
end

renderSoon = function()
    if not (S.built and S.shown) then return end
    ns.Debounce("send render", 0.05, render, "send render")
end

---------------------------------------------------------------------------
-- Attaching
---------------------------------------------------------------------------

local function cursorHasItem()
    return type(CursorHasItem) == "function" and plain(CursorHasItem()) and true or false
end

-- Puts what is on the cursor into the first free slot. Inside a click.
local function dropCursor()
    if not Mail.IsOpen() or type(ClickSendMailItemButton) ~= "function" then return end
    if cursorHasItem() then
        ClickSendMailItemButton()
        if cursorHasItem() then
            ClearCursor()
            setNote("That item can't be mailed.", "warn")
        else
            setNote(nil)
        end
        renderSoon()
        return true
    end
    -- Gold on the cursor goes to the amount (MailFrame.lua:1482-1491).
    if type(GetCursorMoney) == "function" then
        local c = tonumber(plain(GetCursorMoney())) or 0
        if c > 0 then
            local ui = S.ui
            ui.money:SetCopper(ui.money:GetCopper() + c)
            if type(DropCursorMoney) == "function" then DropCursorMoney() end
            renderSoon()
            return true
        end
    end
    return false
end

-- A bag item from the list: picked up and put in the first free slot, in
-- the same click.
local function attachFromBag(e)
    if not Mail.IsOpen() or S.ui.bagsFull then return end
    if type(ClickSendMailItemButton) ~= "function" or not (C_Container and C_Container.PickupContainerItem) then return end
    if cursorHasItem() then
        dropCursor()
        return
    end
    local info = C_Container.GetContainerItemInfo(e.bag, e.slot)
    if not info or plain(info.itemID) ~= e.itemID or plain(info.isLocked) == true then
        setNote("That item moved; pick it again.", "warn")
        renderSoon()
        return
    end
    C_Container.PickupContainerItem(e.bag, e.slot)
    if not cursorHasItem() then
        setNote("That item can't be picked up right now.", "warn")
        renderSoon()
        return
    end
    ClickSendMailItemButton()
    if cursorHasItem() then
        ClearCursor()
        setNote("That item can't be mailed.", "warn")
    else
        setNote(nil)
    end
    renderSoon()
end

local function slotClick(self, button)
    if not Mail.IsOpen() or type(ClickSendMailItemButton) ~= "function" then return end
    -- Right-click: the item goes back to the bags (MailFrame.lua:1495).
    -- Left-click: swaps with the cursor, or picks the item up.
    ClickSendMailItemButton(self.esIndex, button == "RightButton")
    if button ~= "RightButton" and cursorHasItem() and not self.esAttach then
        -- An item the slot refused stays on the cursor: put it back.
        ClearCursor()
        setNote("That item can't be mailed.", "warn")
    end
    renderSoon()
end

local function slotEnter(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if self.esAttach and pcall(GameTooltip.SetSendMailItem, GameTooltip, self.esIndex) then
        local r, g, b = Theme.Color("textDim")
        GameTooltip:AddLine("Right-click to take it back.", r, g, b)
    else
        GameTooltip:SetText("Attachment slot " .. self.esIndex, Theme.Color("text"))
        local r, g, b = Theme.Color("textDim")
        GameTooltip:AddLine("Drop an item here, or click one in your bags list.", r, g, b, true)
    end
    GameTooltip:Show()
end

---------------------------------------------------------------------------
-- To: suggestions
---------------------------------------------------------------------------

local function realmKey(r) return (r or ""):gsub("[%s%-]", "") end

-- Your characters on this market first, then the game's suggestions.
local function suggestions(text)
    local out, seen = {}, {}
    local q = string.lower(trim(text))
    if q == "" then return out end
    local me = Data.Me and Data.Me() or {}
    local myRealm = realmKey(me.realm)
    -- Only alts that can get mail from here: same faction (when both are
    -- known) and this realm or one connected to it.
    local reach = { [string.lower(myRealm)] = true }
    if C_AutoComplete and C_AutoComplete.GetAutoCompleteRealms then
        local ok, realms = pcall(C_AutoComplete.GetAutoCompleteRealms)
        if ok and type(realms) == "table" then
            for _, r in ipairs(realms) do
                if type(r) == "string" then reach[string.lower(realmKey(r))] = true end
            end
        end
    end
    for _, e in ipairs((Data.CharsOnMarket and Data.CharsOnMarket()) or {}) do
        local realm = e.c and e.c.realm
        local faction = e.c and e.c.faction
        local sameFaction = not (faction and me.faction) or faction == me.faction
        local inReach = realm == nil or realm == "" or reach[string.lower(realmKey(realm))]
        if not e.isMe and e.name and sameFaction and inReach then
            local name = e.name
            if realm and realmKey(realm) ~= myRealm then name = name .. "-" .. realmKey(realm) end
            if string.lower(name):sub(1, #q) == q and not seen[string.lower(name)] then
                seen[string.lower(name)] = true
                out[#out + 1] = { value = name, label = name .. "  (your character)" }
            end
        end
    end
    if C_AutoComplete and C_AutoComplete.GetAutoCompleteResults then
        local list = _G.AUTOCOMPLETE_LIST and _G.AUTOCOMPLETE_LIST.MAIL
        local include = (list and list.include) or 0xffffffff
        local exclude = (list and list.exclude) or (Enum.AutoCompleteEntryFlag and Enum.AutoCompleteEntryFlag.Bnet) or 0
        local ok, res = pcall(C_AutoComplete.GetAutoCompleteResults, trim(text), SUGGEST_MAX, #trim(text), true,
            include, exclude)
        if ok and type(res) == "table" then
            for _, r in ipairs(res) do
                local name = type(r) == "table" and plain(r.name)
                if type(name) == "string" and name ~= "" and not seen[string.lower(name)] then
                    seen[string.lower(name)] = true
                    out[#out + 1] = { value = name, label = name }
                end
                if #out >= SUGGEST_MAX then break end
            end
        end
    end
    -- Nothing to offer when the only match is what is typed already.
    if #out == 1 and string.lower(out[1].value) == q then return {} end
    return out
end

local function showSuggestions()
    local ui = S.ui
    if not ui.to:HasFocus() then return end
    local items = suggestions(ui.to:GetText())
    if #items == 0 then
        if UI.IsPopoverOpenFor(ui.to) then UI.ClosePopover() end
        return
    end
    UI.OpenPopover(ui.to, items, function(value)
        ui.to:SetText(value)
        ui.to:SetCursorPosition(#value)
        ui.subject:SetFocus()
        renderSoon()
    end, { width = math.max(200, math.floor(ui.to:GetWidth() or 200)), maxRows = SUGGEST_MAX, noCatcher = true })
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

local function onUIError(_, _, message)
    if not S.sending then return end
    message = plain(message)
    if type(message) == "string" then
        S.lastError, S.lastErrorAt = message, GetTime()
    end
end

local function finishSending()
    local s = S.sending
    S.sending = nil
    ns.Off("UI_ERROR_MESSAGE", onUIError)
    return s
end

-- Gives up on a send with no answer after `seconds`, unless it is waiting
-- on the game's confirm by then. Each arm has its own serial, so a re-arm
-- replaces the earlier one.
armSendTimeout = function(s, seconds, note)
    if not s then return end
    s.arm = (s.arm or 0) + 1
    local arm, token = s.arm, s.token
    ns.After(seconds, function()
        local cur = S.sending
        if not (cur and cur.token == token and cur.arm == arm) or cur.confirm then return end
        finishSending()
        call(ns.Ledger, "Retime", cur.tag, 0)
        setNote(note, "warn")
        renderSoon()
    end, "send timeout")
end

-- Clears the letter (keeps To: several letters to one alt is common).
local function clearForm(keepTo)
    local ui = S.ui
    if not keepTo then ui.to:SetText("") end
    ui.subject:SetText("")
    ui.msg:SetText("")
    ui.money:SetCopper(0)
    S.mode = "gold"
    S.prevItemTitle = ""
    S.reply = nil
end

local function onSendClick()
    local ui = S.ui
    local atts = attachments()
    local ok, why = canSend(atts)
    if not ok then
        setNote(why, "warn")
        render()
        return
    end
    if type(SendMail) ~= "function" or type(SetSendMailMoney) ~= "function" or type(SetSendMailCOD) ~= "function" then
        setNote("The game's mail functions are missing.", "warn")
        render()
        return
    end
    ui.to:ClearFocus()
    ui.subject:ClearFocus()
    ui.msg:ClearFocus()
    local to, subject, body = trim(ui.to:GetText()), trim(ui.subject:GetText()), ui.msg:GetText() or ""
    local copper = ui.money:GetCopper()
    -- The game's own order (MailFrame.lua:1258-1273): both to zero, then one.
    SetSendMailCOD(0)
    SetSendMailMoney(0)
    if copper > 0 then
        if S.mode == "cod" then SetSendMailCOD(copper) else SetSendMailMoney(copper) end
    end
    local post = postage()
    S.token = S.token + 1
    local tag = "send" .. S.token
    local out = post + ((S.mode == "gold") and copper or 0)
    call(ns.Ledger, "Expect", "mailPlayer", { copper = out, detail = to, tag = tag, ttl = 10 })
    local replyIndex = nil
    if S.reply then replyIndex = Mail.Find(S.reply) end
    S.sending = { tag = tag, to = to, at = GetTime(), reply = S.reply ~= nil, token = S.token }
    S.lastError = nil
    ns.On("UI_ERROR_MESSAGE", onUIError, "send ui error")
    setNote(nil)
    SendMail(to, subject, body, replyIndex)
    armSendTimeout(S.sending, SEND_TIMEOUT,
        "No answer from the mailbox. Check your Sent letters before sending again.")
    render()
end

ns.On("MAIL_SEND_SUCCESS", function()
    releaseGameFocus()
    ns.After(0, releaseGameFocus, "send focus")
    local s = S.sending
    if not s then return end
    finishSending()
    if S.built then clearForm(true) end
    setNote("Sent to " .. tostring(s.to) .. ".", "good")
    if s.reply then
        ns.OpenPage("inbox")
    end
    renderSoon()
end, "send success")

ns.On("MAIL_FAILED", function()
    local s = S.sending
    if not s then return end
    finishSending()
    call(ns.Ledger, "Retime", s.tag, 0)
    local err = (S.lastError and GetTime() - S.lastErrorAt <= 2) and S.lastError or nil
    setNote(err and ("Not sent: " .. err) or "The letter wasn't sent.", "warn")
    renderSoon()
end, "send failed")

-- Sending gold may ask for a confirm in the game's own window
-- (Blizzard_SecureTransferUI): wait for the player there.
if eventValid("SECURE_TRANSFER_CONFIRM_SEND_MAIL") then
    ns.On("SECURE_TRANSFER_CONFIRM_SEND_MAIL", function()
        local s = S.sending
        if not s then return end
        s.confirm = true
        s.confirmAt = GetTime()
        call(ns.Ledger, "Retime", s.tag, CONFIRM_CAP)
        -- Hard cap: a confirm hidden some other way must not block the
        -- mailbox until it closes.
        local token, at = s.token, s.confirmAt
        ns.After(CONFIRM_CAP, function()
            local cur = S.sending
            if not (cur and cur.token == token and cur.confirm and cur.confirmAt == at) then return end
            finishSending()
            call(ns.Ledger, "Retime", cur.tag, 0)
            setNote("No answer from the game's confirm. Check your Sent letters before sending again.", "warn")
            renderSoon()
        end, "send confirm cap")
        renderSoon()
    end, "send confirm")
end

-- The game's send confirms have no cancel handler, so Cancel fires no
-- event. The dialog's OnHide always calls SendMailFrame_EnableSendMailButton
-- (Blizzard_SecureTransferUI.lua:416-419, via ...Outbound.lua:8-10) on Accept
-- and Cancel alike: after it, wait a short while for MAIL_SEND_SUCCESS.
if type(_G.SendMailFrame_EnableSendMailButton) == "function" then
    ns.HookSecure(nil, "SendMailFrame_EnableSendMailButton", function()
        local s = S.sending
        if not (s and s.confirm) then return end
        s.confirm = false
        armSendTimeout(s, CONFIRM_CLOSED_WAIT, "Cancelled; nothing was sent.")
        renderSoon()
    end, "send confirm closed")
end
if eventValid("SECURE_TRANSFER_CANCEL") then
    ns.On("SECURE_TRANSFER_CANCEL", function()
        local s = S.sending
        if not (s and s.confirm) then return end
        finishSending()
        call(ns.Ledger, "Retime", s.tag, 0)
        setNote("Cancelled; nothing was sent.", "warn")
        renderSoon()
    end, "send confirm cancel")
end

ns.On("MAIL_SEND_INFO_UPDATE", function() renderSoon() end, "send info")
ns.On("ITEM_LOCK_CHANGED", function() renderSoon() end, "send locks")
ns.On("PLAYER_MONEY", function() renderSoon() end, "send money")
ns.On("MAIL_LOCK_SEND_ITEMS", function()
    setNote("Confirm the item in the game's dialog.", "warn")
    renderSoon()
end, "send lock")
ns.On("MAIL_UNLOCK_SEND_ITEMS", function()
    if S.note == "Confirm the item in the game's dialog." then setNote(nil) end
    renderSoon()
end, "send unlock")

ns.On("MAIL_CLOSED", function()
    if S.sending then
        local s = finishSending()
        call(ns.Ledger, "Retime", s.tag, 0)
    end
    S.reply = nil
    setNote(nil)
    renderSoon()
end, "send closed")

-- Reply: fills To and Subject (the Inbox page's Reply button).
function Send.Prefill(p)
    if type(p) ~= "table" then return end
    S.pendingPrefill = p
    if S.built then
        local ui = S.ui
        ui.to:SetText(p.to or "")
        ui.subject:SetText(p.subject or "")
        S.prevItemTitle = ""
        S.reply = p.reply
        S.pendingPrefill = nil
        setNote(nil)
        renderSoon()
    end
end

---------------------------------------------------------------------------
-- Build
---------------------------------------------------------------------------

local function buildMessage(card)
    local ui = S.ui
    local box = CreateFrame("Frame", nil, card)
    UI.Backdrop(box, "control")
    Theme.Register(box, function(self)
        UI.PaintBackdrop(self, "sunk", nil, ui.msg and ui.msg:HasFocus() and "highlight" or "border", nil)
    end)
    ui.msgBox = box
    local area = Mail.ScrollArea(box)
    area:SetPoint("TOPLEFT", box, "TOPLEFT", 8, -6)
    area:SetPoint("BOTTOMRIGHT", box, "BOTTOMRIGHT", -2, 6)
    ui.msgArea = area
    local e = CreateFrame("EditBox", nil, area.child)
    e:SetMultiLine(true)
    e:SetAutoFocus(false)
    e:SetMaxLetters(500)
    e:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, 0)
    e:SetWidth(200)
    e:SetHeight(20)
    Theme.Register(e, function(self)
        Theme.ApplyFont(self, "body")
        Theme.TextColor(self, "text")
    end)
    ui.msg = e
    ui.msgHint = UI.Text(area.child, "body", "textDim", { text = "Message (optional)" })
    ui.msgHint:SetPoint("TOPLEFT", area.child, "TOPLEFT", 0, 0)

    local function fit()
        local view = area.esScroll:GetHeight() or 0
        area:SetContentHeight(math.max(e:GetHeight() or 0, view))
    end
    area.esOnResize = function()
        e:SetWidth(area:ContentWidth())
        fit()
    end
    UI.Script(e, "OnTextChanged", function(self)
        ui.msgHint:SetShown((self:GetText() or "") == "" and not self:HasFocus())
        fit()
    end, "send message change")
    UI.Script(e, "OnCursorChanged", function(_, _, y, _, h)
        fit()
        local view = area.esScroll:GetHeight() or 0
        local top = -(tonumber(y) or 0)
        local bottom = top + (tonumber(h) or 0)
        if top < area.esOffset then
            area:SetOffset(top)
        elseif bottom > area.esOffset + view then
            area:SetOffset(bottom - view)
        end
    end, "send message cursor")
    UI.Script(e, "OnEscapePressed", function(self) self:ClearFocus() end, "send message escape")
    UI.Script(e, "OnEditFocusGained", function()
        ui.msgHint:Hide()
        UI.PaintBackdrop(box, "sunk", nil, "highlight", nil)
    end, "send message focus")
    UI.Script(e, "OnEditFocusLost", function(self)
        ui.msgHint:SetShown((self:GetText() or "") == "")
        UI.PaintBackdrop(box, "sunk", nil, "border", nil)
    end, "send message blur")
    -- A click anywhere in the box: focus, and drop what is on the cursor.
    area:EnableMouse(true)
    UI.Script(area, "OnMouseUp", function()
        if not dropCursor() then e:SetFocus() end
    end, "send message click")
    UI.Script(area, "OnReceiveDrag", function() dropCursor() end, "send message drop")
end

local function buildAttach(card)
    local ui = S.ui
    ui.attachLabel = UI.Label(card, "Attachments")
    ui.slots = {}
    for i = 1, MAX_SEND do
        local b = CreateFrame("Button", nil, card)
        b:SetSize(SLOT, SLOT)
        b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        b:RegisterForDrag("LeftButton")
        b.esIndex = i
        b.esIconF = UI.ItemIcon(b, SLOT)
        b.esIconF:SetAllPoints()
        b.esIconF:EnableMouse(false)
        b.esCount = UI.Text(b, "small", "text", { justify = "RIGHT" })
        b.esCount:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -3, 3)
        b.esCount:SetShadowOffset(1, -1)
        UI.Script(b, "OnClick", slotClick, "send slot click")
        UI.Script(b, "OnDragStart", function(self)
            if self.esAttach and Mail.IsOpen() and type(ClickSendMailItemButton) == "function" then
                ClickSendMailItemButton(self.esIndex)
                renderSoon()
            end
        end, "send slot drag")
        UI.Script(b, "OnReceiveDrag", function(self) slotClick(self, "LeftButton") end, "send slot drop")
        UI.Script(b, "OnEnter", slotEnter, "send slot enter")
        UI.Script(b, "OnLeave", function(self)
            if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
        end, "send slot leave")
        ui.slots[i] = b
    end
    ui.slotHint = UI.Text(card, "small", "textDim", { wrap = true, justifyV = "TOP",
        text = "Click a bag item below, or right-click one in your bags. Right-click a slot to take it back." })
    ui.bagLabel = UI.Label(card, "Your bags")
    ui.search = UI.Input(card, { search = true, placeholder = "Search bags", onChange = function(text)
        S.search = text or ""
        renderSoon()
    end })
    ui.bags = UI.ScrollList(card, {
        rowHeight = T().rowHeight,
        createRow = function(row)
            row.esIconF = UI.ItemIcon(row, 22)
            row.esIconF:SetPoint("LEFT", row, "LEFT", 8, 0)
            row.esName = UI.Text(row, "body", "text")
            row.esName:SetPoint("LEFT", row.esIconF, "RIGHT", 8, 0)
            row.esCount = UI.Text(row, "small", "textDim", { justify = "RIGHT" })
            row.esCount:SetPoint("RIGHT", row, "RIGHT", -10, 0)
        end,
        updateRow = function(row, e)
            row.esIconF:SetItem(e.icon, e.quality)
            row.esCount:SetText((e.count and e.count > 1) and ("x" .. e.count) or "")
            row.esName:SetText(e.name)
            local color = e.quality and C_Item and C_Item.GetItemQualityColor and { C_Item.GetItemQualityColor(e.quality) }
            if color and color[1] then
                row.esName:SetTextColor(color[1], color[2], color[3])
            else
                UI.SetTextStyle(row.esName, nil, "text")
            end
            local w = row:GetWidth() or 200
            row.esName:SetWidth(math.max(30, w - 8 - 22 - 8 - 10 - math.ceil(row.esCount:GetUnboundedStringWidth() or 0) - 8))
        end,
        onClick = function(e) attachFromBag(e) end,
        onEnter = function(e, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            if not pcall(GameTooltip.SetBagItem, GameTooltip, e.bag, e.slot) then
                GameTooltip:SetText(e.name, Theme.Color("text"))
            end
            local r, g, b = Theme.Color("textDim")
            GameTooltip:AddLine("Click to attach it.", r, g, b)
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
        emptyTitle = "Nothing to attach",
        emptyText = "Items you can mail show here.",
    })
end

local function build(pf)
    local ui = S.ui
    ui.page = pf
    ui.formCard = UI.Panel(pf, { bg = "panel", border = "line" })
    ui.attachCard = UI.Panel(pf, { bg = "panel", border = "line" })
    local card = ui.formCard

    ui.toLabel = UI.Label(card, "To")
    ui.to = UI.Input(card, { maxLetters = 77, placeholder = "Character name",
        onChange = function(_, userInput)
            if userInput then
                ns.Debounce("send suggest", 0.15, showSuggestions, "send suggestions")
                setNote(nil)
            end
            renderSoon()
        end,
        onEnter = function()
            if UI.IsPopoverOpenFor(ui.to) then UI.ClosePopover() end
            ui.subject:SetFocus()
        end })
    -- The suggestion list goes when the To box lets go of the keyboard.
    ns.HookScript(ui.to, "OnEditFocusLost", function(self)
        if UI.IsPopoverOpenFor(self) then UI.ClosePopover() end
    end, "send to focus lost")
    UI.Script(ui.to, "OnTabPressed", function(self)
        local items = suggestions(self:GetText())
        if items[1] then self:SetText(items[1].value) end
        if UI.IsPopoverOpenFor(self) then UI.ClosePopover() end
        ui.subject:SetFocus()
    end, "send to tab")
    ui.subjectLabel = UI.Label(card, "Subject")
    ui.subject = UI.Input(card, { maxLetters = 64, placeholder = "Subject (an item's name when left empty)",
        onChange = function(_, userInput) if userInput then renderSoon() end end,
        onEnter = function() ui.msg:SetFocus() end })
    UI.Script(ui.subject, "OnTabPressed", function() ui.msg:SetFocus() end, "send subject tab")
    ui.msgLabel = UI.Label(card, "Message")
    buildMessage(card)

    ui.mode = UI.Segmented(card, {}, function(value)
        S.mode = value
        renderSoon()
    end, { value = "gold" })
    ui.money = UI.MoneyInput(card, { onChange = function() renderSoon() end })
    -- Gold on the cursor (from the bags' money) drops into the amount.
    for _, box in ipairs({ ui.money.esGold, ui.money.esSilver, ui.money.esCopper }) do
        box:HookScript("OnMouseDown", ns.Guard(function() dropCursor() end, "send money drop"))
    end
    ui.postage = UI.Text(card, "small", "textDim")
    ui.status = UI.Text(card, "small", "text2", { wrap = true, justifyV = "TOP" })
    ui.sendBtn = UI.Button(card, "Send", onSendClick, { kind = "primary", tooltip = "Send",
        tooltipBody = "Sends the letter, its gold or cash on delivery, and its attachments. Postage is shown beside it." })
    ui.clearBtn = UI.Button(card, "Clear", function()
        if S.sending then return end
        -- Attachments go back to the bags, one per slot (in this click).
        if Mail.IsOpen() and type(ClickSendMailItemButton) == "function" then
            for _, a in ipairs(attachments()) do ClickSendMailItemButton(a.i, true) end
        end
        clearForm(false)
        setNote(nil)
        renderSoon()
    end, { kind = "ghost", tooltip = "Clear", tooltipBody = "Empties the letter and puts its attachments back in your bags." })

    buildAttach(ui.attachCard)

    ui.away = UI.Empty(pf, "Visit a mailbox to send mail.",
        "Letters, gold and items go out from any mailbox. Coffers shows the Send page there.")

    UI.Script(pf, "OnSizeChanged", function() layout() end, "send size")
    S.built = true
    if S.pendingPrefill then Send.Prefill(S.pendingPrefill) end
end

---------------------------------------------------------------------------
-- Page, signals, probe
---------------------------------------------------------------------------

if ns.Window and ns.Window.RegisterPage then
    Send.page = ns.Window.RegisterPage("send", {
        title = "Send",
        navGroup = "mail",
        order = 20,
        build = build,
        onShow = function()
            S.shown = true
            releaseGameFocus()
            -- Right-clicking a bag item attaches it while this page shows (T45).
            call(Mail.Takeover, "SetSendShowing", true)
            render()
        end,
        onHide = function()
            S.shown = false
            call(Mail.Takeover, "SetSendShowing", false)
            UI.ClosePopover()
            if S.built then
                S.ui.to:ClearFocus()
                S.ui.subject:ClearFocus()
                S.ui.msg:ClearFocus()
            end
        end,
    })
end

ns.Listen("MailChanged", function() renderSoon() end, "send mail changed")
ns.Listen("InventoryChanged", function() renderSoon() end, "send inventory")
ns.Listen("ThemeChanged", function()
    if not S.built then return end
    local list = S.ui.bags
    local h = T().rowHeight
    if list.esRowHeight ~= h then
        list.esRowHeight = h
        for _, row in ipairs(list.esRows) do row:SetHeight(h) end
        list:SetItems(list:GetItems())
    end
    S.ui.modeCount = nil
    if S.shown then render() end
end, "send theme")

ns.Probe.Register("mailsend", function(add)
    add("page built: %s, shown: %s, mode: %s, sending: %s%s", tostring(S.built), tostring(S.shown), S.mode,
        tostring(S.sending ~= nil), S.sending and (S.sending.confirm and " (confirm)" or "") or "")
    add("attachments: %d, postage: %s, COD allowed: %s", #attachments(), money(postage(), { style = "plain" }),
        tostring(codEnabled()))
    add("SendMail %s, ClickSendMailItemButton %s, HasSendMailItem %s, GetSendMailItem %s, GetSendMailPrice %s",
        type(SendMail), type(ClickSendMailItemButton), type(HasSendMailItem), type(GetSendMailItem),
        type(GetSendMailPrice))
    add("GetAutoCompleteResults %s, SetSendMailItem tooltip %s, confirm event valid: %s (T45, T46)",
        type(C_AutoComplete and C_AutoComplete.GetAutoCompleteResults),
        type(GameTooltip and GameTooltip.SetSendMailItem), tostring(eventValid("SECURE_TRANSFER_CONFIRM_SEND_MAIL")))
    if S.note then add("note: %s", S.note) end
end)
