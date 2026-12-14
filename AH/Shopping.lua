-- EmberSoul Coffers: the shopping list (GPL-3.0, see Core.lua).
--
-- What to buy at the auction house: the reagents the craft queue is
-- missing (summed over every queue entry, what you own counted once, from
-- ns.Craft.Cost) plus items added by hand (db.shopping.items[itemID] = qty).
--
-- Pieces:
--   * Shopping.GetList / Total / Add / Remove / Clear / ClearAll /
--     AddMissing / BuyMissing / CopyText.
--   * Taking items off: each row's remove button (and right-click on the
--     Browse panel) and "Clear list" (a second press past a few rows). The
--     hand-added count goes (saved); the queue's part is hidden for this
--     session until the queue needs more of it or the player adds the item
--     again. The craft queue itself is never changed here.
--   * The Browse panel (Shopping.BuildPanel, placed by AH/Browse.lua where
--     its results card sits): the list, "Search them all" (one search per
--     item through the search queue, ns.Scan.Enqueue) and "Buy next".
--   * Buy next: one press = one step for the next item, through Browse's
--     own buy path (Browse.ShopStep): select and look it up, then Buy now,
--     or for commodities get the price, then confirm. The price is checked
--     again at the press; above 120% of the usual price it asks once more.
--     The restricted call (PlaceBid / StartCommoditiesPurchase /
--     ConfirmCommoditiesPurchase) runs inside our button's click only.
--   * The popover (Shopping.TogglePopover) for the craft pages, and the
--     sidebar card on the Auction House pages.
-- Bought items: the queue part stops asking for them at once (a session
-- note, until they reach your bags or bank); hand-added counts go down.
-- Never buys by itself, never from a timer or an event.
--
-- Signals: ShoppingChanged() (own changes at once; queue, inventory and
-- craft-cost changes debounced 0.2 s). Hears ShoppingBought(itemID, qty)
-- from Browse.

local ADDON, ns = ...
local UI, Theme, Data, Window = ns.UI, ns.Theme, ns.Data, ns.Window
local Shopping = ns.Shopping

local floor, max, min = math.floor, math.max, math.min

local TIMES = " \195\151 "        -- " × "
local MIDDOT = " \194\183 "       -- " · "
local POP_ROWS = 6                -- rows in the popover (mockup)
local POP_WIDTH = 460
local POP_X = 26                  -- the popover rows' remove button column (18 + gap)
local SEARCH_IDLE = 20            -- seconds without an answer: the search run ends
local KEYS_WATCH = 10             -- seconds we note events after a key search (T26)

---------------------------------------------------------------------------
-- State (nothing here is saved, apart from db.shopping.items)
---------------------------------------------------------------------------

local S = {
    list = {},          -- the built list (GetList)
    byID = {},          -- itemID -> row of the built list
    dirty = true,
    total = 0, count = 0,
    pending = {},       -- itemID -> { qty, have }: bought for the queue, not arrived yet
    queue = {},         -- itemID -> { need, ids }: the whole queue's need (built with the list)
    own = {},           -- "charKey#recipeID" -> { [itemID] = need }: each queued recipe's share
    skip = {},          -- itemID -> true: nothing to buy there on this AH visit
    dropped = {},       -- itemID -> count: queue need the player took off the list (this session)
    current = nil,      -- itemID Buy next works on
    search = nil,       -- { total, done, waiting = { [itemID] = true }, handles, timer }
    keys = nil,         -- T26: { at, count, events = { name, ... } }
    names = {},         -- itemID -> true while its name loads
    failed = {},        -- itemID -> true: its data would not load (asked again after DataReady/AHOpened)
    namesHooked = false,
}

local P -- the Browse panel's widgets
local pop -- the popover frame
local card -- the sidebar card

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function craft(name) return ns.Craft and ns.Craft[name] or nil end
local function browse() return ns.AH and ns.AH.Browse or nil end

local function ahOpen()
    return (ns.AH.IsOpen and ns.AH.IsOpen()) and true or false
end

local function num(v)
    if v == nil or ns.IsSecret(v) or type(v) ~= "number" or v ~= v then return nil end
    return v
end

local function shop()
    local db = Data.db
    local s = db and db.shopping
    if type(s) ~= "table" then return nil end
    if type(s.items) ~= "table" then
        if not Data.CanWrite() then return nil end
        s.items = {}
    end
    return s
end

local function count(n)
    if n == nil then return "-" end
    if BreakUpLargeNumbers then return BreakUpLargeNumbers(n) end
    return tostring(n)
end

---------------------------------------------------------------------------
-- Names and icons (the item cache may not have them yet)
---------------------------------------------------------------------------

local function onItemLoaded(_, itemID, success)
    if not S.names[itemID] then return end
    S.names[itemID] = nil
    if success == false then
        -- Bad or removed id: the row keeps "Item <id>"; don't ask again.
        S.failed[itemID] = true
    else
        ns.Debounce("shopping names", 0.3, function()
            S.dirty = true
            ns.Fire("ShoppingChanged")
        end, "shopping names")
    end
    if not next(S.names) and S.namesHooked then
        S.namesHooked = false
        ns.Off("ITEM_DATA_LOAD_RESULT", onItemLoaded)
    end
end

local function itemInfo(itemID)
    local name = C_Item.GetItemNameByID(itemID)
    if ns.IsSecret(name) or type(name) ~= "string" then name = nil end
    local icon = C_Item.GetItemIconByID(itemID)
    if ns.IsSecret(icon) then icon = nil end
    local quality = C_Item.GetItemQualityByID(itemID)
    if ns.IsSecret(quality) then quality = nil end
    if not name and not S.names[itemID] and not S.failed[itemID] then
        S.names[itemID] = true
        if not S.namesHooked then
            S.namesHooked = true
            ns.On("ITEM_DATA_LOAD_RESULT", onItemLoaded, "shopping item loaded")
        end
        C_Item.RequestLoadItemDataByID(itemID)
    end
    return name or ("Item " .. itemID), icon, quality
end

local classColors = {}
local function crafterColor(charKey)
    if not charKey then return "textDim" end
    local c = classColors[charKey]
    if c then return c end
    local db = Data.db
    local ch = db and type(db.chars) == "table" and db.chars[charKey]
    local cls = type(ch) == "table" and ch.class
    if type(cls) == "string" and C_ClassColor and C_ClassColor.GetClassColor then
        local col = C_ClassColor.GetClassColor(cls)
        if col and col.r then
            c = { r = col.r, g = col.g, b = col.b, a = 1 }
            classColors[charKey] = c
            return c
        end
    end
    return "highlight"
end

---------------------------------------------------------------------------
-- The list
---------------------------------------------------------------------------

