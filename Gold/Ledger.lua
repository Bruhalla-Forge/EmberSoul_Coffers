-- EmberSoul Coffers: the gold ledger engine (GPL-3.0, see Core.lua).
--
-- Every change in this character's gold is booked to one source, so the
-- ledger always adds up to the gold you really have.
--
-- How a change is booked. PLAYER_MONEY has no payload, so each one diffs
-- GetMoney() against the last value we saw. The difference goes to the first
-- source that explains it, in this order (contract 3.1):
--   1. an Expect: a module that just made a money call says what is coming
--      (our AH buys, bids, cancels and posts, and every mail take);
--   2. merchant open: a drop in the repair cost of the same size is Repairs,
--      other spending is Vendor buys, income is Vendor sales;
--   3. flight map open: spending is Travel;
--   4. trainer open: spending is Training;
--   5. a quest turned in with the same money reward: Quests;
--   6. loot window open: income is Loot;
--   7. trade window open: Trades;
--   8. auction house open (Blizzard's or another addon's window): the AH
--      event that follows decides (post = deposit, purchase = buy, cancel);
--   9. anything else is Other.
-- The order of PLAYER_MONEY and the context events is not known for this
-- client (T29), so a change without an Expect waits up to 0.5 s (2 s at the
-- auction house) for its context, then books with what it knows. Context
-- windows stay open a little after they close for the same reason.
--
-- Login: the difference between the gold saved last time and the gold you
-- have now (mail sold while away, another addon, a crash) is booked as
-- "Not seen", so the ledger stays Balanced. Nothing is booked before setup
-- is done (Data.CanWrite) and nothing is booked from a secret value.
--
-- Saved (chars[me] only, contract 5.1): money, moneyAt, ledger = { start,
-- days = { [day] = { [source] = { inn, out } } }, recent = ring of 1000 }.
-- Day totals are kept forever; the entry ring keeps the newest 1000.
--
-- Signals: fires LedgerChanged (charKey) after every booking and after the
-- login check. Hears SellPosted (our Sell page posts).
--
-- API (contract 3.1): Ledger.SOURCES, SourceLabel, Expect, IsTracking, Money,
-- TotalMoney, OnMarket, Totals, DayPoints, Series, Recent, Balance, CopyText.
-- Also Ledger.Retime(tag, ttl): Mail moves or drops its own Expect when the
-- game asks you to confirm a take, or the take fails.

local ADDON, ns = ...
local Data = ns.Data

ns.Ledger = ns.Ledger or {}
local Ledger = ns.Ledger

---------------------------------------------------------------------------
-- Settings for this file
---------------------------------------------------------------------------

local RING = 1000          -- entries kept per character
local HOLD = 0.5           -- seconds a change waits for its context (T29)
local AH_HOLD = 2          -- the same at the auction house (its events come later)
local QUEST_WINDOW = 2     -- a quest reward matches a change this close in time
local EXPECT_TTL = 10      -- default life of an Expect, seconds
local MAX_EXPECTS = 40     -- pending Expects kept at most (oldest dropped)
local LOG_MAX = 16         -- context events kept for the probe (T29)
local BOOK_LOG_MAX = 8     -- recent bookings kept for the probe
local MAX_DAYS = 3660      -- DayPoints / Series never return more points than this

-- Grace after a window closes, seconds (contract 3.1).
local GRACE = { merchant = 0.5, taxi = 2, trainer = 0.5, loot = 0.5, trade = 1, ah = 0.5 }

---------------------------------------------------------------------------
-- Sources
---------------------------------------------------------------------------

-- Left column of the contract's table first, then the right column.
Ledger.SOURCES = {
    { key = "ahSale", label = "AH sales", dir = "in" },
    { key = "vendorSale", label = "Vendor sales", dir = "in" },
    { key = "loot", label = "Loot", dir = "in" },
    { key = "quest", label = "Quests", dir = "in" },
    { key = "mailPlayer", label = "Mail from players", dir = "both" },
    { key = "mailOther", label = "Other mail", dir = "in" },
    { key = "ahRefund", label = "AH refunds (outbid)", dir = "in" },
    { key = "trade", label = "Trades", dir = "both" },
    { key = "ahBuy", label = "AH buys", dir = "out" },
    { key = "ahDeposit", label = "AH deposits", dir = "out" },
    { key = "ahCancel", label = "AH cancel fees", dir = "out" },
    { key = "vendorBuy", label = "Vendor buys", dir = "out" },
    { key = "repair", label = "Repairs", dir = "out" },
    { key = "travel", label = "Travel", dir = "out" },
    { key = "training", label = "Training", dir = "out" },
    { key = "notSeen", label = "Not seen", dir = "both" },
    { key = "other", label = "Other", dir = "both" },
}

