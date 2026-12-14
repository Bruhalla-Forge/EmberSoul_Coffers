-- EmberSoul Coffers: the mailbox data layer (GPL-3.0, see Core.lua).
--
-- Reads the inbox, decides what each letter is, and makes every mail take,
-- return and delete. The pages are Mail/Inbox.lua and Mail/Send.lua; who
-- runs the game's mail window is Mail/Takeover.lua. This file has no
-- window of its own.
--
-- Letters are read live while the mailbox is open (Mail.Letters, Find,
-- Letter); nothing of the inbox is saved except the gold waiting.
-- Kinds: auction sales, bought, expired, outbid refunds, from players,
-- other, COD and GM letters.
--
-- Every action makes exactly one game call, synchronously inside the
-- player's own click or key press (treated as restricted, T41):
--   * Collect next (and its key): the next letter's gold, else its next
--     item. Gold next: gold only. Both skip COD and GM letters, any letter
--     or item that failed this visit, and items while your bags are full;
--   * Mail.TakeMoney, TakeItem, TakeAll (AutoLootMailItem: the whole
--     letter in one call), Return, Delete: from the Inbox page.
-- Nothing here loops or takes from a timer or an event (plan decision 8).
-- Actions wait for the inbox to load after MAIL_SHOW and for the last one
-- to finish (MAIL_INBOX_UPDATE / MAIL_SUCCESS / MAIL_FAILED, T27), and for
-- a letter being sent (Mail/Send.lua).
--
-- Before every gold take the Ledger is told what is coming (Ledger.Expect):
-- auction sales (from the invoice), mail from players, outbid refunds, or
-- other mail; a COD payment goes out as mail to players. Seller invoices
-- also measure the real auction house cut (settings.ahCutPct,
-- settings.ahCutMeasured; T28).
--
-- Saved: chars[me].mailWaiting = { copper, count, at } (contract 5.1) and
-- settings.ahCutPct / ahCutMeasured (Data.Set).
--
-- Signals: fires MailChanged (open) on MAIL_SHOW, MAIL_CLOSED, inbox
-- updates and after each action.
--
-- API (contract 3.2): Mail.Open, IsOpen, IsReady, Waiting, TotalWaiting,
-- CollectNextClick, GoldNextClick, NextState, Progress, Note, Summary,
-- Letters, Find, Letter, CanAct, CanDelete, TakeMoney, TakeItem, TakeAll,
-- Return, Delete, GROUPS, MaxAttachments, CutText.

local ADDON, ns = ...
local UI, Data = ns.UI, ns.Data

ns.Mail = ns.Mail or {}
local Mail = ns.Mail

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local PENDING_LIMIT = 4      -- seconds before an action with no answer frees the buttons (T27)
local MAX_ATTACH = 16        -- fallback for ATTACHMENTS_MAX_RECEIVE (MailFrame.lua:7)
local MINIS = 3              -- attachment icons kept per letter for the list
local MIDDOT = " \194\183 "

-- Letter groups, in the Inbox's order. tip: the chip's tooltip.
local GROUPS = {
    { key = "sale", label = "AH sales", tip = "Gold from auctions that sold, after the auction house cut." },
    { key = "bought", label = "Bought", tip = "Items you won or bought at the auction house." },
    { key = "expired", label = "Expired", tip = "Auctions that did not sell. Take them, then repost them from My auctions." },
    { key = "player", label = "From players", tip = "Letters other players sent you." },
    { key = "other", label = "Other", tip = "Outbid refunds and other letters." },
    { key = "skipped", label = "COD and GM", tip = "Collect next skips these: COD letters ask you to pay, and GM letters should be read. Open them here to take them." },
}
Mail.GROUPS = GROUPS

---------------------------------------------------------------------------
-- State (this visit)
---------------------------------------------------------------------------

local S = {
    open = false,         -- the mailbox is open
    ready = false,        -- the inbox has loaded since MAIL_SHOW
    pending = nil,        -- the action in flight: { kind, sig, itemID, tag, at, money, count }
    confirm = false,      -- the game asks to confirm a take from a stranger (T37)
    failedItems = {},     -- itemID -> true
    failedLetters = {},   -- letter signature -> true
    done = 0,             -- takes that went through this visit
    note = nil,           -- a short line about the last press
    noteKind = nil,       -- "warn" | nil
    summary = nil,        -- the last inbox read (see readInbox)
    letters = nil,        -- the letter list of that read (Mail.Letters)
    ahSenders = {},       -- senders seen on AH invoices this session
    lastTake = nil,       -- probe: { kind, money, item, result, at }
    lastInvoice = nil,    -- probe: { type, bid, deposit, consignment, count, pct }
    tagN = 0,             -- Expect tags
}

