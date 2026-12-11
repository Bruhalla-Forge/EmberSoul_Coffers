-- EmberSoul Coffers: inventory snapshots (GPL-3.0, see Core.lua).
--
-- Keeps a count of every item in this character's bags and bank, and saves
-- it per character (chars[charKey].inv), so tooltips and the AH pages can
-- say "you own" across bags, bank and alts.
--   * Bags: read on login, on setup and on BAG_UPDATE_DELAYED (debounced).
--   * Bank: read only while the bank is open (BANKFRAME_OPENED, then bag and
--     bank-slot changes until BANKFRAME_CLOSED). The saved copy is used after.
--   * Writes to saved data only when ns.Data.CanWrite(); before setup the
--     counts live in memory only.
--
-- Public (contract 8.2): Inv.GetOwned(itemID), Inv.BagSlots().
-- Extras: Inv.Refresh(), Inv.BankOpen(), Inv.GetOwnedSet().
-- Signal: InventoryChanged(charKey).

local ADDON, ns = ...
local Inv = ns.Inv
local Data = ns.Data

-- Live counts for this character (always kept, even before setup).
local live = {
    bags = {},        -- [itemID] = count
    bank = nil,       -- [itemID] = count, nil until the bank was read this session
    bankAt = 0,       -- time() of the live bank read
    slots = {},       -- array of bag slots for Sell / Repost (see Inv.BagSlots)
}
local bankOpen = false
local ownedSet = nil  -- cache for the prune keep check, rebuilt on demand

-- Bags 0..4 plus the reagent bag. NUM_TOTAL_EQUIPPED_BAG_SLOTS is set in
-- Blizzard_FrameXMLBase/Constants.lua:170 (5 on Mainline clients).
local function lastBagIndex()
    return tonumber(NUM_TOTAL_EQUIPPED_BAG_SLOTS) or 5
end

---------------------------------------------------------------------------
-- Reading containers. C_Container.GetContainerNumSlots and
-- GetContainerItemInfo (ContainerDocumentation.lua:313, 192). Values pass
-- ns.IsSecret before use; a secret slot is skipped.
---------------------------------------------------------------------------

-- Adds every slot of one container to counts. slots (optional) collects
-- the slot rows for Inv.BagSlots. Returns the container's slot count (0 if
-- it could not be read).
local function readContainer(bag, counts, slots)
    local n = C_Container.GetContainerNumSlots(bag)
    if ns.IsSecret(n) or type(n) ~= "number" then return 0 end
    for slot = 1, n do
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info then
            local itemID, count = info.itemID, info.stackCount
            if not ns.AnySecret(itemID, count) and itemID and count then
                counts[itemID] = (counts[itemID] or 0) + count
                if slots then
                    local link = info.hyperlink
                    if ns.IsSecret(link) then link = nil end
                    local quality = info.quality
                    if ns.IsSecret(quality) then quality = nil end
                    local icon = info.iconFileID
                    if ns.IsSecret(icon) then icon = nil end
                    local bound, locked = info.isBound, info.isLocked
                    if ns.IsSecret(bound) then bound = nil end
                    if ns.IsSecret(locked) then locked = nil end
                    slots[#slots + 1] = {
                        bag = bag, slot = slot, itemID = itemID, count = count,
                        link = link, quality = quality, icon = icon,
                        bound = (bound == true) or nil,
                        locked = (locked == true) or nil,
                    }
                end
            end
        end
    end
    return n
end