local function haveAll(itemID)
    local Cost = craft("Cost")
    if Cost and type(Cost.HaveAll) == "function" then
        return tonumber(Cost.HaveAll(itemID)) or 0
    end
    local total = call(ns.Inv, "GetOwned", itemID)
    return tonumber(total) or 0
end

-- What a row owns: for queue rows every id of the reagent slot counts (the
-- way Cost.Missing counts it), else just the row's own item.
local function haveRow(r)
    if r and r.ids then
        local total = 0
        for id in pairs(r.ids) do total = total + haveAll(id) end
        return total
    end
    return haveAll(r.itemID)
end

-- Bought for the queue, not yet in bags or bank (drains as they arrive).
local function pendingLeft(itemID, have)
    local p = S.pending[itemID]
    if not p then return 0 end
    local left = p.qty - max(0, have - p.have)
    if left <= 0 then
        S.pending[itemID] = nil
        return 0
    end
    return left
end

local function byCost(a, b)
    if a.cost and b.cost then
        if a.cost ~= b.cost then return a.cost > b.cost end
    elseif a.cost or b.cost then
        return a.cost ~= nil   -- priced first
    end
    if a.name ~= b.name then return a.name < b.name end
    return a.itemID < b.itemID
end

local function build()
    local rows, byID = {}, {}
    local queue, own = {}, {}
    local function row(itemID)
        local r = byID[itemID]
        if not r then
            r = { itemID = itemID, queueNeed = 0, manualQty = 0 }
            byID[itemID] = r
            rows[#rows + 1] = r
        end
        return r
    end

    -- The craft queue: every entry's reagents, summed per item.
    local Cost, Queue = craft("Cost"), craft("Queue")
    if Cost and Queue and type(Cost.Recipe) == "function" and type(Queue.Get) == "function" then
        for _, e in ipairs(Queue.Get() or {}) do
            if type(e) == "table" and e.recipeID and e.charKey then
                local n = max(1, floor(tonumber(e.count) or 1))
                local info = Cost.Recipe(e.charKey, e.recipeID, n)
                if type(info) == "table" and type(info.reagents) == "table" then
                    local okey = tostring(e.charKey) .. "#" .. tostring(tonumber(e.recipeID) or e.recipeID)
                    own[okey] = own[okey] or {}
                    for _, g in ipairs(info.reagents) do
                        local id = tonumber(g.itemID)
                        local need = tonumber(g.need) or (tonumber(g.qty) or 0) * n
                        if id and need > 0 then
                            local r = row(id)
                            r.queueNeed = r.queueNeed + need
                            own[okey][id] = (own[okey][id] or 0) + need
                            r.crafter = r.crafter or e.charKey
                            -- Other ids that fill the same slot count as owned.
                            if type(g.ids) == "table" and #g.ids > 1 then
                                r.ids = r.ids or { [id] = true }
                                for _, alt in ipairs(g.ids) do
                                    alt = tonumber(alt)
                                    if alt then r.ids[alt] = true end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- Added by hand.
    local s = shop()
    if s then
        for id, q in pairs(s.items) do
            id, q = tonumber(id), tonumber(q)
            if id and q and q > 0 then row(id).manualQty = floor(q) end
        end
    end

    for _, r in ipairs(rows) do
        if r.queueNeed > 0 then queue[r.itemID] = { need = r.queueNeed, ids = r.ids } end
    end
    S.queue, S.own = queue, own

    local list, total, n = {}, 0, 0
    local newByID = {}
    for _, r in ipairs(rows) do
        local have = haveRow(r)
        local qMissing = max(0, r.queueNeed - have)
        local qLeft = max(0, qMissing - pendingLeft(r.itemID, have))
        -- Taken off the list by the player: hide that much of the queue's
        -- part. Only more queue need (or asking again) brings it back.
        local drop = S.dropped[r.itemID]
        if drop then
            if qLeft <= 0 then
                S.dropped[r.itemID] = nil   -- nothing left to hide
            else
                qLeft = max(0, qLeft - drop)
            end
        end
        local need = qLeft + r.manualQty
        if need > 0 then
            r.have = have
            r.queueMissing = qLeft
            r.need = need
            r.fromQueue = qLeft > 0
            r.manual = r.manualQty > 0 and r.manualQty or nil
            local unit, source
            if Cost and type(Cost.UnitPrice) == "function" then
                unit, source = Cost.UnitPrice(r.itemID)
            else
                unit, source = call(ns.Prices, "GetUsual", r.itemID), "ah"
            end
            r.unit = num(unit)
            r.source = source
            r.cost = r.unit and floor(r.unit * need) or nil
            r.name, r.icon, r.quality = itemInfo(r.itemID)
            list[#list + 1] = r
            newByID[r.itemID] = r
            n = n + 1
            total = total + (r.cost or 0)
        end
    end
    -- Drops for items the queue no longer needs at all.
    for id in pairs(S.dropped) do
        local r = byID[id]
        if not r or r.queueNeed <= 0 then S.dropped[id] = nil end
    end
    table.sort(list, byCost)
    S.list, S.byID, S.total, S.count = list, newByID, total, n
    S.dirty = false
end

-- Array { itemID, name, icon, quality, need, have, unit, cost, source,
-- fromQueue, manual (hand-added count or nil), queueMissing, crafter }:
-- most expensive first. Rows are shared; do not modify them.
function Shopping.GetList()
    if not Data.db then return {} end
    if S.dirty then build() end
    return S.list
end

-- Copper for everything that has a price, and the number of items.
function Shopping.Total()
    Shopping.GetList()
    return S.total, S.count
end

local function changed()
    S.dirty = true
    ns.Fire("ShoppingChanged")
end

local function changedLater()
    ns.Debounce("shopping changed", 0.2, changed, "shopping changed")
end

-- Adds qty of an item by hand. Returns true when stored.
function Shopping.Add(itemID, qty)
    itemID, qty = num(tonumber(itemID)), num(tonumber(qty)) or 1
    if not itemID or qty < 1 or not Data.CanWrite() then return false end
    local s = shop()
    if not s then return false end
    itemID = floor(itemID)
    s.items[itemID] = (tonumber(s.items[itemID]) or 0) + floor(qty)
    S.skip[itemID] = nil
    S.dropped[itemID] = nil   -- asked for again
    changed()
    return true
end

-- Takes an item off the list: what was added by hand (saved), and the
-- queue's part as it stands now (this session; the queue itself is not
-- touched). It stays off until the queue needs more of it, or the player
-- adds it again (Add, "Add to shopping list", "Buy missing").
-- Returns true when the list changed.
function Shopping.Remove(itemID)
    itemID = tonumber(itemID)
    if not itemID or not Data.db then return false end
    Shopping.GetList()
    local r = S.byID[itemID]
    local did = false
    local s = shop()
    if s and Data.CanWrite() and s.items[itemID] ~= nil then
        s.items[itemID] = nil
        did = true
    end
    if r and (r.queueMissing or 0) > 0 then
        S.dropped[itemID] = (S.dropped[itemID] or 0) + r.queueMissing
        did = true
    end
    if not did then return false end
    if S.current == itemID then S.current = nil end
    S.skip[itemID] = nil
    changed()
    return true
end

-- Removes everything added by hand (the queue part stays).
function Shopping.Clear()
    local s = shop()
    if not s or not Data.CanWrite() then return false end
    wipe(s.items)
    changed()
    return true
end

-- Empties the whole list: everything added by hand, and the queue's part
-- as Remove does (the queue keeps its recipes). Returns true when it changed.
function Shopping.ClearAll()
    if not Data.db then return false end
    Shopping.GetList()
    local did = false
    local s = shop()
    if s and Data.CanWrite() and next(s.items) ~= nil then
        wipe(s.items)
        did = true
    end
    for _, r in ipairs(S.list) do
        if (r.queueMissing or 0) > 0 then
            S.dropped[r.itemID] = (S.dropped[r.itemID] or 0) + r.queueMissing
            did = true
        end
    end
    if not did then return false end
    S.current = nil
    S.skip = {}
    changed()
    return true
end

-- Puts what a recipe is missing for `count` crafts on the list (owned =
-- bags, banks and alts, as in the missing-reagents boxes). Merged per item
-- with the queue part and the hand-added count:
--   * stock first covers what OTHER queued recipes need; this recipe gets
--     only what is left over (so a reagent shared with the queue is bought
--     for both);
--   * this recipe's own queue entries already count (queued or not, it
--     needs the larger of the two amounts, not both);
--   * queue buys still on their way count as owned;
--   * the hand-added count is topped up, never added to blindly, so the
--     item is listed once and pressing again adds nothing more.
-- Known limit: a hand-added count is taken to be for this recipe, so two
-- recipes that only share it through hand-added counts are not summed.
-- Used by "Add to shopping list" and "Buy missing". Returns how many items
-- grew.
function Shopping.AddMissing(charKey, recipeID, n)
    local Cost = craft("Cost")
    recipeID = tonumber(recipeID)
    if not charKey or not recipeID or not Cost or type(Cost.Recipe) ~= "function"
        or not Data.CanWrite() then return 0 end
    n = max(1, floor(tonumber(n) or 1))
    local info = Cost.Recipe(charKey, recipeID, n)
    local s = shop()
    if type(info) ~= "table" or type(info.reagents) ~= "table" or not s then return 0 end
    -- Asked for again: this recipe's reagents taken off the list come back.
    local undropped = false
    for _, g in ipairs(info.reagents) do
        local id = tonumber(g.itemID)
        if id and S.dropped[id] then
            S.dropped[id] = nil
            undropped = true
        end
    end
    if undropped then S.dirty = true end
    Shopping.GetList()   -- builds S.queue / S.own, to merge with
    local own = S.own[tostring(charKey) .. "#" .. tostring(recipeID)] or {}
    local added = 0
    for _, g in ipairs(info.reagents) do
        local id = tonumber(g.itemID)
        local need = tonumber(g.need) or (tonumber(g.qty) or 0) * n
        if id and need > 0 then
            -- Owned for this slot: every id that fills it.
            local haveB = 0
            if type(g.ids) == "table" and #g.ids > 0 then
                for _, iid in ipairs(g.ids) do
                    iid = tonumber(iid)
                    if iid then haveB = haveB + haveAll(iid) end
                end
            else
                haveB = haveAll(id)
            end
            -- The queue's part, the same numbers the list shows.
            local q = S.queue[id]
            local qPart, pend, other, ownNeed, have = 0, 0, 0, own[id] or 0, haveB
            if q then
                local haveQ = haveRow({ itemID = id, ids = q.ids })
                pend = pendingLeft(id, haveQ)
                qPart = max(0, q.need - haveQ - pend)
                other = max(0, q.need - ownNeed)
                have = max(haveB, haveQ)
            end
            local want = max(0, other + max(need, ownNeed) - have - pend)
            local more = floor(want - qPart - (tonumber(s.items[id]) or 0))
            if more > 0 then
                s.items[id] = (tonumber(s.items[id]) or 0) + more
                S.skip[id] = nil
                added = added + 1
            end
        end
    end
    if added > 0 or undropped then changed() end
    return added
