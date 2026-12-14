-- EmberSoul Coffers: Auction House takeover (GPL-3.0, see Core.lua).
--
-- Who runs the AH window is a setting (owners.ah): "coffers", "daylight" or
-- "blizzard". When it is ours, Blizzard's AuctionHouseFrame is "parked": it
-- stays shown (its OnHide closes the AH session, AHF:448-458), but it is
-- see-through, takes no mouse and is shrunk to a dot, and our window opens on
-- the AH pages instead. Parking and unparking only happen out of combat.
--
-- Rules kept here:
--   * We never park while DaylightUI's AH module is loaded (one chat line).
--   * Nothing is parked before Welcome is finished (no owner chosen yet).
--   * If combat is on when the AH opens, Blizzard's window is left alone.
--   * Every park records an undo, so the fail-safe hands the frame back.
--   * Closing our window closes the AH (C_AuctionHouse.CloseAuctionHouse);
--     AUCTION_HOUSE_CLOSED closes our AH view and unparks.
--   * When the owner is Blizzard, a small scan bar sits under its window.
--
-- API (contract 8.4): ns.AH.IsOpen(), ns.AH.Owner(), ns.AH.IsParked(),
-- ns.AH.DaylightActive(). Signals: AHOpened(), AHClosed(), OwnerChanged("ah", owner),
-- AHFrameHidden() (Blizzard's AuctionHouseFrame hid, whoever owns the visit).

local ADDON, ns = ...
local AH = ns.AH
local Data, UI, Theme, Window = ns.Data, ns.UI, ns.Theme, ns.Window

AH.Takeover = AH.Takeover or {}
local Takeover = AH.Takeover

local BLIZZARD_AH = "Blizzard_AuctionHouseUI"
local DAYLIGHT_AH = "DaylightUI_AuctionHouse"
local AH_PAGES = { browse = true, sell = true, auctions = true }

-- Parked scale. A see-through frame still takes clicks on its children, so
-- the frame is also shrunk: whatever the panel manager does with its
-- position, it covers a few pixels at most. UNVERIFIED (T2).
local PARK_SCALE = 0.01

local state = {
    open = false,          -- between AUCTION_HOUSE_SHOW and _CLOSED
    decided = false,       -- the owner for this visit has been decided
    ours = false,          -- we run this visit (Blizzard's frame is parked)
    parked = false,
    undo = nil,            -- ns.AddUndo handle while parked
    savedScale = nil,
    hooked = false,        -- our OnShow/OnHide hooks are on AuctionHouseFrame
    lastPage = "browse",   -- last AH page shown in our window
    daylightNoted = false, -- the DaylightUI line was printed this session
}

-- Small helper: call a function on another module if it exists yet.
local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

---------------------------------------------------------------------------
-- Public state
---------------------------------------------------------------------------

function AH.IsOpen() return state.open end
function AH.IsParked() return state.parked end

-- DaylightUI's AH module (DaylightUI_AuctionHouse) is loaded. It parks the
-- same frame, so we never park while it is on.
function AH.DaylightActive()
    if not (C_AddOns and C_AddOns.IsAddOnLoaded) then return false end
    return C_AddOns.IsAddOnLoaded(DAYLIGHT_AH) and true or false
end

-- The effective owner after the setup and DaylightUI checks.
function AH.Owner()
    local db = Data.db
    if not (db and db.setup and db.setup.done) then return "blizzard" end
    local want = Data.Get("owners.ah") or "coffers"
    if want == "coffers" or want == "daylight" then
        if AH.DaylightActive() then return "daylight" end
        -- "daylight" picked but its module is gone: hand the AH to the game.
        if want == "daylight" then return "blizzard" end
        return "coffers"
    end
    return "blizzard"
end

-- The owner the player picked (before the DaylightUI check).
local function wanted()
    if not (Data.db and Data.db.setup and Data.db.setup.done) then return nil end
    return Data.Get("owners.ah") or "coffers"
end

---------------------------------------------------------------------------
-- Parking
---------------------------------------------------------------------------

local function host() return AuctionHouseFrame end

-- Hands the frame back. Used by the normal path and by the fail-safe undo,
-- so it is plain code (the undo runs it after we are off).
local function restoreFrame()
    state.parked = false
    local f = host()
    if not f then return end
    f:SetScale(state.savedScale or 1)
    f:SetAlpha(1)
    f:EnableMouse(true)
end

-- Re-applies the parked look (after every Show).
local function applyParked()
    local f = host()
    if not f then return end
    f:SetAlpha(0)
    f:EnableMouse(false)
    if f:GetScale() ~= PARK_SCALE then f:SetScale(PARK_SCALE) end
end

-- The panel manager keeps the AH's right edge (layout RIGHT_OFFSET) from
-- its last layout, which ran before we parked (or unparked) the frame; a
-- profession opening beside the AH is checked against it first
-- (CanShowRightUIPanel). Lays the panels out again with Blizzard's own
-- UpdateUIPanelPositions (UIParentPanelManager.lua:1192, the same path as
-- ShowUIPanel), so the stored edge follows the AH's size now. A frame
-- later (never inside the panel manager's own show or hide), out of
-- combat, only while the AH holds the doublewide slot. UNVERIFIED (in game).
local function relayout()
    ns.After(0, function()
        if InCombatLockdown() or type(UpdateUIPanelPositions) ~= "function" then return end
        local f = host()
        if not (f and f:IsShown()) then return end
        if type(GetUIPanel) == "function" and GetUIPanel("doublewide") ~= f then return end
        UpdateUIPanelPositions(f)
    end, "AH panel layout")
end

-- Parks out of combat only. Safe to call again while parked.
local function park()
    local f = host()
    if not f or InCombatLockdown() then return end
    if state.parked then
        applyParked()
        return
    end
    state.savedScale = f:GetScale()
    if not state.savedScale or state.savedScale <= PARK_SCALE then state.savedScale = 1 end
    applyParked()
    state.parked = true
    state.undo = ns.AddUndo("unpark AuctionHouseFrame", restoreFrame, true)
    relayout()
end

-- Unparks now, or after combat (keyed "ah park", so a newer unpark replaces
-- a queued one). If the AH was opened again in the fight and we kept it, the
-- queued unpark does nothing: that visit's close unparks instead.
local function unpark()
    ns.AfterCombat(function()
        if not state.parked or (state.open and state.ours) then return end
        ns.RemoveUndo(state.undo)
        state.undo = nil
        restoreFrame()
        relayout()   -- still up (owner switched mid-visit): its full width again
    end, "ah park", "AH unpark")
end

---------------------------------------------------------------------------
-- Scan bar under Blizzard's window (owner "blizzard")
---------------------------------------------------------------------------

local bar, barTicker

local function minutesText(seconds)
    local m = math.floor((seconds or 0) / 60 + 0.5)
    if m < 1 then return "less than a minute" end
    if m == 1 then return "1 min" end
    return m .. " min"
end

local function refreshBar()
    if not bar or not bar:IsShown() then return end
    local Scan, Prices = ns.Scan, ns.Prices
    if call(Scan, "IsRunning") then
        bar.esText:SetText("Full scan running...")
        bar.esProgress:Show()
        bar.esButton:SetLabel("Cancel")
        bar.esButton:SetKind("normal")
        bar.esButton:Enable()
        return
    end
    bar.esProgress:Hide()
    local age = call(Prices, "ScanAge")
    if age and not ns.IsSecret(age) then
        bar.esText:SetText("Prices from " .. minutesText(age) .. " ago")
    else
        bar.esText:SetText("No full scan yet")
    end
    local ok, left = call(Scan, "CanFullScan")
    bar.esButton:SetKind("primary")
    if ok then
        bar.esButton:SetLabel("Full scan")
        bar.esButton:Enable()
    else
        bar.esButton:SetLabel(left and ("Ready in " .. minutesText(left)) or "Full scan")
        bar.esButton:Disable()
    end
end

local function buildBar()
    bar = UI.Panel(UIParent, { bg = "panel", border = "border" })
    bar:SetSize(400, 34)
    bar:SetClampedToScreen(true)
    bar:EnableMouse(true)
    bar:Hide()
    bar.esEmblem = bar:CreateTexture(nil, "ARTWORK")
    bar.esEmblem:SetSize(20, 20)
    bar.esEmblem:SetPoint("LEFT", bar, "LEFT", 8, 0)
    Theme.Register(bar.esEmblem, function(tex) Theme.SetEmblem(tex) end)
    bar.esButton = UI.Button(bar, "Full scan", function()
        if call(ns.Scan, "IsRunning") then
            call(ns.Scan, "Cancel")
        else
            call(ns.Scan, "StartFull")   -- from this click only
        end
        refreshBar()
    end, { kind = "primary", height = 24, tooltip = "Full scan",
           tooltipBody = "Reads every auction once to update your prices. The game allows it about every 15 minutes." })
    bar.esButton:SetPoint("RIGHT", bar, "RIGHT", -6, 0)
    bar.esText = UI.Text(bar, "small", "text2")
    bar.esText:SetPoint("LEFT", bar.esEmblem, "RIGHT", 8, 0)
    bar.esText:SetPoint("RIGHT", bar.esButton, "LEFT", -8, 0)
    bar.esProgress = UI.ProgressBar(bar, { height = 4 })
    bar.esProgress:Hide()
    -- The progress strip stays between the bar's rounded bottom corners.
    local function placeProgress()
        bar.esBd:Relayout()
        local inset = math.max(1, UI.GetRadius(bar))
        bar.esProgress:ClearAllPoints()
        bar.esProgress:SetPoint("BOTTOMLEFT", bar, "BOTTOMLEFT", inset, 1)
        bar.esProgress:SetPoint("BOTTOMRIGHT", bar, "BOTTOMRIGHT", -inset, 1)
    end
    -- Keyed on its own table: bar and esProgress keep their own paints.
    bar.esPlacer = {}
    Theme.Register(bar.esPlacer, placeProgress)
    -- The countdown only ticks while the bar is shown.
    UI.Script(bar, "OnShow", function()
        placeProgress()
        refreshBar()
        if barTicker then barTicker:Cancel() end
        barTicker = ns.NewTicker(20, refreshBar, nil, "AH scan bar tick")
    end, "AH scan bar show")
    UI.Script(bar, "OnHide", function()
        if barTicker then barTicker:Cancel() end
        barTicker = nil
    end, "AH scan bar hide")
    ns.AddUndo("hide AH scan bar", function()
        if barTicker then barTicker:Cancel() end
        bar:Hide()
    end)
end

local function showBar()
    local f = host()
    if not f or not f:IsShown() then return end
    if not bar then buildBar() end
    bar:ClearAllPoints()
    bar:SetPoint("TOPLEFT", f, "BOTTOMLEFT", 0, -4)
    bar:Show()
    refreshBar()
end

local function hideBar()
    if bar then bar:Hide() end
end

ns.Listen("ScanStarted", function() refreshBar() end, "AH bar scan started")
ns.Listen("ScanDone", function() refreshBar() end, "AH bar scan done")
ns.Listen("ScanFailed", function() refreshBar() end, "AH bar scan failed")
ns.Listen("ScanProgress", function(done, total)
    if bar and bar:IsShown() and bar.esProgress:IsShown() and total and total > 0 then
        bar.esProgress:SetProgress(done / total)
    end
end, "AH bar scan progress")

---------------------------------------------------------------------------
-- Our window
---------------------------------------------------------------------------

local function openWindow()
    call(Window, "SetStrata", "HIGH")
    call(Window, "Show", state.lastPage or "browse")
end

local function closeOurAHView()
    if call(Window, "IsShown") and AH_PAGES[call(Window, "CurrentPage") or ""] then
        call(Window, "Hide")
    end
    call(Window, "SetStrata", "MEDIUM")
end

local function setOpenNotes(open)
    if open then
        call(Window, "SetStatus", "ah", "Auction House open", "good", 10)
        call(Window, "SetGroupNote", "ah", "Live · at the auctioneer")
    else
        call(Window, "SetStatus", "ah", nil)
        call(Window, "SetGroupNote", "ah", "Prices from your last scan")
    end
end

---------------------------------------------------------------------------
-- Who runs this visit
---------------------------------------------------------------------------

-- Decides once per visit whether we park. Prints at most one line.
local function decide()
    if state.decided then return state.ours end
    state.decided = true
    state.ours = false
    -- Still parked from a visit that closed in combat (the unpark waits for
    -- the fight to end): keep this visit, or nobody would see an AH window.
    if state.parked then
        state.ours = true
        return true
    end
    local owner = AH.Owner()
    if owner == "coffers" then
        if InCombatLockdown() then
            ns.Print("you are in combat, so the game's Auction House window opens this time.")
        else
            state.ours = true
        end
    elseif owner == "daylight" and wanted() == "coffers" and not state.daylightNoted then
        state.daylightNoted = true
        ns.Print("Daylight UI's Auction House window is on, so it runs the AH. Turn it off in Daylight UI's options to use Coffers there, or pick Daylight UI in our settings.")
    end
    return state.ours
end

-- Blizzard's frame showed: park it (again) or add the scan bar.
local function onHostShow()
    if decide() then
        park()
        hideBar()
    elseif not AH.DaylightActive() then
        -- DaylightUI's module parks this frame: no bar under a hidden window.
        showBar()
    end
end

local function onHostHide()
    hideBar()
    -- The profession takeover checks whether a profession took the AH's place.
    ns.Fire("AHFrameHidden")
    -- The AH is closed and Blizzard has hidden its frame: hand it back now.
    if state.parked and not state.open then unpark() end
end

-- Our hooks on Blizzard's frame (load-on-demand: installed when it exists).
local function installHooks()
    if state.hooked then return end
    local f = host()
    if not f then return end
    state.hooked = true
    ns.HookScript(f, "OnShow", onHostShow, "AH host show")
    ns.HookScript(f, "OnHide", onHostHide, "AH host hide")
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local function onAHShow()
    state.open = true
    installHooks()
    local ours = decide()
    if ours then
        local f = host()
        if f and f:IsShown() then park() end
        -- The panel manager may show the frame after this event: check again.
        ns.After(0, function()
            if not (state.open and state.ours) then return end
            installHooks()
            local fr = host()
            if fr and fr:IsShown() then park() end
        end, "AH park check")
        openWindow()
    elseif not AH.DaylightActive() then
        ns.After(0, function()
            if state.open and not state.ours then
                installHooks()
                showBar()
            end
        end, "AH scan bar check")
    end
    setOpenNotes(true)
    ns.Fire("AHOpened")
end

local function onAHClosed()
    if not state.open then return end
    state.open = false
    state.decided = false
    local wasOurs = state.ours
    state.ours = false
    hideBar()
    if state.parked then
        local f = host()
        if f and f:IsShown() then
            -- Blizzard hides its frame right after this event; our OnHide hook
            -- unparks then (no flash). This is the fallback.
            ns.After(0.5, function()
                if state.parked and not state.open then unpark() end
            end, "AH unpark fallback")
        else
            unpark()
        end
    end
    if wasOurs then closeOurAHView() end
    setOpenNotes(false)
    ns.Fire("AHClosed")
end

ns.On("AUCTION_HOUSE_SHOW", onAHShow, "AUCTION_HOUSE_SHOW")
ns.On("AUCTION_HOUSE_CLOSED", onAHClosed, "AUCTION_HOUSE_CLOSED")

local function onAddonLoaded(_, name)
    if name ~= BLIZZARD_AH then return end
    installHooks()
    if state.hooked then ns.Off("ADDON_LOADED", onAddonLoaded) end
end
ns.On("ADDON_LOADED", onAddonLoaded, "AH addon loaded")

ns.Listen("PlayerReady", function()
    -- Blizzard's AH UI may already be loaded (another addon loaded it).
    if C_AddOns.IsAddOnLoaded(BLIZZARD_AH) then
        installHooks()
        if state.hooked then ns.Off("ADDON_LOADED", onAddonLoaded) end
    end
    setOpenNotes(state.open)
end, "AH player ready")

-- Closing our window (button, Escape, toggle key) closes the AH session.
ns.Listen("WindowHidden", function()
    if state.open and state.ours then
        C_AuctionHouse.CloseAuctionHouse()
    end
end, "AH window hidden")

ns.Listen("PageShown", function(id)
    if AH_PAGES[id] then state.lastPage = id end
end, "AH page shown")

---------------------------------------------------------------------------
-- Owner changes while the AH is open (Settings, or Welcome finishing)
---------------------------------------------------------------------------

local function applyOwner()
    local owner = AH.Owner()
    ns.Fire("OwnerChanged", "ah", owner)
    if not state.open then return end
    if owner == "coffers" and not state.ours then
        if InCombatLockdown() then
            ns.Print("the change applies after this fight, at your next visit to the auctioneer.")
            return
        end
        state.ours, state.decided = true, true
        hideBar()
        park()
        openWindow()
    elseif owner ~= "coffers" and state.ours then
        state.ours = false            -- first, so hiding our window keeps the AH open
        unpark()
        closeOurAHView()
        if not AH.DaylightActive() then
            ns.After(0, function()
                if state.open and not state.ours then showBar() end
            end, "AH scan bar owner")
        end
    elseif AH.DaylightActive() then
        hideBar()
    elseif not state.ours then
        showBar()
    end
end

ns.Listen("SettingsChanged", function(path)
    if path == "owners.ah" or path == "owners" then applyOwner() end
end, "AH owner setting")

ns.Listen("SetupDone", function() applyOwner() end, "AH setup done")

---------------------------------------------------------------------------
-- Probe (read-only): T2 facts about the parked frame, T7 copper values.
---------------------------------------------------------------------------

local function yesno(v) return v and "yes" or "no" end

ns.Probe.Register("ah", function(add)
    add("owner setting: %s, effective: %s, DaylightUI AH loaded: %s",
        tostring(wanted()), AH.Owner(), yesno(AH.DaylightActive()))
    add("AH open: %s, ours this visit: %s, parked: %s, hooks on: %s",
        yesno(state.open), yesno(state.ours), yesno(state.parked), yesno(state.hooked))
    local f = host()
    if not f then
        add("AuctionHouseFrame not loaded yet (visit an auctioneer, then probe again)")
        return
    end
    local prot, explicit = f:IsProtected()
    add("AuctionHouseFrame protected: %s, explicitly: %s (T2)", tostring(prot), tostring(explicit))
    add("shown: %s, alpha: %.2f, scale: %.3f, mouse: %s, strata: %s",
        yesno(f:IsShown()), f:GetAlpha() or -1, f:GetScale() or -1, yesno(f:IsMouseEnabled()),
        tostring(f:GetFrameStrata()))
    local point, rel, relPoint, x, y = f:GetPoint(1)
    add("point: %s %s %s %s %s (does the panel manager move it? T2)", tostring(point),
        tostring(rel and rel.GetName and rel:GetName()), tostring(relPoint), tostring(x), tostring(y))
    add("in UIPanelWindows: %s", yesno(UIPanelWindows and UIPanelWindows["AuctionHouseFrame"]))
    if state.open and C_AuctionHouse.SupportsCopperValues then
        add("SupportsCopperValues: %s (T7)", tostring(C_AuctionHouse.SupportsCopperValues()))
    end
    if bar then add("scan bar shown: %s", yesno(bar:IsShown())) end
end)
