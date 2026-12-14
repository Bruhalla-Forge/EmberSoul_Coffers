-- EmberSoul Coffers: the mailbox helper (GPL-3.0, see Core.lua).
--
-- A small panel of our own beside the game's mail window (anchored to
-- MailFrame, never parented into it or changing it). It shows the gold
-- waiting, the letters by kind (auction sales, bought, expired, from
-- players, other, COD and GM letters skipped), progress for this visit, and
-- two buttons:
--   * Collect next: the next letter's gold, else its next item;
--   * Gold next: gold only.
-- Each press (or a press of its key binding) makes exactly one take
-- (TakeInboxMoney or TakeInboxItem, treated as restricted). Nothing here
-- loops or takes from a timer or an event (plan decision 8). The buttons
-- wait for the inbox to load after MAIL_SHOW and for each take to finish
-- (MAIL_INBOX_UPDATE / MAIL_SUCCESS / MAIL_FAILED, T27).
--
-- Skipped: COD letters, GM letters, any letter or item that failed this
-- visit, and items while your bags are full (gold is still taken).
--
-- Before every gold take the Ledger is told what is coming (Ledger.Expect):
-- auction sales (from the invoice), mail from players, outbid refunds, or
-- other mail. Seller invoices also measure the real auction house cut
-- (settings.ahCutPct, settings.ahCutMeasured; T28).
--
-- Saved: chars[me].mailWaiting = { copper, count, at } (contract 5.1),
-- settings.ahCutPct / ahCutMeasured (Data.Set) and settings.mail.panel
-- (the settings card).
--
-- Signals: fires MailChanged (open) on MAIL_SHOW, MAIL_CLOSED, inbox
-- updates (debounced) and after each take.
--
-- API (contract 3.2): Mail.Open, IsOpen, Waiting, TotalWaiting,
-- CollectNextClick, GoldNextClick, NextState, BuildSettingsCard.

local ADDON, ns = ...
local UI, Theme, Data = ns.UI, ns.Theme, ns.Data

ns.Mail = ns.Mail or {}
local Mail = ns.Mail

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local W = 270                -- panel width
local PAD = 14
local EDGE_H, HEAD_H = 2, 40
local ROW_H = 20
local BTN_H = 30
local GAP = 10
local PENDING_LIMIT = 4      -- seconds before a take with no answer frees the buttons (T27)
local MAX_ATTACH = 16        -- fallback for ATTACHMENTS_MAX_RECEIVE (MailFrame.lua:7)
local MIDDOT = " \194\183 "

-- Letter groups, in the panel's order. tip: the row's tooltip.
local GROUPS = {
    { key = "sale", label = "AH sales", tip = "Gold from auctions that sold, after the auction house cut." },
    { key = "bought", label = "Bought", tip = "Items you won or bought at the auction house." },
    { key = "expired", label = "Expired", tip = "Auctions that did not sell. Take them, then repost them from My auctions." },
    { key = "player", label = "From players", tip = "Letters other players sent you." },
    { key = "other", label = "Other mail", tip = "Outbid refunds and other letters." },
    { key = "skipped", label = "COD and GM (skipped)", tip = "Open these yourself in the mail window: COD letters ask you to pay, and GM letters must be read." },
}

---------------------------------------------------------------------------
-- State (this visit)
---------------------------------------------------------------------------

local S = {
    open = false,         -- the mailbox is open
    ready = false,        -- the inbox has loaded since MAIL_SHOW
    pending = nil,        -- the take in flight: { kind, sig, itemID, tag, at, money }
    confirm = false,      -- the game asks to confirm a take from a stranger (T37)
    failedItems = {},     -- itemID -> true
    failedLetters = {},   -- letter signature -> true
    done = 0,             -- takes that went through this visit
    hidden = false,       -- the player closed the panel this visit
    note = nil,           -- a short line about the last press
    noteKind = nil,       -- "warn" | nil
    summary = nil,        -- the last inbox read (see readInbox)
    ahSenders = {},       -- senders seen on AH invoices this session
    lastTake = nil,       -- probe: { kind, money, item, result, at }
    lastInvoice = nil,    -- probe: { type, bid, deposit, consignment, count, pct }
    tagN = 0,             -- Expect tags
}

local panel               -- the helper panel once built
local pendingTimer        -- frees the buttons if a take never answers

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function num(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return tonumber(v)
end

local function str(v)
    if v == nil or ns.IsSecret(v) or type(v) ~= "string" or v == "" then return nil end
    return v
end

local function flag(v)
    if v == nil or ns.IsSecret(v) then return false end
    return v and true or false
end

local function money(c, opts)
    return UI.FormatMoney(c, opts or { goldOnly = true })
end

local function myKey() return Data.CharKey() end

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function maxAttach()
    return tonumber(ATTACHMENTS_MAX_RECEIVE) or MAX_ATTACH
end

local function commandPending()
    if C_Mail and C_Mail.IsCommandPending then
        return flag(C_Mail.IsCommandPending())
    end
    return false
end

local function freeBagSlots()
    if C_Container and C_Container.CalculateTotalNumberOfFreeBagSlots then
        return num(C_Container.CalculateTotalNumberOfFreeBagSlots()) or 0
    end
    return 1
end

-- Lua pattern from one of the game's "...: %s" subject strings, or nil.
-- UNVERIFIED (T28): AUCTION_*_MAIL_SUBJECT globals are not in the UI source.
local function subjectPattern(fmt)
    if type(fmt) ~= "string" or not fmt:find("%%s") then return nil end
    local p = fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?%%])", "%%%1")
    p = p:gsub("%%%%s", "(.+)")
    return "^" .. p .. "$"