end

-- "Buy missing": puts the recipe's missing reagents on the list
-- (AddMissing), then opens the list on Browse (ShopAtAH). Returns how many
-- items grew.
function Shopping.BuyMissing(charKey, recipeID, n)
    local added = 0
    if charKey and recipeID then added = Shopping.AddMissing(charKey, recipeID, n) or 0 end
    Shopping.ShopAtAH()
    return added
end

-- "12 × Gromsblood" lines for the Copy list box.
function Shopping.CopyText()
    local lines = {}
    for _, r in ipairs(Shopping.GetList()) do
        lines[#lines + 1] = r.need .. TIMES .. r.name
    end
    return table.concat(lines, "\n")
end

-- A buy that landed (Browse): the queue's part first, then the hand-added count.
ns.Listen("ShoppingBought", function(itemID, qty)
    itemID, qty = tonumber(itemID), tonumber(qty)
    if not itemID or not qty or qty <= 0 then return end
    Shopping.GetList()
    local r = S.byID[itemID]
    local have = r and haveRow(r) or haveAll(itemID)
    local toQueue = r and min(qty, r.queueMissing or 0) or 0
    if toQueue > 0 then
        local left = pendingLeft(itemID, have)
        S.pending[itemID] = { qty = left + toQueue, have = have }
    end
    local rest = qty - toQueue
    local s = shop()
    if rest > 0 and s and Data.CanWrite() then
        local m = tonumber(s.items[itemID])
        if m and m > 0 then
            m = m - rest
            s.items[itemID] = (m > 0) and m or nil
        end
    end
    changed()
end, "shopping bought")

-- Keep the prices of hand-added items when pruning.
Data.AddKeepCheck(function(itemID)
    local db = Data.db
    local s = db and db.shopping
    return type(s) == "table" and type(s.items) == "table" and s.items[itemID] ~= nil
end)

---------------------------------------------------------------------------
-- Search them all (one search per item, through the search queue)
---------------------------------------------------------------------------

local refreshPanel, refreshCard, layoutCard -- defined below

local function sorts()
    return {
        { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false },
        { sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false },
    }
end

local function endSearch()
    local run = S.search
    if not run then return end
    if run.timer then run.timer:Cancel() end
    for _, h in ipairs(run.handles) do
        if type(h) == "table" and h.Cancel then h:Cancel() end
    end
    S.search = nil
    if refreshPanel then refreshPanel() end
end

local function armIdle()
    local run = S.search
    if not run then return end
    if run.timer then run.timer:Cancel() end
    run.timer = ns.NewTimer(SEARCH_IDLE, function()
        if S.search == run then
            run.timer = nil
            endSearch()
        end
    end, "shopping search idle")
end

local function answered(itemID)
    local run = S.search
    if not run or not itemID or not run.waiting[itemID] then return end
    run.waiting[itemID] = nil
    run.done = run.done + 1
    S.skip[itemID] = nil
    if run.done >= run.total then
        endSearch()
    else
        armIdle()
        if refreshPanel then refreshPanel() end
    end
end

-- T26: which events come after SearchForItemKeys.
local function noteKeyEvent(event)
    local k = S.keys
    if k and GetTime() - k.at <= KEYS_WATCH and #k.events < 12 then
        k.events[#k.events + 1] = event
    end
end

ns.On("ITEM_SEARCH_RESULTS_UPDATED", function(event, itemKey)
    noteKeyEvent(event)
    local id = type(itemKey) == "table" and num(itemKey.itemID)
    if id then answered(id) end
end, "shopping item results")

ns.On("COMMODITY_SEARCH_RESULTS_UPDATED", function(event, itemID)
    noteKeyEvent(event)
    answered(num(itemID))
end, "shopping commodity results")

ns.On("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", function(event) noteKeyEvent(event) end, "shopping key results")
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", function(event) noteKeyEvent(event) end, "shopping key results added")
ns.On("AUCTION_HOUSE_BROWSE_FAILURE", function(event) noteKeyEvent(event) end, "shopping key failure")

-- One press: queues one listing search per item on the list (each one
-- refreshes that item's lowest price). useKeys (Shift-click, the T26 test):
-- one SearchForItemKeys query for the whole list instead.
function Shopping.SearchAll(useKeys)
    if not ahOpen() or not ns.Scan.Enqueue then return false end
    local list = Shopping.GetList()
    if #list == 0 then return false end
    endSearch()
    S.skip = {}

    if useKeys and type(C_AuctionHouse.SearchForItemKeys) == "function" then
        -- UNVERIFIED (T26): the result event of SearchForItemKeys. Browse
        -- ignores browse results for a moment so its own list stays put.
        local keys = {}
        for _, r in ipairs(list) do
            local key = C_AuctionHouse.MakeItemKey(r.itemID)
            if type(key) == "table" then keys[#keys + 1] = key end
        end
        if #keys == 0 then return false end
        S.keys = { at = GetTime(), count = #keys, events = {}, queued = true }
        local k = S.keys
        ns.Scan.Enqueue(function()
            if not ahOpen() then return end
            k.at = GetTime()
            call(browse(), "QuietResults", KEYS_WATCH)
            local ok, err = pcall(C_AuctionHouse.SearchForItemKeys, keys, sorts())
            k.ok, k.err = ok, (not ok) and tostring(err) or nil
        end, "shopping key search")
        ns.Print("searching %d items in one query (test T26); /coffers probe shopping shows what came back.", #keys)
        return true
    end

    local run = { total = 0, done = 0, waiting = {}, handles = {} }
    S.search = run
    for _, r in ipairs(list) do
        local id = r.itemID
        if not run.waiting[id] then
            local h = ns.Scan.Enqueue(function()
                if not ahOpen() then return end
                local key = C_AuctionHouse.MakeItemKey(id)
                if type(key) == "table" then C_AuctionHouse.SendSearchQuery(key, sorts(), false) end
            end, "shopping search")
            if h then
                run.waiting[id] = true
                run.total = run.total + 1
                run.handles[#run.handles + 1] = h
            end
        end
    end
    if run.total == 0 then
        S.search = nil
        return false
    end
    armIdle()
    if refreshPanel then refreshPanel() end
    return true
end

---------------------------------------------------------------------------
-- Buy next
---------------------------------------------------------------------------

-- The item Buy next works on: the one it started, while it still needs
-- buying; else the first on the list that is not skipped.
local function currentRow()
    local list = Shopping.GetList()
    if S.current then
        local r = S.byID[S.current]
        if r and r.need > 0 and not S.skip[r.itemID] then return r end
        S.current = nil
    end
    for _, r in ipairs(list) do
        if r.need > 0 and not S.skip[r.itemID] then
            S.current = r.itemID
            return r
        end
    end
    return nil
end

-- One press. Call ONLY directly inside our button's click: Browse.ShopStep
-- makes at most one restricted call, right here in the press.
function Shopping.BuyNextClick()
    local B = browse()
    if not (B and B.ShopStep and B.ShopState) or not ahOpen() then return end
    local r = currentRow()
    if not r then return end
    local kind = B.ShopState(r.itemID, r.need, r.name)
    if kind == "none" then
        -- Nothing to buy there right now: move on to the next item.
        S.skip[r.itemID] = true
        S.current = nil
        local nextRow = currentRow()
        if nextRow then B.SelectItem(nextRow.itemID) end
    else
        B.ShopStep(r.itemID, r.need)
    end
    if refreshPanel then refreshPanel() end
end

---------------------------------------------------------------------------
-- Shop at the AH ("Buy missing" / "Shop at the AH")
---------------------------------------------------------------------------

-- Opens Browse on the shopping panel. Never buys. With the AH closed the
-- panel says to visit an auctioneer.
function Shopping.ShopAtAH()
    if Shopping.ClosePopover then Shopping.ClosePopover() end
    call(browse(), "ShowShopping", true)
    ns.OpenPage("browse")
    call(browse(), "ShowShopping", true)
    if refreshPanel then refreshPanel() end
end

---------------------------------------------------------------------------
-- Remove and "Clear list" buttons (the Browse panel and the popover)
---------------------------------------------------------------------------

local CLEAR_ASK_OVER = 3          -- more rows than this: "Clear list" asks for a second press
local CLEAR_ARM_TIME = 4          -- seconds the second press is waited for

local REMOVE_TIP = "Remove from the shopping list"
local REMOVE_BODY = "It stays off until the queue needs more of it, or you add it again. The queue keeps its recipes."

-- A press on "Clear list": with more than a few rows the first press only
-- asks ("Press again to clear N"); the second, within a few seconds, clears.
local function clearPress(b)
    local _, n = Shopping.Total()
    if n == 0 then return end
    local armed = b.esClearArmed and (GetTime() - b.esClearArmed) <= CLEAR_ARM_TIME
    if n > CLEAR_ASK_OVER and not armed then
        b.esClearArmed = GetTime()
        b:SetLabel("Press again to clear " .. n)
        local token = b.esClearArmed
        ns.After(CLEAR_ARM_TIME, function()
            if b.esClearArmed == token then
                b.esClearArmed = nil
                b:SetLabel("Clear list")
            end
        end, "shopping clear disarm")
        return
    end
    b.esClearArmed = nil
    b:SetLabel("Clear list")
    Shopping.ClearAll()
end

local function makeClearButton(parent, height)
    local b = UI.Button(parent, "Clear list", function(self) clearPress(self) end,
        { kind = "ghost", height = height, tooltip = "Clear list",
          tooltipBody = "Takes everything off the shopping list. The queue keeps its recipes; adding an item again brings it back. A long list asks for a second press." })
    return b
end

---------------------------------------------------------------------------
-- The Browse panel
---------------------------------------------------------------------------

local COLUMNS = {
    { key = "name", label = "Item", width = "fill", minWidth = 120 },
    { key = "need", label = "To buy", width = 52, justify = "RIGHT" },
    { key = "have", label = "You have", width = 64, justify = "RIGHT" },
    { key = "lowest", label = "Lowest", width = 84, minWidth = 72, justify = "RIGHT" },
    { key = "cost", label = "Cost", width = 84, minWidth = 72, justify = "RIGHT" },
    { key = "remove", label = "", width = 20 },
}
local COLUMN_OPTS = { padLeft = 10, padRight = 8, gap = 8 }
local ROW_HEIGHT = 34

local qualityColors = {}
local function qualityColor(q)
    if q == nil then return nil end
    local c = qualityColors[q]
    if not c and C_Item and C_Item.GetItemQualityColor then
        local r, g, b = C_Item.GetItemQualityColor(q)
        if r then
            c = { r = r, g = g, b = b, a = 1 }
            qualityColors[q] = c
        end
    end
    return c
end

local function rowNote(r)
    local parts = {}
    if r.fromQueue and r.manual then
        parts[1] = "Queue and added by you"
    elseif r.fromQueue then
        parts[1] = "For the queue"
    else
        parts[1] = "Added by you"
    end
    if S.skip[r.itemID] then parts[#parts + 1] = "none listed" end
    if S.search and S.search.waiting[r.itemID] then parts[#parts + 1] = "searching" end
    return table.concat(parts, MIDDOT)
end

function Shopping.BuildPanel(parent)
    if P then return P.frame end
    P = {}
    local f = UI.Panel(parent, { bg = "panel", border = "line" })
    f:Hide()
    P.frame = f

    -- Title, totals, the two buttons.
    P.title = UI.Text(f, "head", "text", { text = "Shopping list" })
    P.title:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -12)
    P.buy = UI.Button(f, "Buy next", function() Shopping.BuyNextClick() end, { kind = "primary", height = 26,
        tooltip = "Buy next", tooltipBody = "One press, one step: it looks the next item up, then buys its cheapest listing. Stackable items take two presses: one for the price, one to confirm." })
    P.buy:SetPoint("TOPRIGHT", f, "TOPRIGHT", -10, -8)
    P.search = UI.Button(f, "Search them all", function()
        Shopping.SearchAll(IsShiftKeyDown())
    end, { height = 26, tooltip = "Search them all",
           tooltipBody = "Looks up every item on the list in one go, one search each through the search queue." })
    P.search:SetPoint("RIGHT", P.buy, "LEFT", -6, 0)
    P.sum = UI.Text(f, "small", "textDim")
    P.sum:SetPoint("BOTTOMLEFT", P.title, "BOTTOMRIGHT", 10, 1)
    P.sum:SetPoint("RIGHT", P.search, "LEFT", -8, 0)
    P.status = UI.Text(f, "small", "text2", { wrap = false })
    P.status:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -40)
    P.status:SetPoint("RIGHT", f, "RIGHT", -12, 0)

    -- Table.
    local header = UI.HeaderRow(f, COLUMNS, nil, COLUMN_OPTS)
    header:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -60)
    header:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -60)

    local footer = CreateFrame("Frame", nil, f)
    footer:SetHeight(28)
    footer:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1)
    footer:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 1)
    local rule = UI.Divider(footer, false, "line")
    rule:SetPoint("TOPLEFT")
    rule:SetPoint("TOPRIGHT")
    P.clear = makeClearButton(footer, 22)
    P.clear:SetPoint("RIGHT", footer, "RIGHT", -6, 0)
    P.foot = UI.Text(footer, "small", "textDim", {
        text = "Bought items drop off the list. Press \195\151 or right-click an item to remove it." })
    P.foot:SetPoint("LEFT", footer, "LEFT", 10, 0)
    P.foot:SetPoint("RIGHT", P.clear, "LEFT", -10, 0)

    P.list = UI.ScrollList(f, {
        rowHeight = ROW_HEIGHT,
        selectable = true,
        keyOf = function(r) return r.itemID end,
        emptyTitle = "Nothing to buy",
        emptyText = "Queue recipes on the Crafting pages, or add what a recipe is missing from What to make.",
        createRow = function(row)
            local cell = CreateFrame("Frame", nil, row)
            cell:SetHeight(ROW_HEIGHT)
            row.esIcon = UI.ItemIcon(cell, 24)
            row.esIcon:SetPoint("LEFT", cell, "LEFT", 0, 0)
            row.esName = UI.Text(cell, "body", "text")
            row.esName:SetPoint("TOPLEFT", row.esIcon, "TOPRIGHT", 8, 1)
            row.esName:SetPoint("RIGHT", cell, "RIGHT", 0, 0)
            row.esNote = UI.Text(cell, "label", "textDim")
            row.esNote:SetPoint("BOTTOMLEFT", row.esIcon, "BOTTOMRIGHT", 8, -1)
            row.esNote:SetPoint("RIGHT", cell, "RIGHT", 0, 0)
            row.esRemove = UI.IconButton(row, "close", REMOVE_TIP, function(self)
                local item = self.esItemID
                if item then Shopping.Remove(item) end
            end, { glyph = true, size = 20, iconSize = 12, desc = REMOVE_BODY })
            row.esCells = {
                name = cell,
                need = UI.Text(row, "number", "text"),
                have = UI.Text(row, "number", "textDim"),
                lowest = UI.Money(row, "number", "text2"),
                cost = UI.Money(row, "number", "text"),
                remove = row.esRemove,
            }
            UI.PlaceColumns(row, COLUMNS, row.esCells, COLUMN_OPTS)
        end,
        updateRow = function(row, r)
            row.esIcon:SetItem(r.icon, r.quality)
            row.esName:SetText(r.name)
            UI.SetTextStyle(row.esName, nil, qualityColor(r.quality) or "text")
            row.esNote:SetText(rowNote(r))
            row.esCells.need:SetText(count(r.need))
            row.esCells.have:SetText(count(r.have))
            local low = call(ns.Prices, "GetLowest", r.itemID) -- first value only
            row.esCells.lowest:SetMoney(low)
            row.esCells.cost:SetMoney(r.cost)
            row.esRemove.esItemID = r.itemID
        end,
        onClick = function(r, _, mouseButton)
            if mouseButton == "RightButton" then
                Shopping.Remove(r.itemID)
                return
            end
            -- Buy next carries on from the item you picked.
            S.current = r.itemID
            S.skip[r.itemID] = nil
            call(browse(), "SelectItem", r.itemID)
            refreshPanel()
        end,
        onEnter = function(r, row)
            GameTooltip:SetOwner(row, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(r.itemID)
            local cr, cg, cb = Theme.Color("textDim")
            GameTooltip:AddLine("Right-click to remove it from the list.", cr, cg, cb)
            GameTooltip:Show()
        end,
        onLeave = function(_, row)
            if GameTooltip:GetOwner() == row then GameTooltip:Hide() end
        end,
    })
    P.list:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, 0)
    P.list:SetPoint("BOTTOMRIGHT", footer, "TOPRIGHT", 0, 0)

    UI.Script(f, "OnShow", function() refreshPanel() end, "shopping panel show")
    return f
end

refreshPanel = function()
    if not P or not P.frame:IsVisible() then return end
    local list = Shopping.GetList()
    local total, n = S.total, S.count
    P.sum:SetText(n == 0 and "" or ((n == 1 and "1 item" or (n .. " items")) .. MIDDOT .. UI.FormatMoney(total, { style = "plain" })))
    P.list:SetItems(list)

    local open = ahOpen()
    local run = S.search
    local r = currentRow()
    if r then P.list:SetSelected(r) end
    local B = browse()

    -- Search them all.
    if run then
        P.search:SetLabel("Searching...")
        P.search:Disable()
    else
        P.search:SetLabel("Search them all")
        P.search:SetEnabled(open and n > 0)
    end

    -- Buy next and the status line.
    local kind, text
    if not open then
        text = "Visit an auctioneer to buy them."
    elseif n == 0 then
        text = "Nothing to buy."
    elseif run then
        text = string.format("Searching %d of %d...", min(run.total, run.done + 1), run.total)
    elseif not r then
        text = "Nothing more is listed right now. Search them all to look again."
    elseif B and B.ShopState then
        kind, text = B.ShopState(r.itemID, r.need, r.name)
    end
    P.status:SetText(text or "")
    P.buy:SetLabel(kind == "none" and "Next item" or "Buy next")
    P.buy:SetEnabled(open and r ~= nil and kind ~= nil and kind ~= "closed" and kind ~= "busy" and kind ~= "lookup")

    P.clear:SetShown(n > 0)
    if n == 0 and P.clear.esClearArmed then
        P.clear.esClearArmed = nil
        P.clear:SetLabel("Clear list")
    end
end

---------------------------------------------------------------------------
-- The popover (craft pages: "Shopping list")
---------------------------------------------------------------------------

local function buildPopover()
    local f = UI.Panel(UIParent, { bg = "panel", border = "border" })
    f:SetFrameStrata("DIALOG")
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:EnableMouse(true)
    f:SetWidth(POP_WIDTH)
    f:Hide()

    f.esTitle = UI.Text(f, "head", "text", { text = "Shopping list" })
    f.esTitle:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -12)
    f.esSub = UI.Text(f, "small", "textDim")
    f.esSub:SetPoint("BOTTOMLEFT", f.esTitle, "BOTTOMRIGHT", 6, 1)
    f.esClose = UI.IconButton(f, "close", "Close shopping list", function() Shopping.ClosePopover() end,
        { glyph = true, size = 22, iconSize = 10 })
    f.esClose:SetPoint("TOPRIGHT", f, "TOPRIGHT", -8, -8)

    -- Column labels: Reagent | To buy | You have | Cost (70 / 70 / 84, gap 10),
    -- then each row's remove button (POP_X wide).
    local function colRight(parent, fs, rightOffset, width)
        fs:SetPoint("RIGHT", parent, "RIGHT", -rightOffset, 0)
        fs:SetWidth(width)
        fs:SetJustifyH("RIGHT")
    end
    local head = CreateFrame("Frame", nil, f)
    head:SetHeight(16)
    head:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -42)
    head:SetPoint("TOPRIGHT", f, "TOPRIGHT", -14, -42)
    local l1 = UI.Label(head, "Reagent")
    l1:SetPoint("LEFT")
    colRight(head, UI.Label(head, "Cost"), POP_X, 84)
    colRight(head, UI.Label(head, "You have"), POP_X + 94, 70)
    colRight(head, UI.Label(head, "To buy"), POP_X + 174, 70)
    f.esHead = head

    f.esRows = {}
    for i = 1, POP_ROWS do
        local r = CreateFrame("Frame", nil, f)
        r:SetHeight(26)
        r:SetPoint("TOPLEFT", head, "BOTTOMLEFT", 0, -4 - (i - 1) * 26)
        r:SetPoint("TOPRIGHT", head, "BOTTOMRIGHT", 0, -4 - (i - 1) * 26)
        local line = UI.Divider(r, false, "line")
        line:SetPoint("TOPLEFT")
        line:SetPoint("TOPRIGHT")
        r.esDot = UI.Dot(r, 7, "textDim")
        r.esDot:SetPoint("LEFT", r, "LEFT", 0, 0)
        r.esRemove = UI.IconButton(r, "close", REMOVE_TIP, function(self)
            local item = self.esItemID
            if item then Shopping.Remove(item) end
        end, { glyph = true, size = 18, iconSize = 12, desc = REMOVE_BODY })
        r.esRemove:SetPoint("RIGHT", r, "RIGHT", 0, 0)
        r.esCost = UI.Money(r, "number", "text")
        colRight(r, r.esCost, POP_X, 84)
        r.esHave = UI.Text(r, "number", "textDim")
        colRight(r, r.esHave, POP_X + 94, 70)
        r.esNeed = UI.Text(r, "number", "text")
        colRight(r, r.esNeed, POP_X + 174, 70)
        r.esName = UI.Text(r, "body", "text")
        r.esName:SetPoint("LEFT", r.esDot, "RIGHT", 7, 0)
        r.esName:SetPoint("RIGHT", r.esNeed, "LEFT", -10, 0)
        f.esRows[i] = r
    end
    f.esMore = UI.Text(f, "small", "textDim")
    f.esNone = UI.Text(f, "body", "good", { text = "You have everything the queue needs." })

    -- Copy box: the list as plain text, selected, ready for Ctrl+C.
    f.esCopy = UI.Input(f, { height = 26 * 3 })
    f.esCopy:SetMultiLine(true)
    f.esCopy:SetTextInsets(8, 8, 6, 6)
    f.esCopy:SetPoint("TOPLEFT", head, "BOTTOMLEFT", 0, -4)
    f.esCopy:SetPoint("TOPRIGHT", head, "BOTTOMRIGHT", 0, -4)
    f.esCopy:Hide()

    -- Footer.
    f.esFoot = CreateFrame("Frame", nil, f)
    f.esFoot:SetHeight(38)
    f.esFoot:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 14, 10)
    f.esFoot:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -14, 10)
    local footLine = UI.Divider(f.esFoot, false, "line")
    footLine:SetPoint("TOPLEFT")
    footLine:SetPoint("TOPRIGHT")
    f.esTotal = UI.Text(f.esFoot, "body", "text")
    f.esTotal:SetPoint("BOTTOMLEFT", f.esFoot, "BOTTOMLEFT", 0, 7)
    f.esShop = UI.Button(f.esFoot, "Shop at the AH", function() Shopping.ShopAtAH() end,
        { kind = "primary", height = 28, tooltip = "Shop at the AH",
          tooltipBody = "Opens the list on the Auction House's Browse page. Each buy there is one press." })
    f.esShop:SetPoint("BOTTOMRIGHT", f.esFoot, "BOTTOMRIGHT", 0, 0)
    f.esCopyBtn = UI.Button(f.esFoot, "Copy list", function()
        local box = f.esCopy
        if box:IsShown() then
            box:ClearFocus()
            box:Hide()
            Shopping.RefreshPopover()
            return
        end
        box:SetText(Shopping.CopyText())
        for _, r in ipairs(f.esRows) do r:Hide() end
        f.esMore:Hide()
        f.esNone:Hide()
        box:Show()
        box:SetFocus()
        box:HighlightText()
        f.esHint:Show()
    end, { height = 28, tooltip = "Copy list", tooltipBody = "Shows the list as text. Press Ctrl+C to copy it." })
    f.esCopyBtn:SetPoint("RIGHT", f.esShop, "LEFT", -8, 0)
    f.esHint = UI.Text(f.esFoot, "small", "textDim", { text = "Press Ctrl+C to copy" })
    f.esHint:SetPoint("RIGHT", f.esCopyBtn, "LEFT", -10, 0)
    f.esHint:Hide()
    f.esCompactNote = UI.Text(f.esFoot, "small", "textDim",
        { text = "Shows on the auction house when you next visit" })
    f.esCompactNote:SetWordWrap(false)
    f.esCompactNote:SetJustifyH("RIGHT")
    -- "Clear list": left of Copy list, or at the right edge in the
    -- profession window (no other buttons there); placed in RefreshPopover.
    f.esClear = makeClearButton(f.esFoot, 28)

    ns.AddUndo("hide shopping popover", function() f:Hide() end)
    return f