local pendingTimer        -- frees the buttons if an action never answers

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

function Mail.MaxAttachments() return maxAttach() end

local function commandPending()
    if C_Mail and C_Mail.IsCommandPending then
        return flag(C_Mail.IsCommandPending())
    end
    return false
end

-- A letter is on its way out (Mail/Send.lua): takes wait for it.
local function sendPending()
    return call(Mail.Send, "IsPending") and true or false
end

-- Letter i can be deleted (else only returned to its sender; MailFrame.lua:1049).
local function canDelete(i)
    if type(InboxItemCanDelete) ~= "function" then return false end
    local ok, yes = pcall(InboxItemCanDelete, i)
    return ok and flag(yes)
end

-- A texture from the game: a file ID or a path, else nil.
local function texture(v)
    if v == nil or ns.IsSecret(v) then return nil end
    if type(v) == "number" then return v end
    if type(v) == "string" and v ~= "" then return v end
    return nil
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

-- One letter's header -> table or nil (returns as MailFrame.lua:340).
-- sig: sender, subject and the hour it expires, so a letter is found
-- again after the inbox moves (Mail.Find).
local function header(i)
    if type(GetInboxHeaderInfo) ~= "function" then return nil end
    local ok, packageIcon, stationeryIcon, sender, subject, cash, cod, daysLeft, itemCount, wasRead, wasReturned,
        _, canReply, isGM, firstQty, firstLink = pcall(GetInboxHeaderInfo, i)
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
        firstQty = num(firstQty),
        firstLink = str(firstLink),
    }
    -- The game shows the package icon, or the stationery for GM letters (MailFrame.lua:346-350).
    local pkg, stat = texture(packageIcon), texture(stationeryIcon)
    h.icon = (pkg and not h.isGM) and pkg or stat
    h.sig = tostring(h.sender) .. "|" .. tostring(h.subject) .. "|" .. (h.days and math.floor(h.days * 24) or "?")
    return h
end