-- The containers that make up this character's bank.
-- Forever's bank frame reads the purchased tabs of Enum.BankType.Character
-- with C_Bank.FetchPurchasedBankTabData (Camelot/BankFrame.lua:91-99); each
-- tab's ID is a container index. UNVERIFIED (T12): which bank types Forever
-- enables. Fallback: the character bank tab indexes of Enum.BagIndex.
local function bankContainers()
    local list = {}
    local ok, tabs = pcall(function()
        if C_Bank and C_Bank.FetchPurchasedBankTabData and Enum.BankType then
            return C_Bank.FetchPurchasedBankTabData(Enum.BankType.Character)
        end
    end)
    if ok and type(tabs) == "table" and #tabs > 0 then
        for _, tab in ipairs(tabs) do
            if type(tab) == "table" and type(tab.ID) == "number" then list[#list + 1] = tab.ID end
        end
    end
    if #list == 0 and Enum.BagIndex and Enum.BagIndex.CharacterBankTab_1 then
        for i = 1, 9 do
            local id = Enum.BagIndex["CharacterBankTab_" .. i]
            if id then list[#list + 1] = id end
        end
    end
    return list
end

---------------------------------------------------------------------------
-- Saving
---------------------------------------------------------------------------

-- This character's saved inv table (created on demand), or nil before setup.
local function savedInv()
    if not Data.CanWrite() then return nil end
    local c = Data.Char(true)
    if not c then return nil end
    if type(c.inv) ~= "table" then c.inv = {} end
    local inv = c.inv
    if type(inv.bags) ~= "table" then inv.bags = {} end
    if type(inv.bank) ~= "table" then inv.bank = {} end
    if type(inv.bankAt) ~= "number" then inv.bankAt = 0 end
    return inv
end

local function copyCounts(src)
    local out = {}
    for id, n in pairs(src) do out[id] = n end
    return out
end

local function changed()
    ownedSet = nil
    ns.Fire("InventoryChanged", Data.CharKey())
end

---------------------------------------------------------------------------
-- Snapshots
---------------------------------------------------------------------------

local function snapshotBags()
    local counts, slots = {}, {}
    for bag = 0, lastBagIndex() do
        readContainer(bag, counts, slots)
    end
    live.bags = counts
    live.slots = slots
    local inv = savedInv()
    if inv then inv.bags = copyCounts(counts) end
end

local function snapshotBank()
    if not bankOpen then return end
    local counts, slotsSeen = {}, 0
    for _, bag in ipairs(bankContainers()) do
        slotsSeen = slotsSeen + readContainer(bag, counts, nil)
    end
    -- No bank container reported any slots (tabs not ready yet, or the bank
    -- already gone): keep the last good read instead of saving an empty bank.
    if slotsSeen == 0 then return end
    live.bank = counts
    live.bankAt = time()
    local inv = savedInv()
    if inv then
        inv.bank = copyCounts(counts)
        inv.bankAt = live.bankAt
    end
end

-- Re-reads bags (and the bank if it is open) now.
function Inv.Refresh()
    snapshotBags()
    snapshotBank()
    changed()
end

local function refreshSoon()
    ns.Debounce("inventory", 0.3, Inv.Refresh, "inventory refresh")
end

-- True while the bank window is open (its contents are readable).
function Inv.BankOpen()
    return bankOpen
end

---------------------------------------------------------------------------
-- Queries
---------------------------------------------------------------------------

-- Bank count for this character: the live read, else the saved one, else
-- the game's own cached count (GetItemCount with includeBank minus bags;
-- ItemDocumentation.lua:450, five flags in this build; T12).
local function myBankCount(itemID)
    if live.bank then return live.bank[itemID] or 0 end
    local c = Data.Char(false)
    local inv = c and c.inv
    if inv and type(inv.bank) == "table" and (inv.bankAt or 0) > 0 then
        return inv.bank[itemID] or 0
    end
    if C_Item and C_Item.GetItemCount then
        local ok, withBank, bagsOnly = pcall(function()
            return C_Item.GetItemCount(itemID, true, false, true, false), C_Item.GetItemCount(itemID, false, false, false, false)
        end)
        if ok and type(withBank) == "number" and type(bagsOnly) == "number"
            and not ns.AnySecret(withBank, bagsOnly) and withBank > bagsOnly then
            return withBank - bagsOnly
        end
    end
    return 0
end

-- Total owned and where:
--   total, { bags = n, bank = n, alts = { [charKey] = n } }
-- Alts count only characters on the same market (they can trade by mail).
function Inv.GetOwned(itemID)
    itemID = tonumber(itemID)
    local detail = { bags = 0, bank = 0, alts = {} }
    if not itemID then return 0, detail end
    detail.bags = live.bags[itemID] or 0
    detail.bank = myBankCount(itemID)
    local total = detail.bags + detail.bank
    local db = Data.db
    if db and type(db.chars) == "table" then
        local me, market = Data.CharKey(), Data.MarketKey()
        for key, c in pairs(db.chars) do
            if key ~= me and type(c) == "table" and type(c.inv) == "table"
                and (c.market == nil or market == nil or c.market == market) then
                local n = 0
                if type(c.inv.bags) == "table" then n = n + (c.inv.bags[itemID] or 0) end
                if type(c.inv.bank) == "table" then n = n + (c.inv.bank[itemID] or 0) end
                if n > 0 then
                    detail.alts[key] = n
                    total = total + n
                end
            end
        end
    end
    return total, detail
end

-- This character's bag slots: array of
-- { bag, slot, itemID, count, link, quality, icon, bound, locked }.
-- A fresh copy of the array (rows are shared; do not modify them).
function Inv.BagSlots()
    local out = {}
    for i = 1, #live.slots do out[i] = live.slots[i] end
    return out
end

-- Set of every itemID owned by any character: { [itemID] = true }. Cached
-- until the next InventoryChanged.
function Inv.GetOwnedSet()
    if ownedSet then return ownedSet end
    local set = {}
    for id in pairs(live.bags) do set[id] = true end
    if live.bank then for id in pairs(live.bank) do set[id] = true end end
    local db = Data.db
    if db and type(db.chars) == "table" then
        for _, c in pairs(db.chars) do
            local inv = type(c) == "table" and c.inv
            if type(inv) == "table" then
                if type(inv.bags) == "table" then for id in pairs(inv.bags) do set[id] = true end end
                if type(inv.bank) == "table" then for id in pairs(inv.bank) do set[id] = true end end
            end
        end
    end
    ownedSet = set
    return set
end

-- Pruning keeps the price history of anything a character owns.
Data.AddKeepCheck(function(itemID)
    return Inv.GetOwnedSet()[itemID] == true
end)

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

ns.Listen("PlayerReady", function()
    Inv.Refresh()
end, "inventory login")

-- Setup finished (or the market moved the char key): save what we hold.
ns.Listen("SetupDone", function() Inv.Refresh() end, "inventory setup")
ns.Listen("MarketChanged", function() ownedSet = nil end, "inventory market")

ns.On("BAG_UPDATE_DELAYED", function() refreshSoon() end, "inventory bags")

ns.On("BANKFRAME_OPENED", function()
    bankOpen = true
    refreshSoon()
end, "inventory bank open")

-- Read the bank once more before closing: a deposit made just before Escape
-- may still be waiting in the debounced refresh.
ns.On("BANKFRAME_CLOSED", function()
    if bankOpen then
        snapshotBank()
        snapshotBags()
        changed()
    end
    bankOpen = false
end, "inventory bank close")

-- Bank slot changes while it is open (BankDocumentation.lua:414).
ns.On("PLAYERBANKSLOTS_CHANGED", function()
    if bankOpen then refreshSoon() end
end, "inventory bank slots")

---------------------------------------------------------------------------
-- Probe (T12)
---------------------------------------------------------------------------

ns.Probe.Register("inventory", function(add)
    local bagItems, slots = 0, #live.slots
    for _ in pairs(live.bags) do bagItems = bagItems + 1 end
    add("bags 0-%d: %d slots used, %d different items", lastBagIndex(), slots, bagItems)
    local bankItems = 0
    if live.bank then for _ in pairs(live.bank) do bankItems = bankItems + 1 end end
    local c = Data.Char(false)
    local savedAt = c and c.inv and c.inv.bankAt or 0
    add("bank open: %s, read this session: %s (%d items), saved bank read: %s (T12)",
        tostring(bankOpen), tostring(live.bank ~= nil), bankItems,
        savedAt > 0 and date("%Y-%m-%d %H:%M", savedAt) or "never")
    -- Bank types and tabs (read-only calls).
    local ok, err = pcall(function()
        if not C_Bank then return add("C_Bank: missing (T12)") end
        local types = C_Bank.FetchViewableBankTypes and C_Bank.FetchViewableBankTypes()
        local names = {}
        if type(types) == "table" then for _, t in ipairs(types) do names[#names + 1] = tostring(t) end end
        add("viewable bank types: {%s} (Character=%s, Account=%s) (T12)", table.concat(names, ","),
            tostring(Enum.BankType and Enum.BankType.Character), tostring(Enum.BankType and Enum.BankType.Account))
        if Enum.BankType then
            for _, bt in ipairs({ Enum.BankType.Character, Enum.BankType.Account }) do
                local tabs = C_Bank.FetchPurchasedBankTabData(bt)
                local ids = {}
                if type(tabs) == "table" then
                    for _, tab in ipairs(tabs) do
                        ids[#ids + 1] = tostring(tab.ID) .. ":" .. tostring(C_Container.GetContainerNumSlots(tab.ID))
                    end
                end
                add("bank type %s purchased tabs (id:slots): {%s} (T12)", tostring(bt), table.concat(ids, ", "))
            end
        end
    end)
    if not ok then add("bank probe error: %s", tostring(err)) end
    -- Enum.BagIndex.Characterbanktab (-2, BagIndexConstantsDocumentation.lua:26)
    -- is used as a container by Camelot/BankFrame.lua; we do not read it yet.
    local ok3, mainSlots = pcall(function()
        local idx = Enum.BagIndex and Enum.BagIndex.Characterbanktab
        if idx then return C_Container.GetContainerNumSlots(idx) end
    end)
    add("Characterbanktab (-2) slots: %s (T12: read it too if > 0)",
        ok3 and tostring(mainSlots) or ("error " .. tostring(mainSlots)))
    local list = {}
    for _, id in ipairs(bankContainers()) do list[#list + 1] = tostring(id) end
    add("bank containers we read: {%s}", table.concat(list, ","))
    -- GetItemCount flags on the first bag item.
    local first = live.slots[1]
    if first then
        local ok2, a, b, d, e = pcall(function()
            return C_Item.GetItemCount(first.itemID), C_Item.GetItemCount(first.itemID, true),
                C_Item.GetItemCount(first.itemID, true, false, true),
                C_Item.GetItemCount(first.itemID, true, false, true, true)
        end)
        if ok2 then
            add("GetItemCount(%d): plain %s, +bank %s, +reagent bank %s, +account bank %s (T12)",
                first.itemID, tostring(a), tostring(b), tostring(d), tostring(e))
        else
            add("GetItemCount error: %s", tostring(a))
        end
    end
    local alts = 0
    local db = Data.db
    if db then
        for key, ch in pairs(db.chars) do
            if key ~= Data.CharKey() and type(ch) == "table" and type(ch.inv) == "table" then alts = alts + 1 end
        end
    end
    add("alts with saved inventory: %d", alts)
end)