local SOURCE = {}   -- key -> { key, label, dir }
for _, s in ipairs(Ledger.SOURCES) do SOURCE[s.key] = s end

function Ledger.SourceLabel(key)
    local s = key and SOURCE[key]
    return s and s.label or "Other"
end

---------------------------------------------------------------------------
-- Session state
---------------------------------------------------------------------------

local lastMoney           -- the last GetMoney() we diffed against (session)
local reconciled = false  -- the login check ran; booking may start
local expects = {}        -- { source, dir, copper, itemID, qty, detail, tag, at, expiry }
local held = {}           -- changes waiting for a context: { delta, t, due }
local flushTimer          -- handle of the timer that books held changes
local quests = {}         -- recent quest rewards: { money, at, title, used }
local ahEvents = {}       -- recent AH events: { source, at, used }
local expectBooks = {}    -- recent Expect bookings, to pair with their AH event: { source, at }
local repairCost          -- the repair cost last read while a merchant was open
local tradeName           -- who you trade with (detail text)
local ctxLog = {}         -- probe: { name, at }
local bookLog = {}        -- probe: { source, copper, detail }

-- One table per context: { open = bool, openAt, closedAt }.
local ctx = { merchant = {}, taxi = {}, trainer = {}, loot = {}, trade = {}, ah = {} }

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

