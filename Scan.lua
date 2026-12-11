-- EmberSoul Coffers: full scans and the search queue (GPL-3.0, see Core.lua).
--
-- Full scan: C_AuctionHouse.ReplicateItems (AuctionHouseDocumentation.lua:946)
-- asks the server for every listing at once. It is started only by a click on
-- our "Full scan" button. The rows are read across frames (no freeze), merged
-- per item and handed to Prices.Record in one batch. Items the scan did not
-- find are marked as "nobody selling" (Prices.MarkGone).
--   UNVERIFIED (T5): the cooldown (15 min, account-wide, is the Retail wiki
--   figure), whether rows are 0-based (the docs type the index as a plain
--   number, while 1-based indexes elsewhere are typed luaIndex), and whether
--   buyoutPrice is for the whole stack (we divide by count).
-- If ReplicateItems is missing, prices come only from passive capture
-- (Prices.lua records every browse and search result that arrives).
--
-- Search queue: other modules hand us a function that sends ONE throttled
-- query (SendSearchQuery / SendSellSearchQuery / SendBrowseQuery). We send it
-- when C_AuctionHouse.IsThrottledMessageSystemReady() (:825) is true and we
-- have sent fewer than 60 this minute (the docs allow 100 searches a
-- minute). Queued work starts only from a player action or the AH opening,
-- and the queue is emptied when the AH closes.
--
-- Public (contract 8.3): StartFull, CanFullScan, IsRunning, Cancel, Enqueue,
-- QueueStatus. Extras: Mode, NextScanIn, Progress.
-- Signals: ScanStarted(), ScanProgress(done, total), ScanDone(itemCount),
-- ScanFailed(reason) (new, internal), QueueChanged(pending, usedThisMinute).
-- UI: the title-bar widget ("Prices from N min ago" + Full scan) and the
-- status-bar segments "queue" and "scan".

local ADDON, ns = ...
local Scan = ns.Scan
local Data = ns.Data
local Prices = ns.Prices

local COOLDOWN = 15 * 60     -- UNVERIFIED (T5): Retail figure
local REPLY_TIMEOUT = 60     -- no REPLICATE_ITEM_LIST_UPDATE by then: give up
local SETTLE = 1.5           -- wait after the first update before reading rows
local ROWS_PER_FRAME = 400
local SAVES_PER_FRAME = 300
local QUEUE_LIMIT = 60       -- our ceiling per minute (docs: 100)
local GONE_MIN_ITEMS = 20    -- only mark missing items gone after a real scan

local floor = math.floor

local ahOpen = false

---------------------------------------------------------------------------
-- Full scan state
---------------------------------------------------------------------------

local scan = {
    running = false,
    phase = nil,         -- "waiting" | "settling" | "reading" | "saving"
    requestedAt = 0,     -- time() of the last ReplicateItems call this session
    done = 0, total = 0, -- progress (rows read, then items saved)
    events = 0,          -- REPLICATE_ITEM_LIST_UPDATE count for this scan
    firstEventAfter = nil,
    work = nil,          -- ns.Spread handle
    timeout = nil,       -- reply timer
    agg = nil,           -- [itemID] = { min, qty }
    rows = 0, noInfo = 0,
}
local last = nil         -- facts about the last finished scan, for the probe

local function apiReady()
    return C_AuctionHouse and type(C_AuctionHouse.ReplicateItems) == "function"
        and type(C_AuctionHouse.GetNumReplicateItems) == "function"
        and type(C_AuctionHouse.GetReplicateItemInfo) == "function"
end

-- "replicate" when full scans are possible, else "passive" (capture only).
function Scan.Mode()
    return apiReady() and "replicate" or "passive"
end

function Scan.IsRunning()
    return scan.running
end

-- done, total, phase while running.
function Scan.Progress()
    return scan.done, scan.total, scan.phase
end

-- Seconds until the next full scan is allowed (0 = now).
function Scan.NextScanIn()
    local m = Data.Market(false)
    local lastAt = math.max(scan.requestedAt, (m and tonumber(m.lastFullScan)) or 0)
    if lastAt <= 0 then return 0 end
    return math.max(0, lastAt + COOLDOWN - time())
end