end

function Shopping.RefreshPopover()
    if not pop or not pop:IsShown() then return end
    local f = pop
    local list = Shopping.GetList()
    local allQueue = true
    for _, r in ipairs(list) do
        if not r.fromQueue then allQueue = false break end
    end
    f.esSub:SetText(allQueue and "\194\183 everything in the queue" or "\194\183 the queue and what you added")

    local copying = f.esCopy:IsShown()
    local shown = copying and 0 or min(#list, POP_ROWS)
    for i, row in ipairs(f.esRows) do
        local r = (not copying) and list[i]
        if r and i <= shown then
            row.esDot.esColor = r.crafter and crafterColor(r.crafter) or "textDim"
            row.esDot:SetVertexColor(Theme.Color(row.esDot.esColor))
            row.esName:SetText(r.name)
            row.esNeed:SetText(count(r.need))
            row.esHave:SetText(count(r.have))
            row.esCost:SetMoney(r.cost)
            row.esRemove.esItemID = r.itemID
            row:Show()
        else
            row:Hide()
        end
    end

    local y = 42 + 16 + 4
    local bodyH
    if copying then
        bodyH = f.esCopy:GetHeight()
    elseif #list == 0 then
        bodyH = 24
    else
        bodyH = shown * 26
    end
    f.esMore:ClearAllPoints()
    f.esNone:ClearAllPoints()
    f.esMore:SetShown(not copying and #list > POP_ROWS)
    if #list > POP_ROWS and not copying then
        f.esMore:SetText("+" .. (#list - POP_ROWS) .. " more" .. ((f.esCompact) and "" or " on the Browse page"))
        f.esMore:SetPoint("TOPLEFT", f.esHead, "BOTTOMLEFT", 0, -4 - bodyH - 4)
        bodyH = bodyH + 22
    end
    f.esNone:SetShown(not copying and #list == 0)
    if #list == 0 then
        f.esNone:SetPoint("TOPLEFT", f.esHead, "BOTTOMLEFT", 0, -8)
    end

    f.esTotal:SetText("Total " .. UI.FormatMoney(S.total, { style = "plain" }))
    local compact = f.esCompact
    f.esShop:SetShown(not compact)
    f.esCopyBtn:SetShown(not compact)
    f.esHint:SetShown(copying and not compact)
    f.esCompactNote:SetShown(compact and true or false)
    f.esShop:SetEnabled(#list > 0)
    f.esCopyBtn:SetEnabled(#list > 0)
    -- Clear list, and the compact note beside it.
    local clear = f.esClear
    local showClear = #list > 0 and not copying
    clear:ClearAllPoints()
    clear:SetShown(showClear)
    f.esCompactNote:ClearAllPoints()
    if compact then
        clear:SetPoint("BOTTOMRIGHT", f.esFoot, "BOTTOMRIGHT", 0, 0)
        if showClear then
            f.esCompactNote:SetPoint("BOTTOMRIGHT", clear, "BOTTOMLEFT", -10, 9)
        else
            f.esCompactNote:SetPoint("BOTTOMRIGHT", f.esFoot, "BOTTOMRIGHT", 0, 9)
        end
        -- Never over the total: the note is cut short instead.
        f.esCompactNote:SetPoint("BOTTOMLEFT", f.esTotal, "BOTTOMRIGHT", 10, 2)
    else
        clear:SetPoint("RIGHT", f.esCopyBtn, "LEFT", -8, 0)
    end
    if #list == 0 and clear.esClearArmed then
        clear.esClearArmed = nil
        clear:SetLabel("Clear list")
    end
    f:SetHeight(y + bodyH + 8 + 38 + 10)
end

-- Opens (or closes, when open for the same anchor) the shopping popover
-- above anchor. opts: { compact = true (the profession window: no buttons,
-- a note instead), width, below = true (open under the anchor) }.
function Shopping.TogglePopover(anchor, opts)
    opts = opts or {}
    if type(anchor) ~= "table" or not anchor.GetObjectType then return end
    if pop and pop:IsShown() and pop.esAnchor == anchor then
        Shopping.ClosePopover()
        return
    end
    if not pop then pop = buildPopover() end
    pop.esAnchor = anchor
    pop.esCompact = opts.compact and true or false
    pop.esCopy:ClearFocus()
    pop.esCopy:Hide()
    pop:SetWidth(tonumber(opts.width) or POP_WIDTH)
    pop:ClearAllPoints()
    if opts.below then
        pop:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -6)
    else
        pop:SetPoint("BOTTOMLEFT", anchor, "TOPLEFT", 0, 6)
    end
    if not anchor.esShopPopHooked then
        anchor.esShopPopHooked = true
        ns.HookScript(anchor, "OnHide", function(self)
            if pop and pop.esAnchor == self then Shopping.ClosePopover() end
        end, "shopping popover anchor hide")
    end
    pop:Show()
    Shopping.RefreshPopover()
end

function Shopping.ClosePopover()
    if not pop then return end
    pop.esCopy:ClearFocus()
    pop:Hide()
    pop.esAnchor = nil
end

function Shopping.IsPopoverOpenFor(anchor)
    return pop ~= nil and pop:IsShown() and pop.esAnchor == anchor
end

---------------------------------------------------------------------------
-- The sidebar card (Auction House pages)
---------------------------------------------------------------------------

refreshCard = function()
    if not card or not card:IsVisible() then return end
    local total, n = Shopping.Total()
    if n == 0 then
        card.esOpen:SetLabel("Nothing to buy")
    else
        card.esOpen:SetLabel((n == 1 and "1 item" or (n .. " items")) .. MIDDOT .. UI.FormatMoney(total, { style = "plain", goldOnly = true }))
    end
    card.esOpen:SetEnabled(n > 0)
    card.esSearch:SetEnabled(ahOpen() and n > 0 and S.search == nil)
end

Window.RegisterSidebar("shopping", {
    order = 50,
    pages = { browse = true, sell = true, auctions = true },
    build = function(parent)
        local c = UI.Panel(parent, { bg = "panel", border = "line" })
        c:SetHeight(86)
        local label = UI.Label(c, "Shopping list")
        label:SetPoint("TOPLEFT", c, "TOPLEFT", 10, -9)
        c.esOpen = UI.Button(c, "Nothing to buy", function() Shopping.ShopAtAH() end, { width = 100, height = 24,
            tooltip = "Shopping list", tooltipBody = "Opens the list on the Browse page." })
        c.esLabel = label
        c.esSearch = UI.Button(c, "Search them all", function()
            Shopping.ShopAtAH()
            Shopping.SearchAll(IsShiftKeyDown())
        end, { kind = "ghost", width = 100, height = 22, tooltip = "Search them all in one go",
               tooltipBody = "Looks up every item on the list, one search each through the search queue. Works at the auction house." })
        c.esSearch:SetPoint("TOPLEFT", c.esOpen, "BOTTOMLEFT", 0, -4)
        c.esSearch:SetPoint("TOPRIGHT", c.esOpen, "BOTTOMRIGHT", 0, -4)
        UI.Script(c, "OnShow", function() refreshCard() end, "shopping card show")
        card = c
        layoutCard()
        refreshCard()
        return c
    end,
})

-- The buttons sit under the label and the card's height follows them (the
-- font size is a setting): never higher or shorter than at the usual sizes.
layoutCard = function()
    if not card then return end
    local y = math.max(26, math.ceil(9 + (card.esLabel:GetStringHeight() or 0) + 6))
    card.esOpen:ClearAllPoints()
    card.esOpen:SetPoint("TOPLEFT", card, "TOPLEFT", 8, -y)
    card.esOpen:SetPoint("TOPRIGHT", card, "TOPRIGHT", -8, -y)
    card:SetHeight(y + 24 + 4 + 22 + 10)
end
ns.Listen("ThemeChanged", function() layoutCard() end, "shopping card theme")

---------------------------------------------------------------------------
-- Signals
---------------------------------------------------------------------------

local function refreshAll()
    refreshPanel()
    refreshCard()
    Shopping.RefreshPopover()
end

ns.Listen("ShoppingChanged", refreshAll, "shopping refresh")
ns.Listen("CraftQueueChanged", changedLater, "shopping queue")
ns.Listen("InventoryChanged", changedLater, "shopping inventory")
ns.Listen("CraftCostsChanged", changedLater, "shopping costs")
ns.Listen("MarketChanged", changedLater, "shopping market")
ns.Listen("DataReady", function() S.dirty = true; S.failed = {} end, "shopping data")
ns.Listen("BrowseBuyUpdated", function() refreshPanel() end, "shopping buy state")
ns.Listen("PricesUpdated", function()
    if not (P and P.frame:IsVisible()) then return end
    ns.Debounce("shopping prices", 0.5, function()
        if P and P.frame:IsVisible() then P.list:Refresh() end
    end, "shopping prices")
end, "shopping prices")

ns.Listen("AHOpened", function()
    S.skip, S.current = {}, nil
    S.failed = {}
    refreshAll()
end, "shopping ah opened")

ns.Listen("AHClosed", function()
    endSearch()
    S.current = nil
    refreshAll()
end, "shopping ah closed")

---------------------------------------------------------------------------
-- Probe (read-only): T26 and the list
---------------------------------------------------------------------------

ns.Probe.Register("shopping", function(add)
    local total, n = Shopping.Total()
    local s = shop()
    local manual = 0
    if s then for _ in pairs(s.items) do manual = manual + 1 end end
    local Queue = craft("Queue")
    local q = Queue and type(Queue.Get) == "function" and Queue.Get() or nil
    add("list: %d items, total %s copper; added by hand: %d; craft queue entries: %s; cost module: %s",
        n, tostring(total), manual, q and tostring(#q) or "n/a", tostring(craft("Cost") ~= nil))
    local pend = 0
    for _ in pairs(S.pending) do pend = pend + 1 end
    add("bought, waiting to arrive: %d; skipped this visit: %d; current: %s", pend,
        (function() local k = 0 for _ in pairs(S.skip) do k = k + 1 end return k end)(), tostring(S.current))
    local dropped = 0
    for _ in pairs(S.dropped) do dropped = dropped + 1 end
    add("taken off the list this session (queue part hidden): %d", dropped)
    if S.search then
        add("search run: %d of %d answered", S.search.done, S.search.total)
    end
    add("SearchForItemKeys present: %s (T26)", tostring(C_AuctionHouse ~= nil and type(C_AuctionHouse.SearchForItemKeys) == "function"))
    local k = S.keys
    if k then
        add("last key search: %d keys, %s s ago, call ok %s%s; events after it: %s (T26)", k.count,
            tostring(floor(GetTime() - k.at)), tostring(k.ok), k.err and (" (" .. k.err .. ")") or "",
            #k.events > 0 and table.concat(k.events, ", ") or "none")
    else
        add("no key search yet: Shift-click Search them all at the AH, then run this probe (T26)")
    end
end)