end

local SUBJECTS   -- built on first use: { { pattern, kind }, ... }
local function subjects()
    if SUBJECTS then return SUBJECTS end
    SUBJECTS = {}
    local list = {
        { _G.AUCTION_SOLD_MAIL_SUBJECT, "sale" },
        { _G.AUCTION_WON_MAIL_SUBJECT, "bought" },
        { _G.AUCTION_EXPIRED_MAIL_SUBJECT, "expired" },
        { _G.AUCTION_REMOVED_MAIL_SUBJECT, "expired" },
        { _G.AUCTION_OUTBID_MAIL_SUBJECT, "refund" },
    }
    for _, e in ipairs(list) do
        local p = subjectPattern(e[1])
        if p then SUBJECTS[#SUBJECTS + 1] = { p, e[2] } end
    end
    return SUBJECTS
end

local function subjectKind(subject)
    if not subject then return nil, nil end
    for _, e in ipairs(subjects()) do
        local item = subject:match(e[1])
        if item then return e[2], item end
    end
    return nil, nil
end

---------------------------------------------------------------------------
-- Reading the inbox (legacy calls, type-checked per return, T31)
---------------------------------------------------------------------------

local function numLetters()
    if type(GetInboxNumItems) ~= "function" then return 0, 0 end
    local ok, shown, total = pcall(GetInboxNumItems)
    if not ok then return 0, 0 end
    shown = math.floor(num(shown) or 0)
    total = math.floor(num(total) or shown)
    return shown, math.max(shown, total)
end

-- One letter's header -> table or nil.
local function header(i)
    if type(GetInboxHeaderInfo) ~= "function" then return nil end
    local ok, _, _, sender, subject, cash, cod, daysLeft, itemCount, wasRead, wasReturned, _, canReply, isGM =
        pcall(GetInboxHeaderInfo, i)
    if not ok then return nil end
    local h = {
        index = i,
        sender = str(sender),
        subject = str(subject),
        money = math.floor(num(cash) or 0),
        cod = math.floor(num(cod) or 0),
        items = math.floor(num(itemCount) or 0),
        canReply = flag(canReply),
        isGM = flag(isGM),
        wasRead = flag(wasRead),
        returned = flag(wasReturned),
        days = num(daysLeft),
    }
    h.sig = tostring(h.sender) .. "|" .. tostring(h.subject)
    return h
end

-- Invoice of letter i: { type, item, bid, deposit, consignment, count } or nil.
-- UNVERIFIED (T28): whether the invoice can be read before GetInboxText.
local function invoice(i)
    if type(GetInboxInvoiceInfo) ~= "function" then return nil end
    local ok, kind, itemName, _, bid, _, deposit, consignment, _, _, _, count = pcall(GetInboxInvoiceInfo, i)
    if not ok then return nil end
    kind = str(kind)
    if not kind then return nil end
    return {
        type = kind,
        item = str(itemName),
        bid = num(bid),
        deposit = num(deposit),
        consignment = num(consignment),
        count = num(count),
    }
end

-- Keeps a seller invoice for the probe only (no settings written).
local function noteInvoice(inv)
    if not inv or inv.type ~= "seller" then return nil end
    local rec = { type = inv.type, bid = inv.bid, deposit = inv.deposit, consignment = inv.consignment, count = inv.count }
    S.lastInvoice = rec
    return rec
end

-- Measures the auction house cut from a seller invoice (T28). Only at take
-- time, and only when the sale is big enough for a whole-percent reading.
local function measureCut(inv)
    local rec = noteInvoice(inv)
    if not rec then return end
    local bid, cut = rec.bid, rec.consignment
    if not bid or not cut or bid < 2000 or cut <= 0 or cut >= bid then return end
    local exact = cut * 100 / bid
    rec.exact = exact
    local pct = math.floor(exact + 0.5)
    if math.abs(exact - pct) > 0.15 or pct < 1 or pct > 50 then return end
    rec.pct = pct
    if Data.readOnly then return end
    if tonumber(Data.Get("ahCutPct")) ~= pct then Data.Set("ahCutPct", pct) end
    if Data.Get("ahCutMeasured") ~= true then Data.Set("ahCutMeasured", true) end
end

-- The kind of a letter: "gm", "cod", "sale", "bought", "expired",
-- "refund", "player" or "other". Also the invoice when there is one.
local function letterKind(h)
    if h.isGM then return "gm" end
    if h.cod > 0 then return "cod" end
    local inv = invoice(h.index)
    if inv then
        if h.sender then S.ahSenders[h.sender] = true end
        if inv.type == "seller" then
            noteInvoice(inv)
            return "sale", inv
        end
        if inv.type == "buyer" then return "bought", inv end
    end
    local kind = subjectKind(h.subject)
    if kind then
        if h.sender then S.ahSenders[h.sender] = true end
        return kind, inv
    end
    if h.canReply then return "player", inv end
    if h.sender and S.ahSenders[h.sender] then
        return (h.money > 0) and "refund" or "other", inv
    end
    return "other", inv
end

local function groupOf(kind)
    if kind == "gm" or kind == "cod" then return "skipped" end
    if kind == "refund" then return "other" end
    return kind
end

-- The first attachment of letter i we can take: j, itemID, name, count, isCurrency.
local function nextAttachment(i)
    if type(HasInboxItem) ~= "function" or type(GetInboxItem) ~= "function" then return nil end
    for j = 1, maxAttach() do
        local okHas, has = pcall(HasInboxItem, i, j)
        if okHas and flag(has) then
            local ok, name, itemID, _, count, _, _, isCurrency = pcall(GetInboxItem, i, j)
            if ok then
                itemID = num(itemID)
                isCurrency = flag(isCurrency)
                if isCurrency or not (itemID and S.failedItems[itemID]) then
                    return j, itemID, str(name), num(count), isCurrency
                end
            end
        end
    end
    return nil
end

-- Reads every shown letter. -> summary
-- { shown, total, money, items, takes, groups = { [key] = { n, money } } }
local function readInbox()
    local shown, total = numLetters()
    local sum = { shown = shown, total = total, money = 0, items = 0, takes = 0, groups = {} }
    for _, g in ipairs(GROUPS) do sum.groups[g.key] = { n = 0, money = 0 } end
    for i = 1, shown do
        local h = header(i)
        if h then
            sum.money = sum.money + h.money
            local kind = letterKind(h)
            local g = sum.groups[groupOf(kind)]
            if kind == "gm" or kind == "cod" then
                g.n = g.n + 1
                g.money = g.money + h.money
            elseif h.money > 0 or h.items > 0 then
                g.n = g.n + 1
                g.money = g.money + h.money
                sum.items = sum.items + h.items
                if not S.failedLetters[h.sig] then
                    sum.takes = sum.takes + (h.money > 0 and 1 or 0) + h.items
                end
            end
        end
    end
    S.summary = sum
    return sum
end

-- The next thing a press would take, or nil.
-- goldOnly: money only. -> { h, kind, inv, take = "money" | "item", j, itemID, name, count, isCurrency }
local function nextTarget(goldOnly)
    local shown = numLetters()
    for i = 1, shown do
        local h = header(i)
        if h and not h.isGM and h.cod <= 0 and not S.failedLetters[h.sig] then
            if h.money > 0 then
                local kind, inv = letterKind(h)
                return { h = h, kind = kind, inv = inv, take = "money" }
            end
            if not goldOnly and h.items > 0 then
                local j, itemID, name, count, isCurrency = nextAttachment(i)
                if j then
                    local kind, inv = letterKind(h)
                    return { h = h, kind = kind, inv = inv, take = "item", j = j, itemID = itemID,
                             name = name, count = count, isCurrency = isCurrency }
                end
            end
        end
    end
    return nil
end

local KIND_TEXT = {
    sale = "auction sale", bought = "auction buy", expired = "expired auction",
    refund = "outbid refund", player = "letter", other = "letter",
}

-- "12g from an auction sale", "Linen Cloth x20 from an expired auction".
local function describe(t)
    if not t then return nil end
    local what = KIND_TEXT[t.kind] or "letter"
    if t.kind == "player" and t.h.sender then what = "letter from " .. t.h.sender end
    what = (what:match("^[aeiou]") and "an " or "a ") .. what
    if t.take == "money" then
        return money(t.h.money, { style = "letters" }) .. " from " .. what
    end
    local name = t.name or "an item"
    if t.count and t.count > 1 then name = name .. " x" .. t.count end
    return name .. " from " .. what
end

---------------------------------------------------------------------------
-- Waiting gold (saved per character)
---------------------------------------------------------------------------

local function saveWaiting()
    local sum = S.summary
    if not sum or not Data.CanWrite() then return end
    local c = Data.Char(true)
    if not c then return end
    c.mailWaiting = { copper = sum.money, count = sum.total, at = time() }
end

function Mail.Waiting(charKey)
    local key = charKey or myKey()
    if key and key == myKey() and S.open and S.ready and S.summary then
        return S.summary.money, S.summary.total, time()
    end
    local d = Data.db
    local c = d and key and d.chars[key]
    local w = type(c) == "table" and c.mailWaiting
    if type(w) ~= "table" then return nil end
    return math.floor(tonumber(w.copper) or 0), math.floor(tonumber(w.count) or 0), tonumber(w.at)
end

function Mail.TotalWaiting()
    local copper, count, newest = 0, 0, nil
    local keys = {}
    if type(Data.CharsOnMarket) == "function" then
        for _, e in ipairs(Data.CharsOnMarket() or {}) do
            if type(e) == "table" and e.charKey then keys[#keys + 1] = e.charKey end
        end
    else
        local d, market = Data.db, Data.MarketKey()
        if d then
            for k, c in pairs(d.chars) do
                if type(c) == "table" and (c.market == nil or c.market == market) then keys[#keys + 1] = k end
            end
        end
        local me = myKey()
        if me then
            local seen = false
            for _, k in ipairs(keys) do if k == me then seen = true end end
            if not seen then keys[#keys + 1] = me end
        end
    end
    for _, k in ipairs(keys) do
        local c, n, at = Mail.Waiting(k)
        if c then
            copper = copper + c
            count = count + (n or 0)
            if at and (not newest or at > newest) then newest = at end
        end
    end
    return copper, count, newest
end

function Mail.IsOpen()
    return S.open
end

---------------------------------------------------------------------------
-- State for the panel and the probe
---------------------------------------------------------------------------

local function canPress()
    return S.open and S.ready and not S.pending and not S.confirm and not commandPending()
end

function Mail.NextState()
    local sum = S.summary or { shown = 0, total = 0, money = 0, items = 0 }
    local st = { letters = sum.total or 0, money = sum.money or 0, items = sum.items or 0, canPress = false }
    if not S.open then
        st.nextText = "Visit a mailbox to collect."
        return st
    end
    if not S.ready then
        st.nextText = "Reading your mail..."
        return st
    end
    if S.confirm then
        st.nextText = "Confirm in the game's window."
        return st
    end
    if S.pending then
        st.nextText = "Taking..."
        return st
    end
    local bagsFull = freeBagSlots() <= 0
    local t = nextTarget(bagsFull)
    if t then
        st.nextText = "Next: " .. describe(t) .. "."
        st.canPress = canPress()
        st.target = t
    elseif bagsFull and nextTarget(false) then
        st.nextText = "Your bags are full. Make room to take the items."
    else
        st.nextText = "Nothing left to collect."
        if (sum.total or 0) > (sum.shown or 0) then
            st.nextText = "More letters will show once you close and open the mailbox."
        end
    end
    st.goldTarget = nextTarget(true)
    return st
end

---------------------------------------------------------------------------
-- Taking (one call per press)
---------------------------------------------------------------------------

local refresh   -- set below (the panel)

local function clearPending()
    if S.pending then
        -- Kept a moment: MAIL_FAILED may come after the inbox update.
        S.lastSent, S.lastSentAt = S.pending, GetTime()
    end
    S.pending = nil
    if pendingTimer then
        pendingTimer:Cancel()
        pendingTimer = nil
    end
end

local function startPending(p)
    S.pending = p
    if pendingTimer then pendingTimer:Cancel() end
    pendingTimer = ns.NewTimer(PENDING_LIMIT, function()
        pendingTimer = nil
        if S.pending == p and not S.confirm then
            S.pending = nil
            if S.lastTake then S.lastTake.result = "no answer" end
            refresh()
        end
    end, "mail pending")
end

-- Where a money take goes in the ledger, from the letter and its invoice.
local function ledgerFor(t)
    local h, kind, inv = t.h, t.kind, t.inv
    -- At take time the text is read first, then the invoice (T28): we take
    -- this letter anyway, so marking it read does not matter.
    if type(GetInboxText) == "function" then
        local ok, _, _, _, _, isInvoice = pcall(GetInboxText, h.index)
        if ok and flag(isInvoice) then
            local fresh = invoice(h.index)
            if fresh then
                inv = fresh
                if fresh.type == "seller" then
                    kind = "sale"
                    measureCut(fresh)
                end
            end
        end
    end
    if kind == "sale" then
        local name = inv and inv.item or select(2, subjectKind(h.subject))
        local itemID
        if name then
            -- Our own auctions first (their names), else the game's cache.
            local c = Data.Char(false)
            local list = type(c) == "table" and type(c.auctions) == "table" and c.auctions.list
            if type(list) == "table" and C_Item and C_Item.GetItemNameByID then
                for _, r in ipairs(list) do
                    if type(r) == "table" and r.itemID and C_Item.GetItemNameByID(r.itemID) == name then
                        itemID = r.itemID
                        break
                    end
                end
            end
            if not itemID and C_Item and C_Item.GetItemInfoInstant then
                itemID = num((C_Item.GetItemInfoInstant(name)))
            end
        end
        return "ahSale", { detail = name, itemID = itemID, qty = inv and inv.count or 1 }
    end
    if kind == "player" then return "mailPlayer", { detail = h.sender } end
    if kind == "refund" then return "ahRefund", { detail = select(2, subjectKind(h.subject)) or h.subject } end
    return "mailOther", { detail = h.sender or h.subject }
end

local function setNote(text, kind)
    S.note, S.noteKind = text, kind
end

local function take(goldOnly)
    if ns.dead then return ns.DeadNotice() end
    if not S.open then
        return ns.Print("open a mailbox first.")
    end
    if not S.ready then
        setNote("Your mail is still loading. Press again in a moment.")
        return refresh()
    end
    if S.pending or commandPending() then
        setNote("Wait a moment: the last letter is still being taken.")
        return refresh()
    end
    if S.confirm then
        setNote("Confirm in the game's window first.", "warn")
        return refresh()
    end
    setNote(nil)
    local bagsFull = freeBagSlots() <= 0
    local t = nextTarget(goldOnly or bagsFull)
    if not t then
        if not goldOnly and bagsFull and nextTarget(false) then
            ns.Print("your bags are full. Make room, then press Collect next again.")
            setNote("Your bags are full.", "warn")
        elseif goldOnly then
            setNote("No gold left in your mail.")
        else
            setNote("Nothing left to collect.")
        end
        return refresh()
    end
    if bagsFull and not goldOnly then setNote("Your bags are full: taking gold only.", "warn") end
    local h = t.h
    if t.take == "money" then
        if type(TakeInboxMoney) ~= "function" then return ns.Print("the game's mail calls are missing.") end
        local src, info = ledgerFor(t)
        S.tagN = S.tagN + 1
        local tag = "mail" .. S.tagN
        info.copper, info.ttl, info.tag = h.money, 5, tag
        call(ns.Ledger, "Expect", src, info)
        startPending({ kind = "money", sig = h.sig, tag = tag, at = GetTime(), money = h.money })
        S.lastTake = { kind = "money", money = h.money, source = src, result = "sent", at = GetTime() }
        S.ownTake = true          -- our own take: the post-hook below skips it
        TakeInboxMoney(h.index)   -- restricted: the one take of this press
        S.ownTake = false
    else
        if type(TakeInboxItem) ~= "function" then return ns.Print("the game's mail calls are missing.") end
        startPending({ kind = "item", sig = h.sig, itemID = t.itemID, at = GetTime() })
        S.lastTake = { kind = "item", item = t.name or tostring(t.itemID), result = "sent", at = GetTime() }
        TakeInboxItem(h.index, t.j)   -- restricted: the one take of this press
    end
    refresh()
end

function Mail.CollectNextClick() take(false) end
function Mail.GoldNextClick() take(true) end

---------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------

local function T() return Theme.tokens end

local function layout(f)
    -- Wide enough for both button labels at any font size.
    local need = math.max(f.esCollect:esMeasure(), f.esGold:esMeasure())
    local width = math.max(W, PAD * 2 + need * 2 + 8)
    if math.abs(f:GetWidth() - width) > 0.5 then f:SetWidth(width) end
    local inner = width - PAD * 2
    local y = EDGE_H + HEAD_H + 12
    local function place(region, h, gapAfter)
        region:ClearAllPoints()
        region:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -y)
        if region.SetWidth and not region.esKeepWidth then region:SetWidth(inner) end
        y = y + h + (gapAfter or 0)
    end
    place(f.esWaitLabel, math.ceil(f.esWaitLabel:GetStringHeight() or 10), 4)
    place(f.esWaiting, math.ceil(f.esWaiting:GetStringHeight() or 20), 2)
    place(f.esCounts, math.ceil(f.esCounts:GetStringHeight() or 12), GAP + 4)
    place(f.esGroupsLabel, math.ceil(f.esGroupsLabel:GetStringHeight() or 10), 4)
    local any = false
    for _, g in ipairs(GROUPS) do
        local row = f.esRows[g.key]
        if row:IsShown() then
            place(row, ROW_H, 0)
            any = true
        end
    end
    if not any then
        f.esNone:Show()
        place(f.esNone, math.ceil(f.esNone:GetStringHeight() or 12), 0)
    else
        f.esNone:Hide()
    end
    y = y + GAP
    if f.esProgress:IsShown() then place(f.esProgress, 16, GAP) end
    local th = UI.FitTextHeight(f.esStatus, inner)
    place(f.esStatus, math.max(th, 12), GAP + 2)
    local bw = math.floor((inner - 8) / 2)
    f.esCollect:ClearAllPoints()
    f.esCollect:SetPoint("TOPLEFT", f, "TOPLEFT", PAD, -y)
    f.esCollect:SetSize(bw, BTN_H)
    f.esGold:ClearAllPoints()
    f.esGold:SetPoint("TOPLEFT", f.esCollect, "TOPRIGHT", 8, 0)
    f.esGold:SetSize(inner - bw - 8, BTN_H)
    y = y + BTN_H + PAD
    f:SetHeight(math.floor(y + 0.5))
end

local function anchorPanel(f)
    f:ClearAllPoints()
    local mf = _G.MailFrame
    if type(mf) == "table" and type(mf.GetObjectType) == "function" then
        f:SetPoint("TOPLEFT", mf, "TOPRIGHT", 6, 0)
        local ok, strata = pcall(mf.GetFrameStrata, mf)
        if ok and type(strata) == "string" then f:SetFrameStrata(strata) end
    else
        f:SetPoint("LEFT", UIParent, "LEFT", 400, 60)
    end
end

local function paintPanel(f, t)
    local scale = math.max(0.5, math.min(2, tonumber(t.scale) or 1))
    if math.abs(f:GetScale() - scale) > 0.001 then f:SetScale(scale) end
    UI.PaintBackdrop(f, "bg", t.bgAlpha, "border", nil)
    if type(Theme.PaintEdge) == "function" then
        Theme.PaintEdge(f.esEdge)
    else
        Theme.Gradient(f.esEdge, "RIGHT", t.accentA, t.accentB)
    end
    Theme.SetEmblem(f.esEmblem)
    local r = UI.GetRadius(f)
    local inset = 0
    if r > 0 then inset = r - math.floor(math.sqrt(r - 1)) end
    f.esEdge:ClearAllPoints()
    f.esEdge:SetPoint("TOPLEFT", f, "TOPLEFT", inset, 0)
    f.esEdge:SetPoint("TOPRIGHT", f, "TOPRIGHT", -inset, 0)
    layout(f)
end

local KEY_TIP = "One letter per press. You can bind a key in the game's Key Bindings, under EmberSoul Coffers."

local function build()
    if panel then return panel end
    local f = CreateFrame("Frame", nil, UIParent)
    f:Hide()
    f:SetWidth(W)
    f:SetHeight(300)
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    UI.Backdrop(f, "window")
    panel = f
    -- Fail-safe: the panel goes away with the rest of us.
    ns.AddUndo("hide mailbox helper", function()
        f:Hide()
        if ns.Window and ns.Window.SetStatus then pcall(ns.Window.SetStatus, "mail", nil) end
    end)

    f.esEdge = f:CreateTexture(nil, "ARTWORK")
    f.esEdge:SetHeight(EDGE_H)

    local head = CreateFrame("Frame", nil, f)
    head:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -EDGE_H)
    head:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -EDGE_H)
    head:SetHeight(HEAD_H)
    local rule = UI.Divider(head, false, "line")
    rule:SetPoint("BOTTOMLEFT")
    rule:SetPoint("BOTTOMRIGHT")
    f.esEmblem = head:CreateTexture(nil, "ARTWORK")
    f.esEmblem:SetSize(20, 20)
    f.esEmblem:SetPoint("LEFT", head, "LEFT", PAD - 1, 0)
    local close = UI.IconButton(head, "close", "Hide the helper", function()
        S.hidden = true
        f:Hide()
    end, { glyph = true, size = 26, desc = "Until you next open a mailbox. Turn it off for good in Settings." })
    close:SetPoint("RIGHT", head, "RIGHT", -6, 0)
    local title = UI.Text(head, "head", "text", { text = "Mailbox" })
    title:SetPoint("LEFT", f.esEmblem, "RIGHT", 8, 0)
    title:SetPoint("RIGHT", close, "LEFT", -6, 0)

    f.esWaitLabel = UI.Label(f, "Gold waiting")
    f.esWaiting = UI.Money(f, "big", "text", { money = { goldOnly = true } })
    f.esCounts = UI.Text(f, "small", "textDim")
    f.esGroupsLabel = UI.Label(f, "In your mail")

    f.esRows = {}
    for _, g in ipairs(GROUPS) do
        local row = CreateFrame("Frame", nil, f)
        row:SetHeight(ROW_H)
        row:EnableMouse(true)
        row.esValue = UI.Text(row, "small", "text", { justify = "RIGHT" })
        row.esValue:SetPoint("RIGHT", row, "RIGHT", 0, 0)
        row.esName = UI.Text(row, "small", g.key == "skipped" and "textDim" or "text2", { text = g.label })
        row.esName:SetPoint("LEFT", row, "LEFT", 0, 0)
        row.esName:SetPoint("RIGHT", row.esValue, "LEFT", -8, 0)
        UI.AttachTooltip(row, g.label, g.tip)
        row:Hide()
        f.esRows[g.key] = row
    end
    f.esNone = UI.Text(f, "small", "textDim", { text = "Nothing to collect." })

    f.esProgress = UI.ProgressBar(f, { height = 16 })
    f.esStatus = UI.Text(f, "small", "text2", { wrap = true, justifyV = "TOP" })

    f.esCollect = UI.Button(f, "Collect next", function() Mail.CollectNextClick() end,
        { kind = "primary", height = BTN_H, width = 120, tooltip = "Collect next", tooltipBody =
          "Takes the next letter's gold, else its next item. " .. KEY_TIP })
    f.esGold = UI.Button(f, "Gold next", function() Mail.GoldNextClick() end,
        { height = BTN_H, width = 120, tooltip = "Gold next", tooltipBody = "Takes the next gold only. " .. KEY_TIP })

    Theme.Register(f, paintPanel)
    return f
end

local function statusText(sum)
    local parts = { string.format("%d %s", sum.total, sum.total == 1 and "letter" or "letters") }
    if sum.money > 0 then parts[#parts + 1] = money(sum.money) .. " waiting" end
    return "Mailbox" .. MIDDOT .. table.concat(parts, MIDDOT)
end

refresh = function()
    if S.open and S.ready and S.summary and ns.Window and ns.Window.SetStatus then
        ns.Window.SetStatus("mail", statusText(S.summary), "highlight", 25)
    end
    local f = panel
    if not f or not f:IsShown() then return end
    local sum = S.summary or { shown = 0, total = 0, money = 0, items = 0, takes = 0, groups = {} }
    f.esWaiting:SetMoney(sum.money or 0)
    local counts = string.format("%d %s", sum.total or 0, (sum.total == 1) and "letter" or "letters")
    if (sum.items or 0) > 0 then
        counts = counts .. MIDDOT .. string.format("%d %s", sum.items, sum.items == 1 and "item" or "items")
    end
    f.esCounts:SetText(counts)
    f.esNone:SetText(S.ready and "Nothing to collect." or "Reading your mail...")
    for _, g in ipairs(GROUPS) do
        local row = f.esRows[g.key]
        local v = sum.groups and sum.groups[g.key]
        local n = v and v.n or 0
        if n > 0 then
            local text = tostring(n)
            if v.money > 0 and g.key ~= "skipped" then text = text .. MIDDOT .. money(v.money) end
            row.esValue:SetText(text)
            row:Show()
        else
            row:Hide()
        end
    end
    -- Progress: takes done this visit out of done + still to take.
    local left = sum.takes or 0
    local all = S.done + left
    if all > 0 and S.ready then
        f.esProgress:Show()
        f.esProgress:SetProgress(S.done / all)
        f.esProgress:SetLabel(string.format("%d of %d taken", S.done, all))
    else
        f.esProgress:Hide()
    end
    local st = Mail.NextState()
    local text = st.nextText or ""
    local color = "text2"
    if S.confirm then color = "warn" end
    if S.note then
        text = S.note .. "\n" .. text
        if S.noteKind == "warn" then color = "warn" end
    end
    f.esStatus:SetText(text)
    UI.SetTextStyle(f.esStatus, nil, color)
    local ready = st.canPress
    f.esCollect:SetEnabled(ready and st.target ~= nil)
    f.esGold:SetEnabled(ready and st.goldTarget ~= nil)
    layout(f)
end

local function showPanel(force)
    if not S.open then return end
    if not force and (S.hidden or Data.Get("mail.panel") == false) then return end
    local f = build()
    if force then S.hidden = false end
    anchorPanel(f)
    if not f:IsShown() then UI.FadeIn(f, { dy = T().slideDist }) end
    refresh()
end

---------------------------------------------------------------------------
-- Opening
---------------------------------------------------------------------------

function Mail.Open()
    if ns.dead then return ns.DeadNotice() end
    if S.open then return showPanel(true) end
    local copper, count = Mail.Waiting()
    if copper and count and count > 0 then
        ns.Print("visit a mailbox to collect: %d %s, %s waiting.", count, count == 1 and "letter" or "letters",
            money(copper, { goldOnly = true, style = "letters" }))
    else
        ns.Print("visit a mailbox to collect your mail.")
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local function inboxChanged()
    ns.Debounce("mail inbox", 0.3, function()
        if not S.open then return end
        readInbox()
        saveWaiting()
        refresh()
        ns.Fire("MailChanged", true)
    end, "mail inbox read")
end

-- A take answered (or the inbox moved): free the buttons.
local function answered(ok)
    if not S.pending or commandPending() then return end
    if ok then
        S.done = S.done + 1
        S.pending.counted = true
    end
    if S.lastTake then S.lastTake.result = ok and "ok" or "failed" end
    clearPending()
    S.confirm = false
    ns.Fire("MailChanged", S.open)
end

ns.On("MAIL_SHOW", function()
    S.open, S.ready = true, false
    clearPending()
    S.confirm = false
    S.failedItems, S.failedLetters = {}, {}
    S.done, S.hidden = 0, false
    setNote(nil)
    S.summary = nil
    showPanel(false)
    ns.Fire("MailChanged", true)
end, "mail show")

ns.On("MAIL_INBOX_UPDATE", function()
    if not S.open then return end
    if not S.ready then
        -- First read after MAIL_SHOW: the buttons wait for it (T27).
        S.ready = true
        readInbox()
        saveWaiting()
    end
    answered(true)
    if panel and panel:IsShown() then refresh() end
    inboxChanged()
end, "mail inbox")

ns.On("MAIL_SUCCESS", function()
    if not S.open then return end
    answered(true)
    refresh()
    inboxChanged()
end, "mail success")

ns.On("MAIL_FAILED", function(_, itemID)
    if not S.open then return end
    local p = S.pending
    if not p and S.lastSent and GetTime() - (S.lastSentAt or 0) <= 3 then p = S.lastSent end
    if p then
        local id = num(itemID) or p.itemID
        if p.kind == "item" and id then
            S.failedItems[id] = true
        else
            S.failedLetters[p.sig] = true
        end
        if p.tag then call(ns.Ledger, "Retime", p.tag, 0) end
        if p.counted then S.done = math.max(0, S.done - 1) end
        if S.lastTake then S.lastTake.result = "failed" end
        if S.pending then clearPending() end
        S.lastSent = nil
        S.confirm = false
        setNote("That one could not be taken; skipping it.", "warn")
    end
    refresh()
    inboxChanged()
end, "mail failed")

ns.On("MAIL_CLOSED", function()
    if not S.open then return end
    if S.summary then saveWaiting() end
    S.open, S.ready = false, false
    clearPending()
    S.confirm = false
    if panel then panel:Hide() end
    if ns.Window and ns.Window.SetStatus then ns.Window.SetStatus("mail", nil) end
    ns.Fire("MailChanged", false)
end, "mail closed")

-- Taking a stranger's gold may ask for a confirm in the game's own window
-- (Blizzard_SecureTransferUI). We wait for the player there (T37).
local function eventValid(name)
    if C_EventUtils and C_EventUtils.IsEventValid then return C_EventUtils.IsEventValid(name) end
    return false
end
if eventValid("SECURE_TRANSFER_CONFIRM_TAKE_MAIL_MONEY") then
    ns.On("SECURE_TRANSFER_CONFIRM_TAKE_MAIL_MONEY", function()
        if not S.open then return end
        S.confirm = true
        if S.pending and S.pending.tag then call(ns.Ledger, "Retime", S.pending.tag, 120) end
        if pendingTimer then
            pendingTimer:Cancel()
            pendingTimer = nil
        end
        refresh()
    end, "mail confirm")
end
if eventValid("SECURE_TRANSFER_CANCEL") then
    ns.On("SECURE_TRANSFER_CANCEL", function()
        if not S.confirm then return end
        S.confirm = false
        if S.pending and S.pending.tag then call(ns.Ledger, "Retime", S.pending.tag, 0) end
        if S.lastTake then S.lastTake.result = "cancelled" end
        clearPending()
        refresh()
    end, "mail confirm cancel")
end

-- Bags changed (an item taken, room made): the next line may change.
ns.On("BAG_UPDATE_DELAYED", function()
    if S.open and panel and panel:IsShown() then
        ns.Debounce("mail bags", 0.2, refresh, "mail bags")
    end
end, "mail bags")

ns.Listen("SettingsChanged", function(path)
    if path == "mail.panel" or path == "mail" then
        if S.open then
            if Data.Get("mail.panel") == false then
                if panel then panel:Hide() end
            else
                S.hidden = false
                showPanel(false)
            end
        end
    end
end, "mail settings")

ns.Listen("ThemeChanged", function()
    if panel and panel:IsShown() then refresh() end
end, "mail theme")

-- Gold taken any other way (the game's mail window, its "Open All", another
-- mail addon) is booked from the same letter and invoice. Post-hooks only
-- (hooksecurefunc): they run after the game's call, while the letter is
-- still in the inbox (it goes on MAIL_INBOX_UPDATE). UNVERIFIED (T27/T28).
local function otherTake(index)
    if S.ownTake or not S.open then return end
    index = num(index)
    if not index then return end
    local h = header(index)
    if not h or h.money <= 0 or h.cod > 0 or h.isGM then return end
    local kind, inv = letterKind(h)
    local src, info = ledgerFor({ h = h, kind = kind, inv = inv })
    S.tagN = S.tagN + 1
    info.copper, info.ttl, info.tag = h.money, 5, "mail" .. S.tagN
    call(ns.Ledger, "Expect", src, info)
end
if type(TakeInboxMoney) == "function" then
    ns.HookSecure(nil, "TakeInboxMoney", otherTake, "mail take (game)")
end
if type(AutoLootMailItem) == "function" then
    ns.HookSecure(nil, "AutoLootMailItem", otherTake, "mail open all (game)")
end

-- Key bindings: hidden buttons the game's bindings click (contract 9).
ns.Listen("PlayerReady", function()
    if _G.EmberSoulCoffersCollectNextButton then return end
    UI.KeyButton("EmberSoulCoffersCollectNextButton", function() Mail.CollectNextClick() end)
    UI.KeyButton("EmberSoulCoffersGoldNextButton", function() Mail.GoldNextClick() end)
end, "mail key buttons")

---------------------------------------------------------------------------
-- Settings card "Mailbox" (the card shape of Rules.BuildSettingsCard)
---------------------------------------------------------------------------

local SC_PAD_X, SC_PAD_Y, SC_TITLE_GAP, SC_ROW_GAP = 16, 14, 12, 8
local settingsCards = setmetatable({}, { __mode = "k" })

local function cutText()
    local pct = math.floor(tonumber(Data.Get("ahCutPct")) or 5)
    local how = Data.Get("ahCutMeasured") == true and "measured" or "estimated"
    return string.format("Auction house cut: %d%% (%s)", pct, how)
end

local function syncCard(card)
    card.esCheck:SetChecked(Data.Get("mail.panel") ~= false)
    card.esCut:SetText(cutText())
end

function Mail.BuildSettingsCard(parent)
    local card = UI.Panel(parent, { bg = "panel", border = "line" })
    card.esHead = UI.Text(card, "head", "text", { text = "Mailbox" })
    card.esHead:SetPoint("TOPLEFT", card, "TOPLEFT", SC_PAD_X, -SC_PAD_Y)
    card.esRows = {}
    card.esHeight = 1

    local function addRow(height, gap)
        local r = CreateFrame("Frame", nil, card)
        r:SetHeight(height)
        r.esH = height
        r.esGap = gap or SC_ROW_GAP
        card.esRows[#card.esRows + 1] = r
        return r
    end

    local checkRow = addRow(22)
    card.esCheck = UI.Check(checkRow, "Show the helper beside the mailbox", function(_, on)
        Data.Set("mail.panel", on and true or false)
    end, { tooltip = "Mailbox helper", tooltipBody = "Collect next and Gold next, one letter per press, next to the game's mail window." })
    card.esCheck:SetPoint("LEFT", checkRow, "LEFT", 0, 0)
    checkRow.esNeed = function() return card.esCheck:GetWidth() end

    local cutRow = addRow(18)
    card.esCut = UI.Text(cutRow, "small", "textDim")
    card.esCut:SetPoint("LEFT", cutRow, "LEFT", 0, 0)
    cutRow:EnableMouse(true)
    UI.AttachTooltip(cutRow, "Auction house cut",
        "Measured from your auction sale letters when you take them from the mail. Until then it is the usual 5%.")
    cutRow.esNeed = function() return math.ceil(card.esCut:GetUnboundedStringWidth() or 200) end

    function card:esLayout()
        local headH = math.max(16, math.ceil(self.esHead:GetStringHeight() or 16))
        local y = SC_PAD_Y + headH + SC_TITLE_GAP
        local lastGap = 0
        for _, r in ipairs(self.esRows) do
            r:ClearAllPoints()
            r:SetPoint("TOPLEFT", self, "TOPLEFT", SC_PAD_X, -y)
            r:SetPoint("TOPRIGHT", self, "TOPRIGHT", -SC_PAD_X, -y)
            y = y + r.esH + r.esGap
            lastGap = r.esGap
        end
        self.esHeight = math.floor(y - lastGap + SC_PAD_Y + 0.5)
        self:SetHeight(self.esHeight)
        return self.esHeight
    end
    card:esLayout()

    settingsCards[card] = true
    syncCard(card)
    return card
end

ns.Listen("SettingsChanged", function(path)
    if path == "mail.panel" or path == "mail" or path == "ahCutPct" or path == "ahCutMeasured" then
        for card in pairs(settingsCards) do syncCard(card) end
    end
end, "mail settings card")
ns.Listen("DataReady", function()
    for card in pairs(settingsCards) do syncCard(card) end
end, "mail settings card ready")

---------------------------------------------------------------------------
-- Probe (read-only): T27, T28, T31, T37
---------------------------------------------------------------------------

ns.Probe.Register("mail", function(add)
    add("mailbox open: %s, inbox read: %s, panel shown: %s", tostring(S.open), tostring(S.ready),
        tostring(panel ~= nil and panel:IsShown()))
    local shown, total = numLetters()
    add("GetInboxNumItems: %d shown, %d total (T31)", shown, total)
    local copper, count, at = Mail.Waiting()
    add("waiting: %s in %s letters, read %s", money(copper, { style = "plain" }), tostring(count),
        at and date("%H:%M", at) or "never")
    add("command pending: %s, take in flight: %s, confirm asked: %s (T27, T37)", tostring(commandPending()),
        tostring(S.pending ~= nil), tostring(S.confirm))
    local lt = S.lastTake
    if lt then
        add("last take: %s %s, result %s, %.1fs ago", lt.kind,
            lt.kind == "money" and (money(lt.money, { style = "plain" }) .. " as " .. tostring(lt.source)) or tostring(lt.item),
            tostring(lt.result), GetTime() - lt.at)
    else
        add("last take: none this session")
    end
    local inv = S.lastInvoice
    if inv then
        add("last invoice: %s, bid %s, deposit %s, cut %s, count %s, exact %s, measured %s%% (T28)", tostring(inv.type),
            tostring(inv.bid), tostring(inv.deposit), tostring(inv.consignment), tostring(inv.count),
            inv.exact and string.format("%.2f", inv.exact) or "nil", tostring(inv.pct))
    else
        add("last invoice: none read this session (T28)")
    end
    add("AH cut setting: %s%%, measured: %s", tostring(Data.Get("ahCutPct")), tostring(Data.Get("ahCutMeasured")))
    add("subject patterns found: %d of 5 (T28)", #subjects())
    add("TakeInboxMoney %s, TakeInboxItem %s, GetInboxInvoiceInfo %s, key buttons %s",
        type(TakeInboxMoney), type(TakeInboxItem), type(GetInboxInvoiceInfo),
        tostring(_G.EmberSoulCoffersCollectNextButton ~= nil))
end)