-- ok, secondsLeft, reason (reason is a short sentence when not ok).
function Scan.CanFullScan()
    if not apiReady() then return false, 0, "Full scans are not available in this game client." end
    if scan.running then return false, 0, "A full scan is running." end
    if not Data.CanWrite() then return false, 0, "Finish setup first." end
    if not ahOpen then return false, 0, "Open the auction house to scan." end
    local left = Scan.NextScanIn()
    if left > 0 then
        return false, left, string.format("The game allows one full scan every %d minutes.", COOLDOWN / 60)
    end
    return true, 0
end

local refreshUI -- defined below

local function stopTimers()
    if scan.work then scan.work:Cancel() end
    if scan.timeout then scan.timeout:Cancel() end
    scan.work, scan.timeout = nil, nil
end

local onReplicateUpdate -- forward

local function endScan()
    stopTimers()
    ns.Off("REPLICATE_ITEM_LIST_UPDATE", onReplicateUpdate)
    scan.running = false
    scan.phase = nil
    scan.agg = nil
end

local function fail(reason)
    local wasSaving = scan.phase == "saving"
    endScan()
    if wasSaving then Prices.EndBatch() end
    ns.Print(reason)
    ns.Fire("ScanFailed", reason)
    refreshUI()
end

-- Stops a running scan. Prices saved so far are kept.
function Scan.Cancel()
    if not scan.running then return end
    fail("full scan stopped.")
end

---------------------------------------------------------------------------
-- Reading and saving
---------------------------------------------------------------------------

-- One replicate row. GetReplicateItemInfo returns (:626-656): name, texture,
-- count, qualityID, usable, level, levelType, minBid, minIncrement,
-- buyoutPrice, bidAmount, highBidder, bidderFullName, owner, ownerFullName,
-- saleStatus, itemID, hasAllInfo. Index: 0-based (UNVERIFIED, T5).
local function readRow(i)
    local _, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID, hasAllInfo =
        C_AuctionHouse.GetReplicateItemInfo(i - 1)
    scan.rows = scan.rows + 1
    scan.done = i
    if i % ROWS_PER_FRAME == 0 then
        ns.Fire("ScanProgress", i, scan.total)
        refreshUI()
    end
    if ns.AnySecret(count, buyout, itemID, hasAllInfo) then return end
    if not hasAllInfo then scan.noInfo = scan.noInfo + 1 end
    if type(itemID) ~= "number" or type(count) ~= "number" or count <= 0 then return end
    local a = scan.agg[itemID]
    if not a then
        a = { nil, 0 }
        scan.agg[itemID] = a
    end
    a[2] = a[2] + count
    if type(buyout) == "number" and buyout > 0 then
        local unit = buyout / count -- buyoutPrice covers the stack (UNVERIFIED, T5)
        if not a[1] or unit < a[1] then a[1] = unit end
    end
end

local function finishSaving(itemCount, startedAt)
    local now = time()
    local m = Data.Market(true)
    if m then m.lastFullScan = now end
    Prices.EndBatch()
    last = {
        at = now, items = itemCount, rows = scan.rows, noInfo = scan.noInfo,
        events = scan.events, firstEventAfter = scan.firstEventAfter,
        seconds = GetTime() - startedAt,
    }
    endScan()
    ns.Print("full scan done: %d items from %d listings.", itemCount, last.rows)
    ns.Fire("ScanDone", itemCount)
    refreshUI()
end