-- A plain number, or nil (secret, missing or not a number).
local function num(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return tonumber(v)
end

-- A plain non-empty string, or nil.
local function str(v)
    if v == nil or ns.IsSecret(v) or type(v) ~= "string" or v == "" then return nil end
    return v
end

local function readMoney()
    local m = num(GetMoney())
    if not m then return nil end
    return math.floor(m)
end

local function myKey() return Data.CharKey() end

local function db() return Data.db end

local function push(list, entry, max)
    list[#list + 1] = entry
    while #list > max do table.remove(list, 1) end
end

local function logContext(name)
    push(ctxLog, { name = name, at = GetTime() }, LOG_MAX)
end

-- The character's ledger table. create = true fills in the parts we write.
local function ledgerOf(c, create)
    if type(c) ~= "table" then return nil end
    local l = c.ledger
    if type(l) ~= "table" then
        if not create then return nil end
        l = {}
        c.ledger = l
    end
    if create then
        if type(l.days) ~= "table" then l.days = {} end
        if type(l.recent) ~= "table" then l.recent = { pos = 0, list = {} } end
        if type(l.recent.list) ~= "table" then l.recent.list = {} end
        l.recent.pos = math.floor(tonumber(l.recent.pos) or 0)
    end
    return l
end

-- The sum of every day's inn - out in a ledger.
local function netAll(l)
    local net = 0
    if type(l) ~= "table" or type(l.days) ~= "table" then return net end
    for _, d in pairs(l.days) do
        if type(d) == "table" then
            for _, s in pairs(d) do
                if type(s) == "table" then
                    net = net + (tonumber(s.inn) or 0) - (tonumber(s.out) or 0)
                end
            end
        end
    end
    return net
end

-- The sum of changes still waiting to be booked.
local function heldNet()
    local n = 0
    for _, h in ipairs(held) do n = n + h.delta end
    return n
end

-- Characters to read: one (charKey) or every character on this market.
-- -> array of { key, c } (c may be nil for me before the first write).
local function charList(charKey)
    local d = db()
    if not d then return {} end
    if charKey then
        return { { key = charKey, c = d.chars[charKey] } }
    end
    local out = {}
    if type(Data.CharsOnMarket) == "function" then
        for _, e in ipairs(Data.CharsOnMarket() or {}) do
            if type(e) == "table" and e.charKey then
                out[#out + 1] = { key = e.charKey, c = d.chars[e.charKey] }
            end
        end
        return out
    end
    -- Before the integrator's Data.CharsOnMarket: the same rule here.
    local market = Data.MarketKey()
    local me = myKey()
    if me then out[1] = { key = me, c = d.chars[me] } end
    local others = {}
    for k, c in pairs(d.chars) do
        if k ~= me and type(c) == "table" and (c.market == nil or c.market == market) then
            others[#others + 1] = { key = k, c = c, name = tostring(c.name or k) }
        end
    end
    table.sort(others, function(a, b) return a.name < b.name end)
    for _, e in ipairs(others) do out[#out + 1] = e end
    return out
end

local function charName(key, c)
    if type(c) == "table" and type(c.name) == "string" then return c.name end
    return (tostring(key or "?"):match("^([^%-]+)")) or tostring(key)
end

---------------------------------------------------------------------------
-- Tracking and booking
---------------------------------------------------------------------------

function Ledger.IsTracking()
    if not reconciled or not Data.CanWrite() then return false end
    local l = ledgerOf(Data.Char(false), false)
    return l ~= nil and type(l.start) == "table"
end

-- Books one signed change to a source. info: { detail, itemID, qty } or nil.
local function book(source, signed, info)
    signed = math.floor(signed)
    if signed == 0 or not SOURCE[source] or not Ledger.IsTracking() then return false end
    local c = Data.Char(true)
    local l = ledgerOf(c, true)
    local wall = time()
    local day = Data.Day(wall)
    local d = l.days[day]
    if type(d) ~= "table" then
        d = {}
        l.days[day] = d
    end
    local s = d[source]
    if type(s) ~= "table" then
        s = { inn = 0, out = 0 }
        d[source] = s
    end
    if signed > 0 then
        s.inn = (tonumber(s.inn) or 0) + signed
    else
        s.out = (tonumber(s.out) or 0) - signed
    end
    info = info or {}
    local r = l.recent
    r.pos = (r.pos % RING) + 1
    r.list[r.pos] = {
        t = wall, s = source, c = signed,
        d = str(info.detail),
        i = num(info.itemID),
        q = num(info.qty),
    }
    -- The booked balance follows every booking, so a change that was never
    -- booked (logout mid-wait) shows up as Not seen next login.
    c.money = (num(c.money) or 0) + signed
    c.moneyAt = wall
    push(bookLog, { source = source, copper = signed, detail = str(info.detail) }, BOOK_LOG_MAX)
    ns.Fire("LedgerChanged", myKey())
    return true
end

---------------------------------------------------------------------------
-- Expect: "money is about to move for this reason"
---------------------------------------------------------------------------

local function dirMatches(want, delta)
    if want == "both" then return true end
    if delta > 0 then return want == "in" end
    return want == "out"
end

local function pruneExpects()
    local now = GetTime()
    for i = #expects, 1, -1 do
        if expects[i].expiry <= now then table.remove(expects, i) end
    end
end

-- Removes and returns the Expect that explains `delta`: the oldest exact
-- size match in the right direction, else the oldest one in the right
-- direction with no known size. An Expect whose known size does not match
-- is never taken: it is left to expire.
local function takeExpect(delta)
    pruneExpects()
    local size = math.abs(delta)
    local exact, unsized
    for i, ex in ipairs(expects) do
        if dirMatches(ex.dir, delta) then
            if ex.copper == size then
                exact = i
                break
            end
            if ex.copper == nil then unsized = unsized or i end
        end
    end
    local pick = exact or unsized
    if not pick then return nil end
    return table.remove(expects, pick)
end

-- Remembers an Expect booking so its AH event (if one follows) is not
-- used again for another change.
local function noteExpectBook(source)
    if source == "ahDeposit" or source == "ahBuy" or source == "ahCancel" then
        local now = GetTime()
        for _, e in ipairs(ahEvents) do
            if not e.used and e.source == source and now - e.at <= AH_HOLD then
                e.used = true
                return
            end
        end
        push(expectBooks, { source = source, at = now }, 10)
    end
end

local function bookExpect(ex, delta)
    if book(ex.source, delta, ex) then noteExpectBook(ex.source) end
end

local scheduleFlush   -- set below

-- source: a key from Ledger.SOURCES. info: { copper (unsigned expected
-- size), itemID, qty, detail, ttl (seconds, default 10), tag (any value the
-- caller uses with Ledger.Retime) }. Never errors on bad input.
function Ledger.Expect(source, info)
    if type(source) ~= "string" or not SOURCE[source] then return end
    if type(info) ~= "table" then info = {} end
    local copper = num(info.copper)
    if copper then copper = math.floor(math.abs(copper)) end
    if copper == 0 then return end   -- nothing will move
    local ttl = num(info.ttl) or EXPECT_TTL
    ttl = math.max(0.5, math.min(300, ttl))
    local now = GetTime()
    local ex = {
        source = source, dir = SOURCE[source].dir, copper = copper,
        itemID = num(info.itemID), qty = num(info.qty), detail = str(info.detail),
        tag = info.tag, at = now, expiry = now + ttl,
    }
    -- A change that came first and is still waiting: this Expect explains it.
    for i, h in ipairs(held) do
        if dirMatches(ex.dir, h.delta) and (not copper or copper == math.abs(h.delta)) then
            table.remove(held, i)
            bookExpect(ex, h.delta)
            if scheduleFlush then scheduleFlush() end
            return
        end
    end
    expects[#expects + 1] = ex
    while #expects > MAX_EXPECTS do table.remove(expects, 1) end
end

-- Moves an Expect's end (ttl seconds from now) or drops it (ttl <= 0).
-- tag: the value passed to Expect. Returns true if one was found.
function Ledger.Retime(tag, ttl)
    if tag == nil then return false end
    ttl = num(ttl) or 0
    for i = #expects, 1, -1 do
        if expects[i].tag == tag then
            if ttl <= 0 then
                table.remove(expects, i)
            else
                expects[i].expiry = GetTime() + math.min(300, ttl)
            end
            return true
        end
    end
    return false
end

---------------------------------------------------------------------------
-- Contexts
---------------------------------------------------------------------------

local function ctxOpen(name)
    local c = ctx[name]
    c.open = true
    c.openAt = GetTime()
    c.closedAt = nil
    logContext(name .. " open")
end

local function ctxClose(name)
    local c = ctx[name]
    if not c.open then return end
    c.open = false
    c.closedAt = GetTime()
    logContext(name .. " closed")
end

-- True if a change at time t happened in this context: open then (or
-- opened just after, T29), or closed less than its grace before.
local function active(name, t)
    local c = ctx[name]
    if not c.openAt or c.openAt > t + HOLD then return false end
    if c.open then return true end
    return c.closedAt ~= nil and t <= c.closedAt + GRACE[name]
end

local function readRepairCost()
    if type(GetRepairAllCost) ~= "function" then return nil end
    -- UNVERIFIED (T31): legacy signature (cost, canRepair), MerchantFrame.lua:961.
    local ok, cost = pcall(GetRepairAllCost)
    if not ok then return nil end
    cost = num(cost)
    return cost and math.floor(cost) or nil
end

-- A repair of `amount` copper: the repair cost dropped by about that much.
local function isRepair(amount)
    local before = repairCost
    local now = readRepairCost()
    if now then repairCost = now end
    if not before or not now then return false end
    local drop = before - now
    if drop <= 0 then return false end
    return math.abs(drop - amount) <= math.max(1, math.floor(amount * 0.01))
end

-- A quest reward that explains a gain: one of the same size, else (unless
-- exactOnly) the nearest unused quest in time, because at level 60 the XP
-- is paid as gold and the change may not equal moneyReward. -- UNVERIFIED (T29)
local function findQuest(delta, t, exactOnly)
    if delta <= 0 then return nil end
    for _, q in ipairs(quests) do
        if not q.used and q.money == delta and math.abs(q.at - t) <= QUEST_WINDOW then
            return q
        end
    end
    if exactOnly then return nil end
    local best, bestGap
    for _, q in ipairs(quests) do
        local gap = math.abs(q.at - t)
        if not q.used and gap <= QUEST_WINDOW and (not bestGap or gap < bestGap) then
            best, bestGap = q, gap
        end
    end
    return best
end

local function findAHEvent(t)
    for _, e in ipairs(ahEvents) do
        if not e.used and math.abs(e.at - t) <= AH_HOLD then return e end
    end
    return nil
end

-- Decides the source of one held change. -> source, info
local function classify(h)
    local delta, t = h.delta, h.t
    local out = delta < 0
    -- 1. An Expect that arrived while the change waited.
    local ex = takeExpect(delta)
    if ex then return ex.source, ex, true end
    -- 2. Merchant.
    if active("merchant", t) then
        if out then
            if isRepair(-delta) then return "repair" end
            return "vendorBuy"
        end
        return "vendorSale"
    end
    -- 3-4. Flight map, trainer.
    if out and active("taxi", t) then return "travel" end
    if out and active("trainer", t) then return "training" end
    -- 5. Quest reward of the same size.
    local q = findQuest(delta, t)
    if q then
        q.used = true
        return "quest", { detail = q.title }
    end
    -- 6. Loot.
    if not out and active("loot", t) then return "loot" end
    -- 7. Trade.
    if active("trade", t) then return "trade", { detail = tradeName } end
    -- 8. Auction house (someone else's AH window): its event decides.
    if out and active("ah", t) then
        local e = findAHEvent(t)
        if e then
            e.used = true
            return e.source
        end
    end
    -- 9. Gold taken while the mailbox is open, not by our panel.
    if not out and ns.Mail and type(ns.Mail.IsOpen) == "function" and ns.Mail.IsOpen() then
        return "mailOther"
    end
    return "other"
end

local function bookHeld(i)
    local h = table.remove(held, i)
    local source, info, fromExpect = classify(h)
    if fromExpect then
        bookExpect(info, h.delta)
    else
        book(source, h.delta, info)
    end
end

-- Books every held change that is due (all of them when force).
local function flush(force)
    local now = GetTime()
    local i = 1
    while i <= #held do
        if force or held[i].due <= now + 0.01 then
            bookHeld(i)
        else
            i = i + 1
        end
    end
    scheduleFlush()
end

scheduleFlush = function()
    if flushTimer then
        flushTimer:Cancel()
        flushTimer = nil
    end
    if #held == 0 then return end
    local soon
    for _, h in ipairs(held) do
        if not soon or h.due < soon then soon = h.due end
    end
    flushTimer = ns.NewTimer(math.max(0.01, soon - GetTime()), function()
        flushTimer = nil
        flush(false)
    end, "ledger flush")
end

-- A decisive event came (a quest reward, an AH event): book the held
-- changes it explains now instead of waiting.
local function bookDecided()
    local i = 1
    local any = false
    while i <= #held do
        local h = held[i]
        local decided = findQuest(h.delta, h.t, true) ~= nil
            or (h.delta < 0 and active("ah", h.t) and findAHEvent(h.t) ~= nil)
        if decided then
            bookHeld(i)
            any = true
        else
            i = i + 1
        end
    end
    if any then scheduleFlush() end
end

---------------------------------------------------------------------------
-- Login check: the offline gap is booked as "Not seen"
---------------------------------------------------------------------------

local function reconcile()
    if reconciled or not Data.CanWrite() then return end
    local m = readMoney()
    if not m then return end
    local c = Data.Char(true)
    if not c then return end
    local l = ledgerOf(c, true)
    lastMoney = m
    reconciled = true
    local wall = time()
    if type(l.start) ~= "table" then
        -- First time on this character: booking starts now.
        l.start = { t = wall, money = m }
        c.money = m
        c.moneyAt = wall
        logContext("ledger started")
        ns.Fire("LedgerChanged", myKey())
        return
    end
    local expected = num(c.money) or ((num(l.start.money) or 0) + netAll(l))
    c.money = expected
    if m ~= expected then
        book("notSeen", m - expected, { detail = "While you were away" })
    else
        c.moneyAt = wall
        ns.Fire("LedgerChanged", myKey())
    end
    logContext("login check")
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

ns.On("PLAYER_MONEY", function()
    if not reconciled then return reconcile() end
    local m = readMoney()
    if not m then return end          -- secret or missing: never booked
    if lastMoney == nil then
        lastMoney = m
        return
    end
    local delta = m - lastMoney
    lastMoney = m
    if delta == 0 then return end
    logContext(string.format("PLAYER_MONEY %+d", delta))
    if not Ledger.IsTracking() then return end
    local ex = takeExpect(delta)
    if ex then return bookExpect(ex, delta) end
    local now = GetTime()
    local wait = (delta < 0 and (ctx.ah.open or active("ah", now))) and AH_HOLD or HOLD
    held[#held + 1] = { delta = delta, t = now, due = now + wait }
    scheduleFlush()
end, "ledger money")

ns.On("PLAYER_ENTERING_WORLD", function()
    reconcile()
end, "ledger login")

ns.Listen("SetupDone", function() reconcile() end, "ledger setup")
ns.Listen("MarketChanged", function() reconcile() end, "ledger market")

-- Logging out or reloading: book what is still waiting.
ns.On("PLAYER_LOGOUT", function()
    if #held > 0 then flush(true) end
end, "ledger logout")

-- Merchant (repair cost read at open, again after each repair).
ns.On("MERCHANT_SHOW", function()
    ctxOpen("merchant")
    repairCost = readRepairCost()
end, "ledger merchant")
ns.On("MERCHANT_CLOSED", function() ctxClose("merchant") end, "ledger merchant")

ns.On("TAXIMAP_OPENED", function() ctxOpen("taxi") end, "ledger taxi")
ns.On("TAXIMAP_CLOSED", function() ctxClose("taxi") end, "ledger taxi")
ns.On("TRAINER_SHOW", function() ctxOpen("trainer") end, "ledger trainer")
ns.On("TRAINER_CLOSED", function() ctxClose("trainer") end, "ledger trainer")

-- Loot: only the window's open and close. Slot contents (which may be secret
-- in combat, T30) and chat loot text are never read.
ns.On("LOOT_OPENED", function() ctxOpen("loot") end, "ledger loot")
ns.On("LOOT_CLOSED", function() ctxClose("loot") end, "ledger loot")

ns.On("TRADE_SHOW", function()
    ctxOpen("trade")
    tradeName = str(UnitName("NPC"))
end, "ledger trade")
ns.On("TRADE_CLOSED", function() ctxClose("trade") end, "ledger trade")

ns.On("QUEST_TURNED_IN", function(_, questID, _, moneyReward)
    -- Recorded even with no money reward: at level 60 the XP is paid as
    -- gold. -- UNVERIFIED (T29)
    logContext("QUEST_TURNED_IN " .. tostring(num(moneyReward)))
    local money = math.floor(num(moneyReward) or 0)
    local title
    local id = num(questID)
    if id and C_QuestLog and C_QuestLog.GetTitleForQuestID then
        title = str(C_QuestLog.GetTitleForQuestID(id))
    end
    push(quests, { money = math.floor(money), at = GetTime(), title = title }, 10)
    bookDecided()
end, "ledger quest")

ns.On("AUCTION_HOUSE_SHOW", function() ctxOpen("ah") end, "ledger ah")
ns.On("AUCTION_HOUSE_CLOSED", function() ctxClose("ah") end, "ledger ah")

-- An AH event: paired with an Expect booking of the same kind if one was
-- just made (our own window), else kept for a change that has no Expect.
local function ahEvent(source, name)
    logContext(name)
    local now = GetTime()
    for i, b in ipairs(expectBooks) do
        if b.source == source and now - b.at <= AH_HOLD then
            table.remove(expectBooks, i)
            return
        end
    end
    push(ahEvents, { source = source, at = now }, 10)
    bookDecided()
end

ns.On("AUCTION_HOUSE_AUCTION_CREATED", function() ahEvent("ahDeposit", "AUCTION_CREATED") end, "ledger ah post")
ns.On("AUCTION_HOUSE_PURCHASE_COMPLETED", function() ahEvent("ahBuy", "PURCHASE_COMPLETED") end, "ledger ah buy")
ns.On("COMMODITY_PURCHASED", function() ahEvent("ahBuy", "COMMODITY_PURCHASED") end, "ledger ah commodity")
ns.On("AUCTION_CANCELED", function() ahEvent("ahCancel", "AUCTION_CANCELED") end, "ledger ah cancel")
-- A bid from any AH window. -- UNVERIFIED (T29): that it fires for your
-- own bid (AuctionHouseDocumentation: BID_ADDED, payload bidID).
ns.On("BID_ADDED", function() ahEvent("ahBuy", "BID_ADDED") end, "ledger ah bid")

-- Our Sell page posted: the deposit follows.
ns.Listen("SellPosted", function(p)
    if type(p) ~= "table" then return end
    Ledger.Expect("ahDeposit", { itemID = p.itemID, qty = p.qty })
end, "ledger sell posted")

---------------------------------------------------------------------------
-- Reading (never writes)
---------------------------------------------------------------------------

-- Copper on hand: live for me, the saved value for alts. nil when unknown.
function Ledger.Money(charKey)
    local me = myKey()
    if charKey == nil or charKey == me then return readMoney() end
    local d = db()
    local c = d and d.chars[charKey]
    return type(c) == "table" and num(c.money) or nil
end

function Ledger.TotalMoney(charKey)
    local total = 0
    for _, e in ipairs(charList(charKey)) do
        total = total + (Ledger.Money(e.key) or 0)
    end
    return total
end

-- Buyout value of the active auctions My auctions saved.
function Ledger.OnMarket(charKey)
    local total = 0
    for _, e in ipairs(charList(charKey)) do
        local a = type(e.c) == "table" and e.c.auctions
        if type(a) == "table" and type(a.list) == "table" then
            for _, r in ipairs(a.list) do
                if type(r) == "table" and r.status == "active" then
                    total = total + (tonumber(r.buyout) or 0) * (tonumber(r.qty) or 0)
                end
            end
        end
    end
    return math.floor(total)
end

-- First day of a range of `days` days ending today (nil days = no limit).
local function fromDay(days)
    days = tonumber(days)
    if not days or days <= 0 then return nil end
    return Data.Day() - math.floor(days) + 1
end

function Ledger.Totals(charKey, days)
    local from, today = fromDay(days), Data.Day()
    local res = { inn = 0, out = 0, net = 0, bySource = {} }
    for _, e in ipairs(charList(charKey)) do
        local l = ledgerOf(e.c, false)
        if l and type(l.days) == "table" then
            for day, d in pairs(l.days) do
                day = tonumber(day)
                if day and type(d) == "table" and (not from or day >= from) and day <= today then
                    for src, s in pairs(d) do
                        if type(s) == "table" then
                            local inn, out = tonumber(s.inn) or 0, tonumber(s.out) or 0
                            local b = res.bySource[src]
                            if not b then
                                b = { inn = 0, out = 0 }
                                res.bySource[src] = b
                            end
                            b.inn = b.inn + inn
                            b.out = b.out + out
                            res.inn = res.inn + inn
                            res.out = res.out + out
                        end
                    end
                end
            end
        end
    end
    res.net = res.inn - res.out
    return res
end

-- The earliest day any of the characters has data for (start or entries).
local function earliestDay(list)
    local first
    for _, e in ipairs(list) do
        local l = ledgerOf(e.c, false)
        if l then
            if type(l.start) == "table" and tonumber(l.start.t) then
                local d = Data.Day(l.start.t)
                if not first or d < first then first = d end
            end
            if type(l.days) == "table" then
                for day in pairs(l.days) do
                    day = tonumber(day)
                    if day and (not first or day < first) then first = day end
                end
            end
        end
    end
    return first
end

-- Per-day { inn, out } summed over the characters.
local function dayMap(list)
    local map = {}
    for _, e in ipairs(list) do
        local l = ledgerOf(e.c, false)
        if l and type(l.days) == "table" then
            for day, d in pairs(l.days) do
                day = tonumber(day)
                if day and type(d) == "table" then
                    local m = map[day]
                    if not m then
                        m = { inn = 0, out = 0 }
                        map[day] = m
                    end
                    for _, s in pairs(d) do
                        if type(s) == "table" then
                            m.inn = m.inn + (tonumber(s.inn) or 0)
                            m.out = m.out + (tonumber(s.out) or 0)
                        end
                    end
                end
            end
        end
    end
    return map
end

function Ledger.DayPoints(charKey, days)
    local list = charList(charKey)
    local today = Data.Day()
    local from = fromDay(days) or earliestDay(list) or today
    from = math.max(from, today - MAX_DAYS + 1)
    local map = dayMap(list)
    local out = {}
    for day = from, today do
        local m = map[day]
        local inn, o = m and m.inn or 0, m and m.out or 0
        out[#out + 1] = { x = day, inn = inn, out = o, net = inn - o }
    end
    return out
end

function Ledger.Series(charKey, days)
    local list = charList(charKey)
    local today = Data.Day()
    local from = fromDay(days) or earliestDay(list) or today
    from = math.max(from, today - MAX_DAYS + 1)
    -- Each character's end-of-day balance, worked back from its money now.
    local perChar = {}
    for _, e in ipairs(list) do
        local l = ledgerOf(e.c, false)
        local money = Ledger.Money(e.key)
        if l and type(l.start) == "table" and tonumber(l.start.t) and money then
            local startDay = Data.Day(l.start.t)
            local nets = {}
            if type(l.days) == "table" then
                for day, d in pairs(l.days) do
                    day = tonumber(day)
                    if day and type(d) == "table" then
                        local n = 0
                        for _, s in pairs(d) do
                            if type(s) == "table" then
                                n = n + (tonumber(s.inn) or 0) - (tonumber(s.out) or 0)
                            end
                        end
                        nets[day] = n
                    end
                end
            end
            -- Changes after today (a clock change) count as today's.
            for day, n in pairs(nets) do
                if day > today then money = money - n end
            end
            local bal, b = {}, money
            for day = today, math.max(from, startDay), -1 do
                bal[day] = b
                b = b - (nets[day] or 0)
            end
            perChar[#perChar + 1] = { bal = bal, startDay = startDay }
        end
    end
    local out = {}
    for day = from, today do
        local sum
        for _, p in ipairs(perChar) do
            local v = day >= p.startDay and p.bal[day] or nil
            if v then sum = (sum or 0) + v end
        end
        out[#out + 1] = { x = day, gold = sum }
    end
    return out
end

local function matches(entry, filter)
    if filter == nil or filter == "all" then return true end
    local c = tonumber(entry.c) or 0
    if filter == "in" then return c > 0 end
    if filter == "out" then return c < 0 end
    return entry.s == filter
end

function Ledger.Recent(charKey, limit, filter)
    limit = math.max(1, math.min(RING, math.floor(tonumber(limit) or 50)))
    local all = {}
    for _, e in ipairs(charList(charKey)) do
        local l = ledgerOf(e.c, false)
        local r = l and l.recent
        if type(r) == "table" and type(r.list) == "table" then
            local n = #r.list
            local pos = math.floor(tonumber(r.pos) or 0)
            local got = 0
            for step = 0, n - 1 do
                local idx = ((pos - 1 - step) % n) + 1
                local x = r.list[idx]
                if type(x) == "table" and matches(x, filter) then
                    all[#all + 1] = {
                        t = tonumber(x.t) or 0, source = x.s, copper = tonumber(x.c) or 0,
                        detail = x.d, itemID = x.i, qty = x.q, charKey = e.key,
                    }
                    got = got + 1
                    if got >= limit then break end
                end
            end
        end
    end
    table.sort(all, function(a, b) return a.t > b.t end)
    for i = #all, limit + 1, -1 do all[i] = nil end
    return all
end

function Ledger.Balance(charKey)
    local key = charKey or myKey()
    local d = db()
    if not key or not d then return nil end
    local c = d.chars[key]
    local l = ledgerOf(c, false)
    if not l or type(l.start) ~= "table" then return nil end
    local actual = Ledger.Money(key)
    if not actual then return nil end
    local expected = (num(l.start.money) or 0) + netAll(l)
    -- Changes still waiting a moment for their source are not "off".
    if key == myKey() then expected = expected + heldNet() end
    local diff = actual - expected
    return { ok = diff == 0, expected = expected, actual = actual, diff = diff }
end

function Ledger.CopyText(charKey, days, filter)
    local UI = ns.UI
    local function money(c, sign)
        return UI.FormatMoney(c, { style = "plain", sign = sign })
    end
    local list = charList(charKey)
    local names = {}
    for _, e in ipairs(list) do names[e.key] = charName(e.key, e.c) end
    local from = fromDay(days)
    local fromT = from and from * 86400 or nil
    local lines = {}
    local who = charKey and names[charKey] or "All characters"
    local span = from and string.format("last %d days", math.floor(tonumber(days))) or "all time"
    lines[1] = string.format("EmberSoul Coffers ledger: %s, %s", who, span)
    for _, x in ipairs(Ledger.Recent(charKey, RING, filter)) do
        if not fromT or x.t >= fromT then
            local parts = {
                date("%Y-%m-%d %H:%M", x.t),
                names[x.charKey] or charName(x.charKey),
                Ledger.SourceLabel(x.source),
                money(x.copper, true),
            }
            local detail = x.detail
            if x.qty and x.qty > 1 then detail = (detail or "") .. " x" .. x.qty end
            if detail and detail ~= "" then parts[#parts + 1] = detail end
            lines[#lines + 1] = table.concat(parts, "  ")
        end
    end
    local tot = Ledger.Totals(charKey, days)
    local inn, out = tot.inn, tot.out
    if filter and filter ~= "all" and filter ~= "in" and filter ~= "out" then
        local b = tot.bySource[filter] or { inn = 0, out = 0 }
        inn, out = b.inn, b.out
    elseif filter == "in" then
        out = 0
    elseif filter == "out" then
        inn = 0
    end
    lines[#lines + 1] = string.format("Total: earned %s, spent %s, net %s", money(inn), money(out), money(inn - out, true))
    return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- Probe (read-only): T29 event order, tracking and balance.
---------------------------------------------------------------------------

ns.Probe.Register("ledger", function(add)
    local c = Data.Char(false)
    local l = ledgerOf(c, false)
    add("tracking: %s, login checked: %s, can write: %s", tostring(Ledger.IsTracking()), tostring(reconciled),
        tostring(Data.CanWrite()))
    if l and type(l.start) == "table" then
        add("started %s with %s", date("%Y-%m-%d %H:%M", tonumber(l.start.t) or 0),
            ns.UI.FormatMoney(l.start.money, { style = "plain" }))
    else
        add("not started on this character yet")
    end
    add("saved money %s, live %s, last diffed %s", ns.UI.FormatMoney(c and num(c.money), { style = "plain" }),
        ns.UI.FormatMoney(readMoney(), { style = "plain" }), ns.UI.FormatMoney(lastMoney, { style = "plain" }))
    local b = Ledger.Balance()
    if b then
        add("balanced: %s (expected %s, actual %s, diff %d)", tostring(b.ok),
            ns.UI.FormatMoney(b.expected, { style = "plain" }), ns.UI.FormatMoney(b.actual, { style = "plain" }), b.diff)
    end
    pruneExpects()
    add("pending expects: %d, waiting changes: %d", #expects, #held)
    for _, ex in ipairs(expects) do
        add("  expect %s %s, %.1fs left", ex.source, ex.copper and tostring(ex.copper) or "any",
            ex.expiry - GetTime())
    end
    for i = #bookLog, 1, -1 do
        local x = bookLog[i]
        add("  booked %s %+d %s", x.source, x.copper, x.detail or "")
    end
    -- Context events, timed from the last PLAYER_MONEY (T29).
    local anchor
    for i = #ctxLog, 1, -1 do
        if ctxLog[i].name:find("^PLAYER_MONEY") then
            anchor = ctxLog[i].at
            break
        end
    end
    local first = math.max(1, #ctxLog - 9)
    for i = first, #ctxLog do
        local x = ctxLog[i]
        if anchor then
            add("  event %s at %+.2fs (T29)", x.name, x.at - anchor)
        else
            add("  event %s (no money change yet)", x.name)
        end
    end
    add("loot slots and loot chat are never read (T30)")
end)