-- Invoice of letter i (MailFrame.lua:790): { type, item, player, bid,
-- buyout, deposit, consignment, etaH, etaM, count, commerce } or nil.
-- UNVERIFIED (T28): whether the invoice can be read before GetInboxText.
local function invoice(i)
    if type(GetInboxInvoiceInfo) ~= "function" then return nil end
    local ok, kind, itemName, player, bid, buyout, deposit, consignment, _, etaH, etaM, count, commerce =
        pcall(GetInboxInvoiceInfo, i)
    if not ok then return nil end
    kind = str(kind)
    if not kind then return nil end
    return {
        type = kind,
        item = str(itemName),
        player = str(player),
        bid = num(bid),
        buyout = num(buyout),
        deposit = num(deposit),
        consignment = num(consignment),
        etaH = num(etaH),
        etaM = num(etaM),
        count = num(count),
        commerce = flag(commerce),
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

-- Up to MINIS attachment icons of letter i: { { texture, count, quality } }.
-- Stops once it has them, or once it has seen all `items`.
local function minis(i, items)
    local out = {}
    if items <= 0 or type(HasInboxItem) ~= "function" or type(GetInboxItem) ~= "function" then return out end
    local seen = 0
    for j = 1, maxAttach() do
        local okHas, has = pcall(HasInboxItem, i, j)
        if okHas and flag(has) then
            seen = seen + 1
            local ok, _, _, tex, count, quality = pcall(GetInboxItem, i, j)
            if ok then
                out[#out + 1] = { texture = texture(tex), count = num(count), quality = num(quality) }
            end
            if #out >= MINIS or seen >= items then break end
        end
    end
    return out
end

-- Reads every shown letter. -> summary
-- { shown, total, money, items, takes, groups = { [key] = { n, money } } }
-- Also the letter list for the Inbox page (S.letters, see Mail.Letters).
local function readInbox()
    local shown, total = numLetters()
    local sum = { shown = shown, total = total, money = 0, items = 0, takes = 0, groups = {} }
    local letters = {}
    for _, g in ipairs(GROUPS) do sum.groups[g.key] = { n = 0, money = 0 } end
    for i = 1, shown do
        local h = header(i)
        if h then
            sum.money = sum.money + h.money
            local kind = letterKind(h)
            h.kind = kind
            h.group = groupOf(kind)
            h.canDelete = canDelete(i)
            h.minis = minis(i, h.items)
            letters[#letters + 1] = h
            local g = sum.groups[h.group]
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
    S.letters = letters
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

function Mail.IsReady()
    return S.open and S.ready
end

---------------------------------------------------------------------------
-- State for the pages and the probe
---------------------------------------------------------------------------

local function canPress()
    return S.open and S.ready and not S.pending and not S.confirm and not commandPending() and not sendPending()
end

-- Any letter action may run now (Inbox page buttons).
function Mail.CanAct()
    return canPress() and true or false
end

local PENDING_TEXT = { delete = "Deleting...", ["return"] = "Returning..." }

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
        st.nextText = "Confirm in the game's dialog."
        st.confirm = true
        return st
    end
    if S.pending then
        st.nextText = PENDING_TEXT[S.pending.kind] or "Taking..."
        return st
    end
    if sendPending() then
        st.nextText = "Sending your letter..."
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
            st.nextText = "More letters are loading."
        end
    end
    st.goldTarget = nextTarget(true)
    return st
end

---------------------------------------------------------------------------
-- Taking (one call per press)
---------------------------------------------------------------------------

local refresh   -- set below (status bar segment and MailChanged)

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

-- The checks every action makes first. Returns true when it may go on;
-- otherwise it has said why (a note, or one chat line when closed).
local function actPrelude()
    if ns.dead then
        ns.DeadNotice()
        return false
    end
    if not S.open then
        ns.Print("open a mailbox first.")
        return false
    end
    if not S.ready then
        setNote("Your mail is still loading. Press again in a moment.")
        refresh()
        return false
    end
    if S.pending or commandPending() or sendPending() then
        setNote("Wait a moment: the last one is still on its way.")
        refresh()
        return false
    end
    if S.confirm then
        setNote("Confirm in the game's dialog first.", "warn")
        refresh()
        return false
    end
    return true
end

local function take(goldOnly)
    if not actPrelude() then return end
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
        startPending({ kind = "money", sig = h.sig, tag = tag, at = GetTime(), money = h.money, count = 1 })
        S.lastTake = { kind = "money", money = h.money, source = src, result = "sent", at = GetTime() }
        S.ownTake = true          -- our own take: the post-hook below skips it
        TakeInboxMoney(h.index)   -- restricted: the one take of this press
        S.ownTake = false
    else
        if type(TakeInboxItem) ~= "function" then return ns.Print("the game's mail calls are missing.") end
        startPending({ kind = "item", sig = h.sig, itemID = t.itemID, at = GetTime(), count = 1 })
        S.lastTake = { kind = "item", item = t.name or tostring(t.itemID), result = "sent", at = GetTime() }
        TakeInboxItem(h.index, t.j)   -- restricted: the one take of this press
    end
    refresh()
end

function Mail.CollectNextClick() take(false) end
function Mail.GoldNextClick() take(true) end

---------------------------------------------------------------------------
-- Status bar segment and MailChanged
---------------------------------------------------------------------------

local function statusText(sum)
    local parts = { string.format("%d %s", sum.total, sum.total == 1 and "letter" or "letters") }
    if sum.money > 0 then parts[#parts + 1] = money(sum.money) .. " waiting" end
    return "Mailbox" .. MIDDOT .. table.concat(parts, MIDDOT)
end

local function updateStatus()
    local W = ns.Window
    if not (W and W.SetStatus) then return end
    if S.open and S.ready and S.summary then
        W.SetStatus("mail", statusText(S.summary), "highlight", 25)
    else
        W.SetStatus("mail", nil)
    end
end

refresh = function()
    updateStatus()
    ns.Fire("MailChanged", S.open)
end

---------------------------------------------------------------------------
-- Letters for the Inbox page (read live while the mailbox is open; never
-- saved)
---------------------------------------------------------------------------

-- The last inbox read: { shown, total, money, items, takes, groups }, or nil.
function Mail.Summary()
    return S.open and S.summary or nil
end

-- The letters of the last read, in inbox order: header tables (see header)
-- plus kind, group, canDelete and minis = { { texture, count, quality } }.
-- Shared tables: do not modify them.
function Mail.Letters()
    if not (S.open and S.ready) then return {} end
    return S.letters or {}
end

-- Takes done this visit, and done plus still to take.
function Mail.Progress()
    local left = (S.summary and S.summary.takes) or 0
    return S.done, S.done + left
end

-- The line about the last press: text, kind ("warn" or nil).
function Mail.Note()
    return S.note, S.noteKind
end

-- Something is on its way (a take, a return or delete, or the game's confirm).
function Mail.Busy()
    return (S.pending ~= nil) or S.confirm or commandPending()
end

-- Finds a letter again after the inbox moved. ref: a letter from
-- Mail.Letters (or any { index, sig }). -> index, header; or nil.
function Mail.Find(ref)
    if not (S.open and type(ref) == "table" and ref.sig) then return nil end
    local shown = numLetters()
    local i = tonumber(ref.index)
    if i and i >= 1 and i <= shown then
        local h = header(i)
        if h and h.sig == ref.sig then return i, h end
    end
    for k = 1, shown do
        if k ~= i then
            local h = header(k)
            if h and h.sig == ref.sig then return k, h end
        end
    end
    return nil
end

-- One letter in full. Reading its text marks it read, as opening it in the
-- game's window does (T28). -> { index, h, kind, group, body, isTakeable,
-- isInvoice, invoice, canDelete, attachments = { { j, name, itemID,
-- texture, count, quality, canUse, isCurrency } } }, or nil.
function Mail.Letter(ref)
    local i, h = Mail.Find(ref)
    if not i then return nil end
    local out = { index = i, h = h, attachments = {} }
    if type(GetInboxText) == "function" then
        local ok, body, _, _, isTakeable, isInvoice = pcall(GetInboxText, i)
        if ok then
            out.body = str(body)
            out.isTakeable = flag(isTakeable)
            out.isInvoice = flag(isInvoice)
        end
    end
    local kind, inv = letterKind(h)
    if out.isInvoice and not inv then inv = invoice(i) end
    out.kind, out.group, out.invoice = kind, groupOf(kind), inv
    out.canDelete = canDelete(i)
    if h.items > 0 and type(HasInboxItem) == "function" and type(GetInboxItem) == "function" then
        for j = 1, maxAttach() do
            local okHas, has = pcall(HasInboxItem, i, j)
            if okHas and flag(has) then
                local ok, name, itemID, tex, count, quality, canUse, isCurrency = pcall(GetInboxItem, i, j)
                if ok then
                    out.attachments[#out.attachments + 1] = {
                        j = j, name = str(name), itemID = num(itemID), texture = texture(tex),
                        count = num(count), quality = num(quality),
                        canUse = (canUse == nil) or flag(canUse), isCurrency = flag(isCurrency),
                    }
                end
            end
        end
    end
    return out
end

-- "Auction house cut: 5% (estimated)" (the Settings card).
function Mail.CutText()
    local pct = math.floor(tonumber(Data.Get("ahCutPct")) or 5)
    local how = Data.Get("ahCutMeasured") == true and "measured" or "estimated"
    return string.format("Auction house cut: %d%% (%s)", pct, how)
end

---------------------------------------------------------------------------
-- Letter actions (Inbox page): one game call each, synchronously inside
-- the player's click (a confirm menu's pick counts: UI.OpenPopover calls
-- it from the row's own click).
---------------------------------------------------------------------------

local function newTag()
    S.tagN = S.tagN + 1
    return "mail" .. S.tagN
end

-- The letter's index now, or a note that it moved. -> i, h
local function resolve(ref)
    local i, h = Mail.Find(ref)
    if not i then
        setNote("That letter has moved or gone. Pick it again.", "warn")
        refresh()
    end
    return i, h
end

-- A COD we can pay. Otherwise a note, and false.
local function codOK(h)
    if h.cod <= 0 then return true end
    local have = num(GetMoney()) or 0
    if h.cod > have then
        setNote("You need " .. money(h.cod, { style = "letters", goldOnly = false }) .. " to pay this COD.", "warn")
        refresh()
        return false
    end
    return true
end

-- The COD payment goes out as mail to players. -> its tag, or nil.
local function expectCOD(h)
    if h.cod <= 0 then return nil end
    local tag = newTag()
    call(ns.Ledger, "Expect", "mailPlayer", { copper = h.cod, detail = h.sender, tag = tag, ttl = 5 })
    return tag
end

local function missing()
    ns.Print("the game's mail calls are missing.")
    return false
end

-- The letter's gold (TakeInboxMoney).
function Mail.TakeMoney(ref)
    if not actPrelude() then return false end
    local i, h = resolve(ref)
    if not i or h.money <= 0 then return false end
    if type(TakeInboxMoney) ~= "function" then return missing() end
    setNote(nil)
    local kind, inv = letterKind(h)
    local src, info = ledgerFor({ h = h, kind = kind, inv = inv })
    local tag = newTag()
    info.copper, info.ttl, info.tag = h.money, 5, tag
    call(ns.Ledger, "Expect", src, info)
    startPending({ kind = "money", sig = h.sig, tag = tag, at = GetTime(), money = h.money, count = 1 })
    S.lastTake = { kind = "money", money = h.money, source = src, result = "sent", at = GetTime() }
    S.ownTake = true      -- our own take: the post-hook skips it
    TakeInboxMoney(i)     -- restricted: the one call of this press
    S.ownTake = false
    refresh()
    return true
end

-- One attachment (TakeInboxItem). On a COD letter this pays the COD: the
-- Inbox page asks first.
function Mail.TakeItem(ref, j)
    if not actPrelude() then return false end
    local i, h = resolve(ref)
    j = tonumber(j)
    if not i or not j then return false end
    if type(TakeInboxItem) ~= "function" or type(HasInboxItem) ~= "function" then return missing() end
    local okHas, has = pcall(HasInboxItem, i, j)
    if not (okHas and flag(has)) then
        setNote("That item is already taken.")
        refresh()
        return false
    end
    if not codOK(h) then return false end
    setNote(nil)
    local ok, name, itemID = pcall(GetInboxItem, i, j)
    if not ok then name, itemID = nil, nil end
    local tag = expectCOD(h)
    startPending({ kind = "item", sig = h.sig, itemID = num(itemID), tag = tag, at = GetTime(), count = 1 })
    S.lastTake = { kind = "item", item = str(name) or tostring(num(itemID)), result = "sent", at = GetTime() }
    TakeInboxItem(i, j)   -- restricted: the one call of this press
    refresh()
    return true
end

-- The whole letter, gold and every item, in one call (AutoLootMailItem,
-- MailFrame.lua:478). The game never auto-loots a COD letter (it does so
-- only when cod <= 0, MailFrame.lua:475-480, and Open All skips COD,
-- :1564-1567): there this takes the first attachment still in it with
-- TakeInboxItem, which pays the COD the way the game's window does (the
-- page asks first). The rest come free on the next presses.
function Mail.TakeAll(ref)
    if not actPrelude() then return false end
    local i, h = resolve(ref)
    if not i or (h.money <= 0 and h.items <= 0) then return false end
    if h.cod > 0 and h.items > 0 then
        if type(HasInboxItem) ~= "function" then return missing() end
        for j = 1, maxAttach() do
            local okHas, has = pcall(HasInboxItem, i, j)
            if okHas and flag(has) then return Mail.TakeItem(ref, j) end
        end
        return false
    end
    if type(AutoLootMailItem) ~= "function" then return missing() end
    if h.items > 0 and not codOK(h) then return false end
    setNote(nil)
    local tag
    if h.money > 0 then
        local kind, inv = letterKind(h)
        local src, info = ledgerFor({ h = h, kind = kind, inv = inv })
        tag = newTag()
        info.copper, info.ttl, info.tag = h.money, 5, tag
        call(ns.Ledger, "Expect", src, info)
    end
    local codTag = (h.items > 0) and expectCOD(h) or nil
    if h.items > 0 and freeBagSlots() <= 0 then
        setNote("Your bags are full: items that don't fit stay in the letter.", "warn")
    end
    startPending({ kind = "all", sig = h.sig, tag = tag or codTag, at = GetTime(), money = h.money,
                   count = (h.money > 0 and 1 or 0) + h.items })
    S.lastTake = { kind = "all", item = h.subject or "a letter", result = "sent", at = GetTime() }
    S.ownTake = true      -- our own take: the post-hook skips it
    AutoLootMailItem(i)   -- restricted: the one call of this press
    S.ownTake = false
    refresh()
    return true
end

-- Return to sender or delete (the page confirms first). The game's rule
-- picks which one a letter allows (InboxItemCanDelete, MailFrame.lua:1049).
local function removeLetter(ref, kind)
    if not actPrelude() then return false end
    local i, h = resolve(ref)
    if not i then return false end
    local fn
    if kind == "delete" then fn = DeleteInboxItem else fn = ReturnInboxItem end
    if type(fn) ~= "function" then return missing() end
    local deletable = canDelete(i)
    if kind == "delete" and not deletable then
        setNote("This letter can only be returned to its sender.", "warn")
        refresh()
        return false
    elseif kind == "return" and deletable then
        setNote("This letter can't be returned; delete it instead.", "warn")
        refresh()
        return false
    end
    setNote(nil)
    startPending({ kind = kind, sig = h.sig, at = GetTime() })
    fn(i)   -- restricted: the one call of this press
    refresh()
    return true
end

function Mail.Return(ref) return removeLetter(ref, "return") end
function Mail.Delete(ref) return removeLetter(ref, "delete") end

---------------------------------------------------------------------------
-- Opening
---------------------------------------------------------------------------

-- Overview's Mailbox move and My auctions' "Collect from mailbox": the
-- Inbox page (it lists the gold waiting per character away from a mailbox).
function Mail.Open()
    if ns.dead then return ns.DeadNotice() end
    local W = ns.Window
    if W and type(W.GetPage) == "function" and W.GetPage("inbox") then
        ns.OpenPage("inbox")
        return
    end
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
    ns.Debounce("mail inbox", 0.15, function()
        if not S.open then return end
        readInbox()
        saveWaiting()
        refresh()
    end, "mail inbox read")
end

-- An action answered (or the inbox moved): free the buttons.
local function answered(ok)
    if not S.pending or commandPending() then return end
    local n = S.pending.count or 0
    if ok and n > 0 then
        S.done = S.done + n
        S.pending.counted = n
    end
    if S.lastTake and n > 0 then S.lastTake.result = ok and "ok" or "failed" end
    clearPending()
    S.confirm = false
end

ns.On("MAIL_SHOW", function()
    S.open, S.ready = true, false
    clearPending()
    S.lastSent = nil
    S.confirm = false
    S.failedItems, S.failedLetters = {}, {}
    S.done = 0
    setNote(nil)
    S.summary, S.letters = nil, nil
    refresh()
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
    refresh()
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
    -- A letter being sent failed: Mail/Send.lua answers that one. Without
    -- this, a send failing soon after a take was booked as a failed take.
    if sendPending() then return end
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
        if p.counted then S.done = math.max(0, S.done - p.counted) end
        if S.lastTake and (p.count or 0) > 0 then S.lastTake.result = "failed" end
        if S.pending then clearPending() end
        S.lastSent = nil
        S.confirm = false
        if p.kind == "delete" or p.kind == "return" then
            setNote("The game refused that; the letter stays.", "warn")
        else
            setNote("That one could not be taken; skipping it.", "warn")
        end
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
    S.letters = nil
    refresh()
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
    if S.open then
        ns.Debounce("mail bags", 0.2, refresh, "mail bags")
    end
end, "mail bags")

-- The status segment's coin dots follow the theme.
ns.Listen("ThemeChanged", function()
    if S.open then updateStatus() end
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
-- Probe (read-only): T27, T28, T31, T37
---------------------------------------------------------------------------

ns.Probe.Register("mail", function(add)
    add("mailbox open: %s, inbox read: %s, letters listed: %d, letter being sent: %s", tostring(S.open),
        tostring(S.ready), S.letters and #S.letters or 0, tostring(sendPending()))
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
    add("TakeInboxMoney %s, TakeInboxItem %s, AutoLootMailItem %s, ReturnInboxItem %s, DeleteInboxItem %s, InboxItemCanDelete %s (T41)",
        type(TakeInboxMoney), type(TakeInboxItem), type(AutoLootMailItem), type(ReturnInboxItem),
        type(DeleteInboxItem), type(InboxItemCanDelete))
    add("GetInboxInvoiceInfo %s, key buttons %s", type(GetInboxInvoiceInfo),
        tostring(_G.EmberSoulCoffersCollectNextButton ~= nil))
    add("COD letters: Pay and take uses TakeInboxItem on the first item, then free takes (UNVERIFIED: does the COD clear after it?)")
end)