local function saveAll(startedAt)
    local agg = scan.agg
    local now = time()
    scan.phase = "saving"
    local ids = {}
    for id, a in pairs(agg) do
        if a[1] then ids[#ids + 1] = id end
    end
    scan.done, scan.total = 0, #ids
    refreshUI()
    Prices.BeginBatch()
    scan.work = ns.Spread(#ids, SAVES_PER_FRAME, function(i)
        local id = ids[i]
        local a = agg[id]
        Prices.Record(id, floor(a[1] + 0.5), a[2], now)
        scan.done = i
        if i % SAVES_PER_FRAME == 0 then refreshUI() end
    end, function()
        -- Items we knew that no one is selling now.
        local m = Data.Market(false)
        if m and type(m.items) == "table" and #ids >= GONE_MIN_ITEMS then
            scan.work = ns.SpreadPairs(m.items, SAVES_PER_FRAME, function(id)
                if not agg[id] then Prices.MarkGone(id, now) end
            end, function()
                finishSaving(#ids, startedAt)
            end, "scan gone")
        else
            finishSaving(#ids, startedAt)
        end
    end, "scan save")
end

local function beginReading()
    if not scan.running or scan.phase ~= "settling" then return end
    local n = C_AuctionHouse.GetNumReplicateItems()
    if ns.IsSecret(n) or type(n) ~= "number" or n <= 0 then
        return fail("the auction house sent no listings. The full scan may still be on cooldown.")
    end
    local startedAt = GetTime()
    scan.phase = "reading"
    scan.total, scan.done = n, 0
    scan.agg = {}
    refreshUI()
    scan.work = ns.Spread(n, ROWS_PER_FRAME, readRow, function()
        saveAll(startedAt)
    end, "scan read")
end

-- Cheap on purpose: this can fire thousands of times while items cache.
onReplicateUpdate = function()
    if not scan.running then return end
    scan.events = scan.events + 1
    if scan.phase == "waiting" then
        scan.phase = "settling"
        scan.firstEventAfter = time() - scan.requestedAt
        if scan.timeout then scan.timeout:Cancel(); scan.timeout = nil end
        ns.After(SETTLE, beginReading, "scan settle")
        refreshUI()
    end
end

-- Starts a full scan. Call only from a click on the Full scan button.
function Scan.StartFull()
    local ok, _, reason = Scan.CanFullScan()
    if not ok then
        if reason then ns.Print((reason:gsub("^%u", string.lower))) end
        return false
    end
    scan.running = true
    scan.phase = "waiting"
    scan.events, scan.rows, scan.noInfo = 0, 0, 0
    scan.done, scan.total = 0, 0
    scan.firstEventAfter = nil
    scan.requestedAt = time()
    ns.On("REPLICATE_ITEM_LIST_UPDATE", onReplicateUpdate, "scan update")
    C_AuctionHouse.ReplicateItems()
    scan.timeout = ns.NewTimer(REPLY_TIMEOUT, function()
        scan.timeout = nil
        if scan.running and scan.phase == "waiting" then
            fail("the auction house did not answer the full scan. Try again later.")
        end
    end, "scan timeout")
    ns.Fire("ScanStarted")
    refreshUI()
    return true
end

---------------------------------------------------------------------------
-- Search queue
---------------------------------------------------------------------------

local queue = {}        -- array of handles, oldest first
local sentTimes = {}    -- GetTime() of our sends in the last 60 s
local pumpTimer = nil
local pausedUntil = 0
local stats = { sent = 0, queued = 0, dropped = 0, ready = 0, responses = 0 }

local function usedThisMinute(now)
    now = now or GetTime()
    while sentTimes[1] and now - sentTimes[1] >= 60 do table.remove(sentTimes, 1) end
    return #sentTimes
end

-- pending, usedThisMinute, limit
function Scan.QueueStatus()
    return #queue, usedThisMinute(), QUEUE_LIMIT
end

local function queueChanged()
    ns.Fire("QueueChanged", #queue, usedThisMinute())
    refreshUI()
end

local pump

local function schedule(delay)
    if pumpTimer then pumpTimer:Cancel() end
    pumpTimer = ns.NewTimer(math.max(delay, 0.05), function()
        pumpTimer = nil
        pump()
    end, "queue timer")
end

-- Sends the next queued query if the game and our ceiling allow it.
pump = function()
    if not ahOpen or #queue == 0 then return end
    local now = GetTime()
    if now < pausedUntil then return schedule(pausedUntil - now) end
    local used = usedThisMinute(now)
    if used >= QUEUE_LIMIT then
        return schedule(sentTimes[1] + 60 - now)
    end
    if not C_AuctionHouse.IsThrottledMessageSystemReady() then
        -- AUCTION_HOUSE_THROTTLED_SYSTEM_READY calls us back; the timer is a backstop.
        return schedule(1)
    end
    local h = table.remove(queue, 1)
    h.sent = true
    sentTimes[#sentTimes + 1] = now
    stats.sent = stats.sent + 1
    ns.Call(h.sendFn, "queue " .. tostring(h.label or "search"))
    queueChanged()
    -- Next one after the game answers, or shortly if it is ready at once.
    if #queue > 0 then schedule(0.2) end
end

-- Queues one throttled query. sendFn() must send exactly one query.
-- Returns a handle { label, sent, cancelled, :Cancel() }, or nil when the
-- auction house is closed.
function Scan.Enqueue(sendFn, label)
    if type(sendFn) ~= "function" or not ahOpen then return nil end
    local h = { sendFn = sendFn, label = label, sent = false, cancelled = false }
    function h:Cancel()
        if self.sent or self.cancelled then return end
        self.cancelled = true
        for i = #queue, 1, -1 do
            if queue[i] == self then table.remove(queue, i) end
        end
        queueChanged()
    end
    queue[#queue + 1] = h
    queueChanged()
    pump()
    return h
end

local function clearQueue()
    for _, h in ipairs(queue) do h.cancelled = true end
    queue = {}
    if pumpTimer then pumpTimer:Cancel(); pumpTimer = nil end
    queueChanged()
end

-- Throttle events (AuctionHouseDocumentation.lua:1284-1312, no payload).
ns.On("AUCTION_HOUSE_THROTTLED_SYSTEM_READY", function()
    stats.ready = stats.ready + 1
    pump()
end, "queue ready")
ns.On("AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED", function()
    stats.responses = stats.responses + 1
end, "queue response")
ns.On("AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED", function()
    stats.queued = stats.queued + 1
end, "queue queued")
ns.On("AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", function()
    -- The game dropped a message: back off for a moment (T6).
    stats.dropped = stats.dropped + 1
    pausedUntil = GetTime() + 2
end, "queue dropped")

---------------------------------------------------------------------------
-- AH session
---------------------------------------------------------------------------

ns.On("AUCTION_HOUSE_SHOW", function()
    ahOpen = true
    refreshUI()
end, "scan ah show")

ns.On("AUCTION_HOUSE_CLOSED", function()
    ahOpen = false
    -- Rows can no longer be read once the AH is closed; saving can finish.
    if scan.running and scan.phase ~= "saving" then
        fail("the auction house closed before the full scan finished.")
    end
    clearQueue()
    refreshUI()
end, "scan ah closed")

---------------------------------------------------------------------------
-- UI: title-bar widget and status-bar segments (Window.lua loads after us,
-- so everything here is registered at PlayerReady and checked at call time).
---------------------------------------------------------------------------

local widget = nil   -- { frame, dot, text, button }
local ticker = nil

local function ageText(sec)
    if not sec then return "No full scan yet" end
    if sec < 60 then return "Prices from just now" end
    local min = floor(sec / 60)
    if min < 60 then return string.format("Prices from %d min ago", min) end
    local h = floor(min / 60)
    if h < 48 then return string.format("Prices from %d h ago", h) end
    return string.format("Prices from %d days ago", floor(h / 24))
end

local function minutesText(sec)
    local min = math.max(1, math.ceil(sec / 60))
    return string.format("%d min", min)
end

local function percent()
    if scan.total <= 0 then return 0 end
    return floor(scan.done / scan.total * 100)
end

local function scanStatusText()
    if scan.running then
        if scan.phase == "waiting" or scan.phase == "settling" then return "Full scan: waiting for the auction house" end
        if scan.phase == "reading" then return string.format("Full scan: reading %d%%", percent()) end
        return string.format("Full scan: saving %d%%", percent())
    end
    if Scan.Mode() ~= "replicate" then return "Prices from what you browse" end
    local left = Scan.NextScanIn()
    if left > 0 then return "Next full scan in " .. minutesText(left) end
    return "Full scan ready"
end

local function queueStatusText()
    local pending, used = #queue, usedThisMinute()
    if pending > 0 then
        return string.format("Search queue: %d waiting · %d of %d searches used this minute", pending, used, QUEUE_LIMIT)
    end
    return string.format("Search queue ready · %d of %d searches used this minute", used, QUEUE_LIMIT)
end

local function refreshWidget()
    if not widget then return end
    local text, dot
    if scan.running then
        text = (scan.phase == "reading" or scan.phase == "saving")
            and string.format("Scanning · %d%%", percent()) or "Scanning"
        dot = "warn"
    else
        local age = Prices.ScanAge()
        text = ageText(age)
        if not age then dot = "textDim"
        elseif age < 3600 then dot = "good"
        elseif age < 86400 then dot = "warn"
        else dot = "bad" end
    end
    widget.text:SetText(text)
    widget.dot.esColor = dot
    widget.dot:SetVertexColor(ns.Theme.Color(dot))
    local ok = Scan.CanFullScan()
    widget.button:SetEnabled(ok and true or false)
    widget.frame:SetWidth(8 + 6 + widget.text:GetUnboundedStringWidth() + 10 + widget.button:GetWidth())
end

refreshUI = function()
    refreshWidget()
    local W = ns.Window
    if W and W.SetStatus then
        W.SetStatus("scan", Data.CanWrite() and scanStatusText() or nil, scan.running and "warn" or nil)
        W.SetStatus("queue", ahOpen and queueStatusText() or nil)
    end
end

local function buildWidget(parent)
    local UI = ns.UI
    local f = CreateFrame("Frame", nil, parent)
    f:SetHeight(28)
    local dot = UI.Dot(f, 8, "textDim")
    dot:SetPoint("LEFT", f, "LEFT", 0, 0)
    local text = UI.Text(f, "small", "text2")
    text:SetPoint("LEFT", dot, "RIGHT", 6, 0)
    local button = UI.Button(f, "Full scan", function()
        Scan.StartFull()
    end, { kind = "primary" })
    button:SetPoint("RIGHT", f, "RIGHT", 0, 0)
    UI.AttachTooltip(button, "Full scan", function()
        if scan.running then return "A full scan is running." end
        local ok, left, reason = Scan.CanFullScan()
        if ok then return "Reads every listing on the auction house at once and updates all prices." end
        if left and left > 0 then return (reason or "") .. " Next full scan in " .. minutesText(left) .. "." end
        return reason
    end)
    widget = { frame = f, dot = dot, text = text, button = button }
    refreshWidget()
    return f
end

local function startTicker()
    if ticker then return end
    ticker = ns.NewTicker(15, refreshUI, nil, "scan ticker")
end

local function stopTicker()
    if ticker then ticker:Cancel(); ticker = nil end
end

ns.Listen("PlayerReady", function()
    local W = ns.Window
    if W and W.RegisterTitleWidget then
        W.RegisterTitleWidget("scan", { order = 10, build = buildWidget })
    end
    refreshUI()
end, "scan ui")

-- The age and cooldown texts tick only while someone can see them.
ns.Listen("WindowShown", function() startTicker(); refreshUI() end, "scan window shown")
ns.Listen("WindowHidden", function() stopTicker() end, "scan window hidden")
ns.Listen("SetupDone", function() refreshUI() end, "scan setup")
ns.Listen("MarketChanged", function() refreshUI() end, "scan market")
ns.Listen("ThemeChanged", function() refreshWidget() end, "scan theme")

---------------------------------------------------------------------------
-- Probe (T5, T6)
---------------------------------------------------------------------------

ns.Probe.Register("scan", function(add)
    add("mode: %s; ReplicateItems: %s, GetNumReplicateItems: %s (T5)", Scan.Mode(),
        type(C_AuctionHouse and C_AuctionHouse.ReplicateItems), type(C_AuctionHouse and C_AuctionHouse.GetNumReplicateItems))
    add("AH open: %s, running: %s (%s %d/%d)", tostring(ahOpen), tostring(scan.running),
        tostring(scan.phase), scan.done, scan.total)
    local ok, left, reason = Scan.CanFullScan()
    add("can full scan: %s, next in %d s, reason: %s; cooldown assumed %d min (T5)",
        tostring(ok), left or 0, tostring(reason), COOLDOWN / 60)
    if ahOpen and apiReady() then
        add("GetNumReplicateItems now: %s (T5)", tostring(C_AuctionHouse.GetNumReplicateItems()))
    end
    if last then
        add("last scan: %d items, %d rows, %d rows without all info, %d update events, first event after %s s, %.1f s to process (T5)",
            last.items, last.rows, last.noInfo, last.events, tostring(last.firstEventAfter), last.seconds)
    else
        add("no full scan this session (T5)")
    end
    local pending, used, limit = Scan.QueueStatus()
    local ready = C_AuctionHouse and C_AuctionHouse.IsThrottledMessageSystemReady
        and C_AuctionHouse.IsThrottledMessageSystemReady()
    add("queue: %d waiting, %d of %d used this minute, throttle ready: %s (T6)", pending, used, limit, tostring(ready))
    add("throttle events this session: sent by us %d, ready %d, responses %d, queued %d, dropped %d (T6)",
        stats.sent, stats.ready, stats.responses, stats.queued, stats.dropped)
end)
