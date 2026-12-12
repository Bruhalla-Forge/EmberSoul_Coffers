-- EmberSoul Coffers: profession window takeover (GPL-3.0, see Core.lua).
--
-- Who runs the profession window is a setting (owners.prof): "coffers",
-- "daylight" or "blizzard". When it is ours, Blizzard's ProfessionsFrame is
-- "parked" exactly like the Auction House: it stays shown (its OnHide closes
-- the trade skill, Blizzard_ProfessionsFrame.lua:534-552), but it is
-- see-through, takes no mouse and is shrunk to a dot. Parking and unparking
-- only happen out of combat.
--
-- On Forever the frame has two faces (Camelot overrides):
--   * "book": the BookPage (no trade skill, e.g. the Professions key with
--     nothing open). Our main window shows its Recipes page instead.
--   * "craft": a trade skill is open. Our compact profession window shows
--     (Craft/ProfessionWindow.lua), or the main window when the player asked
--     for the full window.
-- Linked, guild and NPC crafting views go back to the game for that visit.
--
-- "Open <profession>" buttons: our ordinary buttons call Takeover.Open from
-- their own OnClick, which calls C_TradeSkillUI.OpenTradeSkill(skillLineID)
-- (no HasRestrictions in TradeSkillUIDocumentation.lua; Blizzard calls it
-- from plain clicks, e.g. Blizzard_Professions_Bootstrap.lua:17). If that
-- fails or nothing opens within OPEN_WAIT, the rest of the session uses the
-- fallback: pooled SecureActionButtonTemplate overlays (no global names) on
-- a holder parented to UIParent, never in our windows, that cast the
-- profession spell and lie over the placeholder buttons out of combat. They
-- are cleared and hidden as combat starts and put back after it.
--
-- Reading quietly: after login (settings.craft.autoRead) and from the
-- "Read my professions" button, each crafting profession whose recipes are
-- missing or out of date is opened with OpenTradeSkill while the frame is
-- parked and our own windows stay shut (a "silent" visit), Recipes.lua
-- saves it, and it closes again; one profession at a time, out of combat,
-- outside instances (login only) and with no other panel open.
--
-- Rules kept here:
--   * Nothing is parked before Welcome is finished (owner "blizzard" then).
--   * We never park while DaylightUI's profession window is on (one line).
--   * If combat is on when the frame opens, Blizzard's window is left alone.
--   * Every park records an undo, so the fail-safe hands the frame back; the
--     overlays have an undo too.
--
-- API (contract 8): Takeover.Owner(), DaylightActive(), UseGameWindow(),
-- Close(), IsOpen(), IsParked(), Mode(), AttachOpen(placeholder, skillLineID),
-- DetachOpen(placeholder), SetSpellAttributes(button, spellID), CanOpen(id).
-- Extras: FullWindow() (the compact window's "Full window" link),
-- SpellFor(skillLineID), RefreshOverlays(), Open(skillLineID, onFail, confirmKey),
-- NeedsConfirm(), IsArmed(confirmKey, skillLineID), ClearConfirm(), ConfirmText(id),
-- DirectOpenBroken(), ReadProfessions(source), ReadState(), ReadStatusText().
-- Signals: OwnerChanged("prof", owner), ProfessionFrameShown(mode),
-- ProfessionFrameHidden(), ProfessionOpenFallback(), ProfessionOpenConfirm(key or nil),
-- ProfessionReadChanged(readState).

local ADDON, ns = ...
local Craft = ns.Craft
local Data, UI = ns.Data, ns.UI

Craft.Takeover = Craft.Takeover or {}
local Takeover = Craft.Takeover

local BLIZZARD_PROF = "Blizzard_Professions"
-- Parked scale, as for the AH. UNVERIFIED (T18): parked children take no clicks.
local PARK_SCALE = 0.01
-- How long a shown frame may sit with neither its BookPage nor a trade skill
-- (a re-cast on reopen is on its way) before we show the Recipes page anyway.
local PENDING_WAIT = 1.0

-- Overlays sit in their placeholder's own strata, a few levels above it
-- (never a strata up, where they would poke through popovers and other
-- windows). A click that raises our toplevel window can lift the
-- placeholder over its overlay: the placeholder's OnEnter then lays the
-- overlay back on top (hookPlaceholder).
local OVERLAY_LEVELS = 5

local state = {
    hooked = false,        -- our hooks are on ProfessionsFrame
    open = false,          -- ProfessionsFrame is shown (between its OnShow and OnHide)
    decided = false,       -- the owner for this visit has been decided
    ours = false,          -- we run this visit (Blizzard's frame is parked)
    parked = false,
    undo = nil,            -- ns.AddUndo handle while parked
    savedScale = nil,
    mode = nil,            -- "book" | "craft" while ours
    shownSkill = nil,      -- skill line our craft view shows
    lastLive = nil,        -- last skill line that was open on this character
    face = false,          -- the main window is this visit's face: closing it closes the profession
    opened = false,        -- we opened the main window: closing the profession closes it
    closing = false,       -- Close() ran in combat; the frame hides after the fight
    daylightNoted = false, -- the DaylightUI line was printed this session
    silent = false,        -- this visit is a quiet read: parked, none of our windows
    fight = false,         -- PLAYER_REGEN_DISABLED seen (it fires before the lockdown)
}

-- Opening from our buttons: the direct call, or the secure fallback.
local direct = {
    broken = false,        -- the direct call failed this session: overlays from now on
    why = nil,             -- why it failed (probe)
    tries = 0, worked = 0,
    last = nil, lastAt = nil, lastID = nil,
}
local tsSeen = 0           -- TRADE_SKILL_SHOW / DATA_SOURCE_CHANGED count (open checks)

-- The quiet reader (filled in below).
local reader = {
    active = false, list = nil, i = 0, cur = nil, token = 0, source = nil,
    phase = nil,           -- "opening" | "scanning" | "closing"
    timer = nil,
    pending = nil,         -- "login" | "click" while waiting for a quiet moment
    pendingWhy = nil, pendingDetail = nil, pendingTicker = nil,
    lateUntil = nil,       -- a stopped open may still arrive until then: close it
    loginTried = false,
    results = {},          -- skillLineID -> { at, result, source, name }
    last = nil,            -- { at, source, result } of the last run or refusal
}
local abortRead            -- abortRead(why), defined with the reader

-- Small helper: call a function on another module if it exists yet.
local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function Recipes() return ns.Craft.Recipes end
local function Compact() return ns.Craft.Compact end
local function myKey() return Data.CharKey() end
local function host() return ProfessionsFrame end

---------------------------------------------------------------------------
-- This character's professions: spell IDs for the secure buttons.
-- Read from the spellbook the way Camelot's tabs do (CAM:46-62); kept in
-- memory only (Recipes.lua saves prof[].spellID when it can write).
---------------------------------------------------------------------------

local profSpells = {}   -- skillLineID -> { name, spellID, craftUI }

local function readProfessions()
    profSpells = {}
    if type(GetProfessions) ~= "function" or type(GetProfessionInfo) ~= "function" then return end
    local list = { GetProfessions() }
    local count = select("#", GetProfessions())
    for i = 1, count do
        local index = list[i]
        if index and not ns.IsSecret(index) then
            local ok, name, _, _, _, _, spellOffset, skillLine = pcall(GetProfessionInfo, index)
            if ok and skillLine and spellOffset and not ns.AnySecret(name, spellOffset, skillLine) then
                local entry = { name = name }
                local book
                if C_SpellBook and C_SpellBook.GetSpellBookItemInfo then
                    local okBook, info = pcall(C_SpellBook.GetSpellBookItemInfo, spellOffset + 1,
                        Enum.SpellBookSpellBank.Player)
                    if okBook and type(info) == "table" then book = info end
                end
                local spellID = book and book.spellID
                if spellID and not ns.IsSecret(spellID) then
                    entry.spellID = spellID
                    -- UNVERIFIED (T19): which professions pass on Forever.
                    local ok2, can = pcall(C_TradeSkillUI.CanTradeSkillShowCraftingUI, spellID)
                    if ok2 and not ns.IsSecret(can) then entry.craftUI = can and true or false end
                end
                profSpells[skillLine] = entry
            end
        end
    end
end

-- The profession spell of one of this character's skill lines, or nil.
function Takeover.SpellFor(skillLineID)
    if not skillLineID then return nil end
    local e = profSpells[skillLineID]
    if e and e.spellID then return e.spellID end
    local key = myKey()
    local cache = key and call(Recipes(), "Get", key, skillLineID)
    if type(cache) == "table" and cache.spellID then return cache.spellID end
    return nil
end

-- Own character's profession with a crafting window. The direct open needs
-- only the skill line; the secure fallback needs the spell too.
function Takeover.CanOpen(skillLineID)
    if not skillLineID then return false end
    local e = profSpells[skillLineID]
    local key = myKey()
    local cache = key and call(Recipes(), "Get", key, skillLineID)
    if not e and type(cache) ~= "table" then return false end
    if direct.broken and not Takeover.SpellFor(skillLineID) then return false end
    if e and e.craftUI ~= nil then return e.craftUI end
    if type(cache) == "table" and cache.craftUI == false then return false end
    return true
end

---------------------------------------------------------------------------
-- Which trade skill is open, and is it ours to show?
---------------------------------------------------------------------------

-- The open trade skill's skill line (the id GetProfessionInfo returns), the
-- same way the game works it out (Professions.GetEffectiveSkillLineID).
local function tradeSkillLine()
    local tsu = C_TradeSkillUI
    if not tsu then return nil end
    local id
    if type(tsu.GetChildProfessionInfo) == "function" then
        local info = tsu.GetChildProfessionInfo()
        if type(info) == "table" then id = info.parentProfessionID or info.professionID end
    end
    if (not id or id == 0) and type(tsu.GetBaseProfessionInfo) == "function" then
        local base = tsu.GetBaseProfessionInfo()
        if type(base) == "table" then id = base.professionID end
    end
    if not id or ns.IsSecret(id) or id == 0 then return nil end
    return id
end

-- true for a linked, guild or NPC crafting view (not this character's own).
local function foreignView()
    local R = Recipes()
    if R and type(R.LiveForeign) == "function" then
        local ok, v = pcall(R.LiveForeign)
        if ok and v == true then return true end
    end
    local tsu = C_TradeSkillUI
    if not tsu then return false end
    -- IsTradeSkillLinked / IsTradeSkillGuild: used by Blizzard's own frame
    -- (Blizzard_ProfessionsFrame.lua:264-267), not in the generated docs.
    for _, fname in ipairs({ "IsTradeSkillLinked", "IsTradeSkillGuild", "IsNPCCrafting" }) do
        local fn = tsu[fname]
        if type(fn) == "function" then
            local ok, v = pcall(fn)
            if ok and not ns.IsSecret(v) and v then return true end
        end
    end
    return false
end

-- The live skill line of this character's own open trade skill, or nil.
local function liveSkill()
    local live = call(Recipes(), "Live")
    if type(live) == "table" and live.skillLineID then return live.skillLineID end
    if foreignView() then return nil end
    return tradeSkillLine()
end

local function isLive(skillLineID)
    local R = Recipes()
    if R and type(R.IsLive) == "function" then return R.IsLive(skillLineID) and true or false end
    return skillLineID ~= nil and liveSkill() == skillLineID
end

---------------------------------------------------------------------------
-- Owner
---------------------------------------------------------------------------

-- DaylightUI's own profession window is on. Its API.md: GetSetting(scope,
-- path) is read only and nil while the module is off; the module registers
-- as "Professions" (DaylightUI Craft/Module.lua). UNVERIFIED (T18).
function Takeover.DaylightActive()
    local dui = _G.DaylightUI
    if type(dui) ~= "table" then return false end
    local api = dui.API
    if type(api) ~= "table" or api.major ~= 1 or type(api.GetSetting) ~= "function" then return false end
    local ok, on = pcall(api.GetSetting, "Professions", "enabled")
    return ok and on == true
end

-- The owner the player picked (before the DaylightUI check).
local function wanted()
    if not (Data.db and Data.db.setup and Data.db.setup.done) then return nil end
    return Data.Get("owners.prof") or "coffers"
end

-- The effective owner after the setup and DaylightUI checks.
function Takeover.Owner()
    local want = wanted()
    if not want then return "blizzard" end
    if want == "coffers" or want == "daylight" then
        if Takeover.DaylightActive() then return "daylight" end
        if want == "daylight" then return "blizzard" end
        return "coffers"
    end
    return "blizzard"
end

---------------------------------------------------------------------------
-- Parking (the AH method)
---------------------------------------------------------------------------

-- Hands the frame back. Plain code: the fail-safe undo runs it after we are off.
local function restoreFrame()
    state.parked = false
    local f = host()
    if not f then return end
    f:SetScale(state.savedScale or 1)
    f:SetAlpha(1)
    f:EnableMouse(true)
end

local function applyParked()
    local f = host()
    if not f then return end
    f:SetAlpha(0)
    f:EnableMouse(false)
    if f:GetScale() ~= PARK_SCALE then f:SetScale(PARK_SCALE) end
end

-- Out of combat only. Safe to call again while parked.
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
    state.undo = ns.AddUndo("unpark ProfessionsFrame", restoreFrame, true)
end

-- Unparks now or after combat ("prof park": a newer unpark replaces a queued
-- one). Does nothing if a new visit took the frame again in the meantime.
local function unpark()
    ns.AfterCombat(function()
        if not state.parked or (state.open and state.ours) then return end
        ns.RemoveUndo(state.undo)
        state.undo = nil
        restoreFrame()
    end, "prof park", "profession unpark")
end

-- Someone else has the frame shrunk or see-through: leave it to them.
local function parkedByOther(f)
    if state.parked then return false end
    local a, s = f:GetAlpha(), f:GetScale()
    if ns.AnySecret(a, s) then return false end
    return (a and a < 0.05) or (s and s < 0.1) or false
end

---------------------------------------------------------------------------
-- Our faces: the main window (book, full window) or the compact window
---------------------------------------------------------------------------

local function closeOurViews()
    call(Compact(), "Hide")
    local W = ns.Window
    state.face = false
    if state.opened then
        state.opened = false
        call(W, "Hide")
    end
    if not call(ns.AH, "IsOpen") then call(W, "SetStrata", "MEDIUM") end
end

local function showMainRecipes(skill)
    local W = ns.Window
    if not call(W, "IsShown") then state.opened = true end
    state.face = true
    call(W, "SetStrata", "HIGH")
    call(ns.Craft, "SetView", myKey(), skill)
    call(W, "Show", "recipes")
end

local function setMode(mode, skill)
    local prev = state.mode
    state.mode = mode
    if mode == "book" then
        state.shownSkill = nil
        call(Compact(), "Hide")
        showMainRecipes(state.lastLive)
    else
        state.shownSkill = skill
        if skill then state.lastLive = skill end
        if prev == "book" then
            -- The compact window takes over from the book's Recipes page.
            state.face = false
            if state.opened then
                state.opened = false
                call(ns.Window, "Hide")
            end
        end
        if state.face then
            showMainRecipes(skill)   -- the player asked for the full window
        else
            call(Compact(), "Show", skill)
        end
    end
    if prev ~= mode then ns.Fire("ProfessionFrameShown", mode) end
end

local function currentMode()
    local f = host()
    if f and f.BookPage and f.BookPage:IsShown() then return "book" end
    if liveSkill() then return "craft" end
    return "pending"
end

-- Hands the frame back for the rest of this visit (foreign view, owner change).
local function handBack()
    if not state.ours then return end
    state.ours = false
    state.mode = nil
    state.shownSkill = nil
    closeOurViews()
    unpark()
    ns.Fire("ProfessionFrameHidden")
end

local function pendingFallback()
    local f = host()
    if not (state.ours and not state.closing and f and f:IsShown()) then return end
    if not state.mode and currentMode() == "pending" then setMode("book") end
end

-- Works out the face for the frame's current state. Deferred a moment after
-- every change (show, page switch, trade skill show / close).
local function evaluate()
    local f = host()
    if not (f and f:IsShown()) or not state.ours or state.closing then return end
    if state.silent then
        park()   -- a quiet read: parked, and none of our windows
        return
    end
    if foreignView() then
        handBack()
        return
    end
    park()   -- re-applies the parked look (no-op in combat)
    local m = currentMode()
    if m == "pending" then
        if not state.mode then ns.Debounce("prof pending", PENDING_WAIT, pendingFallback, "profession pending") end
        return
    end
    local skill = (m == "craft") and liveSkill() or nil
    if m == state.mode and (m ~= "craft" or skill == state.shownSkill) then return end
    setMode(m, skill)
end

local function scheduleEval()
    ns.Debounce("prof eval", 0.05, evaluate, "profession check")
end

---------------------------------------------------------------------------
-- Who runs this visit
---------------------------------------------------------------------------

local function decide()
    if state.decided then return state.ours end
    state.decided = true
    state.ours = false
    -- Still parked from a visit that closed in combat: keep this visit.
    if state.parked then
        state.ours = true
        return true
    end
    local owner = Takeover.Owner()
    local f = host()
    if owner == "coffers" then
        if InCombatLockdown() then
            ns.Print("you are in combat, so the game's profession window opens this time.")
        elseif foreignView() or (f and parkedByOther(f)) then
            -- Someone else's recipes, or another addon has the frame: the game's way.
        else
            state.ours = true
        end
    elseif owner == "daylight" and wanted() == "coffers" and not state.daylightNoted then
        state.daylightNoted = true
        ns.Print("Daylight UI's profession window is on, so it runs your professions. Turn it off in Daylight UI's options to use Coffers there, or pick Daylight UI in our settings.")
    end
    return state.ours
end

local function onHostShow()
    state.open = true
    -- A quiet read (or a stopped one arriving late): parked, whoever owns it.
    local quiet = state.silent
    if not reader.active then
        local late = reader.lateUntil and GetTime() < reader.lateUntil
        if quiet or late then
            reader.lateUntil = nil
            -- Only a trade skill arriving late is ours to close. The book page,
            -- or a frame with no trade skill behind it, is the player's own open.
            local f = host()
            local book = f and f.BookPage and f.BookPage:IsShown()
            quiet = (not book) and (tradeSkillLine() ~= nil or call(Recipes(), "TradeSkillOpen") == true)
            state.silent = quiet and true or false
        end
    end
    if quiet then
        state.silent = true
        state.decided, state.ours = true, true
        state.mode, state.shownSkill = nil, nil
        park()
        if not reader.active then
            ns.After(0, function()
                if state.silent and C_TradeSkillUI and C_TradeSkillUI.CloseTradeSkill then
                    pcall(C_TradeSkillUI.CloseTradeSkill)
                end
                -- Backup: a late visit must not leave the frame up while parked.
                ns.After(0.3, function()
                    ns.AfterCombat(function()
                        local fr = host()
                        if state.silent and fr and fr:IsShown() then HideUIPanel(fr) end
                    end, "prof read hide", "profession late read hide")
                end, "profession late read check")
            end, "profession late read close")
        end
        return
    end
    if decide() then
        park()
        scheduleEval()
    end
end

local function onHostHide()
    local wasOurs = state.ours
    local wasSilent = state.silent
    state.open = false
    state.decided = false
    state.ours = false
    state.mode = nil
    state.shownSkill = nil
    state.closing = false
    state.silent = false
    if wasOurs and not wasSilent then
        closeOurViews()
        ns.Fire("ProfessionFrameHidden")
    end
    if state.parked then unpark() end
    -- Something else closed it in the middle of a read (another panel, Escape).
    if reader.active and reader.phase ~= "closing" then abortRead("closed") end
end

local function installHooks()
    if state.hooked then return end
    local f = host()
    if not f then return end
    state.hooked = true
    ns.HookScript(f, "OnShow", onHostShow, "profession host show")
    ns.HookScript(f, "OnHide", onHostHide, "profession host hide")
    -- Page switches inside the frame (BookPage <-> crafting page).
    if f.BookPage then
        ns.HookScript(f.BookPage, "OnShow", function()
            if state.open and state.ours then scheduleEval() end
        end, "profession book show")
        ns.HookScript(f.BookPage, "OnHide", function()
            if state.open and state.ours then scheduleEval() end
        end, "profession book hide")
    end
end

---------------------------------------------------------------------------
-- Public: state, close, full window, use the game's window
---------------------------------------------------------------------------

function Takeover.IsOpen() return state.open end
function Takeover.IsParked() return state.parked end
function Takeover.Mode() return state.ours and state.mode or nil end

-- Our close buttons, and closing the main window while it is the face.
-- In combat the trade skill closes now and the frame hides after the fight.
function Takeover.Close()
    local f = host()
    if not (f and f:IsShown()) then
        call(Compact(), "Hide")
        return
    end
    if InCombatLockdown() then
        state.closing = true
        closeOurViews()
        if C_TradeSkillUI and C_TradeSkillUI.CloseTradeSkill then C_TradeSkillUI.CloseTradeSkill() end
        ns.AfterCombat(function()
            local fr = host()
            if fr and fr:IsShown() then HideUIPanel(fr) end
        end, "prof close", "profession close")
    else
        HideUIPanel(f)
    end
end

-- The compact window's "Full window": the main window's Recipes page takes
-- over; the trade skill stays open.
function Takeover.FullWindow()
    local skill = liveSkill() or state.lastLive
    call(Compact(), "Hide")
    if state.ours and state.open then
        showMainRecipes(skill)
    else
        call(ns.Craft, "SetView", myKey(), skill)
        call(ns.Window, "Show", "recipes")
    end
end

-- The swap icon: the game's own profession window from now on.
function Takeover.UseGameWindow()
    local parkedInCombat = state.parked and InCombatLockdown()
    Data.Set("owners.prof", "blizzard")   -- SettingsChanged hands the frame back
    if parkedInCombat then
        ns.Print("the game's profession window opens from now on (it shows once this fight ends). Switch back in Settings.")
    else
        ns.Print("the game's profession window opens from now on. Switch back in Settings.")
    end
end

---------------------------------------------------------------------------
-- Secure "Open <profession>" overlays
---------------------------------------------------------------------------

local holder
local free = {}         -- idle overlay buttons
local all = {}          -- every overlay ever made
local attached = {}     -- placeholder -> overlay
local wantedOpen = {}   -- placeholder -> skillLineID (kept through combat)

-- Out of combat only (secure buttons).
local function releaseAll()
    if InCombatLockdown() then return end
    for p, b in pairs(attached) do
        b.esPlaceholder = nil
        b:Hide()
        b:ClearAllPoints()
        b:SetAttribute("type", nil)
        b:SetAttribute("spell", nil)
        free[#free + 1] = b
        attached[p] = nil
    end
end

-- Out of combat only. Built at PlayerReady (queued if a /reload lands in combat).
local function ensureHolder()
    if holder then return holder end
    if InCombatLockdown() then return nil end
    holder = CreateFrame("Frame", nil, UIParent)
    holder:SetSize(1, 1)
    holder:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 0, 0)
    ns.AddUndo("hide profession buttons", function()
        for p in pairs(wantedOpen) do wantedOpen[p] = nil end
        for _, b in ipairs(all) do
            b.esPlaceholder = nil
            b:Hide()
            b:ClearAllPoints()
            b:SetAttribute("type", nil)
            b:SetAttribute("spell", nil)
        end
        holder:Hide()
    end, true)
    return holder
end

-- The overlay draws nothing; the placeholder paints hover and its tooltip.
-- ExecuteFrameScript runs a script with its hooks (Blizzard uses it the same
-- way, e.g. Blizzard_AuctionHouseTableBuilder.lua:80).
local function overlayEnter(self)
    local p = self.esPlaceholder
    if p and p:IsVisible() and p:GetScript("OnEnter") then ExecuteFrameScript(p, "OnEnter") end
end

local function overlayLeave(self)
    local p = self.esPlaceholder
    if p and p:GetScript("OnLeave") then ExecuteFrameScript(p, "OnLeave") end
end

local function overlayClick(self)
    local p = self.esPlaceholder
    -- The confirmed second press (Auction House open) has now been used.
    if p and Takeover.IsArmed(p, wantedOpen[p]) then Takeover.ClearConfirm() end
    if p and type(p.esAfterOpen) == "function" then p.esAfterOpen(p) end
end

local function acquire()
    local b = table.remove(free)
    if b then return b end
    b = CreateFrame("Button", nil, holder, "SecureActionButtonTemplate")
    b:RegisterForClicks("AnyUp")
    -- Act on the release, whatever the ActionButtonUseKeyDown CVar says
    -- (SecureActionButton_ShouldUseOnKeyDown, SecureTemplates.lua:792).
    b:SetAttribute("useOnKeyDown", false)
    b:EnableMouse(true)
    b:Hide()
    ns.HookScript(b, "OnEnter", overlayEnter, "open button enter")
    ns.HookScript(b, "OnLeave", overlayLeave, "open button leave")
    ns.HookScript(b, "OnClick", overlayClick, "open button click")
    all[#all + 1] = b
    return b
end

-- Out of combat only (secure buttons).
local function release(p)
    local b = attached[p]
    if not b or InCombatLockdown() then return end
    attached[p] = nil
    b.esPlaceholder = nil
    b:Hide()
    b:ClearAllPoints()
    b:SetAttribute("type", nil)
    b:SetAttribute("spell", nil)
    free[#free + 1] = b
end

-- Puts (or keeps) an overlay on a placeholder. Out of combat only. Only in
-- the fallback: while the direct call works, the placeholder's own click
-- opens the profession and no overlay may cover it.
local function place(p)
    if InCombatLockdown() then return false end
    local id = wantedOpen[p]
    local spellID = id and Takeover.SpellFor(id)
    -- While the Auction House is open the first press must reach the
    -- placeholder (it asks to confirm); the overlay comes once it is armed.
    local waitConfirm = Takeover.NeedsConfirm() and not Takeover.IsArmed(p, id)
    if not direct.broken or not spellID or not Takeover.CanOpen(id) or isLive(id) or not p:IsVisible()
        or waitConfirm then
        release(p)
        return false
    end
    if not ensureHolder() then return false end
    local b = attached[p] or acquire()
    attached[p] = b
    b.esPlaceholder = p
    -- UNVERIFIED (T16): the spell cast from our secure button opens the profession.
    b:SetAttribute("type", "spell")
    b:SetAttribute("spell", spellID)
    b:ClearAllPoints()
    b:SetAllPoints(p)
    b:SetFrameStrata(p:GetFrameStrata())
    -- Above the placeholder and anything it holds.
    local top = p:GetFrameLevel()
    for _, child in ipairs({ p:GetChildren() }) do
        local l = child:GetFrameLevel()
        if l and l > top then top = l end
    end
    b:SetFrameLevel(math.min(10000, top + OVERLAY_LEVELS))
    b:Show()
    return true
end

local function hookPlaceholder(p)
    if p.esOpenHooked then return end
    p.esOpenHooked = true
    ns.HookScript(p, "OnHide", function(self)
        if not InCombatLockdown() then release(self) end
    end, "open placeholder hide")
    ns.HookScript(p, "OnShow", function(self)
        if wantedOpen[self] and not InCombatLockdown() then place(self) end
    end, "open placeholder show")
    -- The mouse reached the placeholder, so it may be over its overlay (a
    -- click raised our toplevel window, and its children with it): lay the
    -- overlay back on top. The overlay's own OnEnter runs this hook too
    -- (overlayEnter); place() is cheap and idempotent.
    ns.HookScript(p, "OnEnter", function(self)
        if not wantedOpen[self] or InCombatLockdown() then return end
        if attached[self] or direct.broken then place(self) end
    end, "open placeholder enter")
    -- A press reached the placeholder itself: in the fallback the overlay
    -- was not on top. Put it back so the next press lands on it.
    ns.HookScript(p, "OnMouseDown", function(self)
        if wantedOpen[self] and direct.broken and not InCombatLockdown() then place(self) end
    end, "open placeholder press")
end

-- Puts a secure "Open <profession>" overlay over placeholder (a plain button
-- of ours). Returns true when the overlay is in place now. The wish is kept:
-- the overlay follows the placeholder's show / hide and combat by itself.
function Takeover.AttachOpen(placeholder, skillLineID)
    if ns.dead or type(placeholder) ~= "table" or type(placeholder.GetObjectType) ~= "function" then return false end
    if not skillLineID then
        Takeover.DetachOpen(placeholder)
        return false
    end
    wantedOpen[placeholder] = skillLineID
    hookPlaceholder(placeholder)
    if InCombatLockdown() then return false end
    return place(placeholder)
end

function Takeover.DetachOpen(placeholder)
    if not placeholder then return end
    wantedOpen[placeholder] = nil
    local saved = placeholder.esOpenCombat
    if saved then
        placeholder.esOpenCombat = nil
        UI.AttachTooltip(placeholder, saved.title, saved.body)
        if saved.enabled and placeholder.Enable then placeholder:Enable() end
    end
    if not InCombatLockdown() then release(placeholder) end
end

-- Re-reads strata and levels (our window's strata changed) and re-checks
-- which overlays are still wanted (a profession opened or closed).
function Takeover.RefreshOverlays()
    if InCombatLockdown() then return end
    for p in pairs(wantedOpen) do place(p) end
end

-- The Craft next key button (Queue.lua): spell attributes out of combat only.
function Takeover.SetSpellAttributes(button, spellID)
    if InCombatLockdown() or type(button) ~= "table" or type(button.SetAttribute) ~= "function" then return false end
    if spellID then
        button:SetAttribute("type", "spell")
        button:SetAttribute("spell", spellID)
    else
        button:SetAttribute("type", nil)
        button:SetAttribute("spell", nil)
    end
    return true
end

-- Placeholders show disabled with "After combat". The overlays are released
-- too, but only if the lockdown has not started yet; otherwise they stay as
-- they are (no blocked-action errors) and onCombatEnd re-places them.
-- UNVERIFIED (T16): whether InCombatLockdown() is still false here.
local function onCombatStart()
    state.fight = true
    if reader.active then abortRead("combat") end
    for p in pairs(attached) do
        if wantedOpen[p] and not p.esOpenCombat then
            p.esOpenCombat = {
                title = p.esTipTitle, body = p.esTipBody,
                enabled = (type(p.IsEnabled) == "function") and p:IsEnabled() or false,
            }
            if p.Disable then p:Disable() end
            UI.AttachTooltip(p, "After combat", "Opening a profession waits until the fight ends.")
        end
    end
    releaseAll()
end

local function onCombatEnd()
    state.fight = false
    -- Overlays detached during the fight (DetachOpen waits for this).
    for p in pairs(attached) do
        if not wantedOpen[p] then release(p) end
    end
    for p in pairs(wantedOpen) do
        local saved = p.esOpenCombat
        if saved then
            p.esOpenCombat = nil
            UI.AttachTooltip(p, saved.title, saved.body)
            if saved.enabled and p.Enable then p:Enable() end
        end
        if p:IsVisible() then place(p) end
    end
end

ns.On("PLAYER_REGEN_DISABLED", onCombatStart, "profession buttons combat")
ns.On("PLAYER_REGEN_ENABLED", onCombatEnd, "profession buttons after combat")

-- Our window's strata changes (AH / book open and close): overlays follow.
if type(ns.Window.SetStrata) == "function" then
    ns.HookSecure(ns.Window, "SetStrata", function()
        ns.After(0, Takeover.RefreshOverlays, "profession buttons strata")
    end, "profession buttons strata hook")
end

---------------------------------------------------------------------------
-- Opening a profession from our own buttons
---------------------------------------------------------------------------

local OPEN_WAIT = 2         -- the trade skill must arrive by then, else the fallback
local ELLIPSIS = "\226\128\166"

local function profName(skillLineID)
    local e = profSpells[skillLineID]
    if e and e.name then return e.name end
    local n = call(Recipes(), "ProfessionName", skillLineID)
    if type(n) == "string" then return n end
    local key = myKey()
    local cache = key and call(Recipes(), "Get", key, skillLineID)
    return (type(cache) == "table" and cache.name) or "the profession"
end

local function tradeSkillAPI()
    local tsu = C_TradeSkillUI
    return tsu and type(tsu.OpenTradeSkill) == "function" and type(tsu.CloseTradeSkill) == "function"
end

-- The direct call did not work: secure overlays (and the key's spell) from
-- now on, this session.
local function useFallback(why)
    direct.why = why
    if direct.broken then return end
    direct.broken = true
    Takeover.RefreshOverlays()
    ns.Fire("ProfessionOpenFallback")
end

function Takeover.DirectOpenBroken() return direct.broken end

local openToken = 0

local function againText(skillLineID)
    return "Press again to open " .. profName(skillLineID) .. "."
end

-- The direct call. Out of combat, from an ordinary click.
local function doOpen(skillLineID, onFail)
    if InCombatLockdown() or state.fight then return false, "After combat" end
    if isLive(skillLineID) then return true end
    if not tradeSkillAPI() then
        useFallback("OpenTradeSkill missing")
        return false, againText(skillLineID)
    end
    direct.tries = direct.tries + 1
    reader.lateUntil = nil   -- this open is the player's, not a stopped read's
    local seen = tsSeen
    -- UNVERIFIED (T16): OpenTradeSkill from an ordinary click opens this
    -- character's profession on Forever (no HasRestrictions in the docs).
    local ok, opened = pcall(C_TradeSkillUI.OpenTradeSkill, skillLineID)
    direct.lastAt, direct.lastID = time(), skillLineID
    direct.last = ok and ("returned " .. tostring(opened)) or ("error " .. tostring(opened))
    if not ok or opened == false then
        -- A profession no longer on this character is not the call's fault.
        if next(profSpells) and not profSpells[skillLineID] then
            return false, profName(skillLineID) .. " isn't on this character any more."
        end
        useFallback(direct.last)
        return false, againText(skillLineID)
    end
    openToken = openToken + 1
    local token = openToken
    ns.After(OPEN_WAIT, function()
        if token ~= openToken then return end
        if tsSeen ~= seen or isLive(skillLineID) then
            direct.worked = direct.worked + 1
            return
        end
        direct.last = "nothing opened in " .. OPEN_WAIT .. " s"
        useFallback(direct.last)
        local msg = againText(skillLineID)
        if type(onFail) == "function" then
            onFail(msg)
        else
            ns.Print("%s didn't open that way. %s", profName(skillLineID), msg)
        end
    end, "profession open check")
    return true
end

---------------------------------------------------------------------------
-- Two presses while the Auction House is open
---------------------------------------------------------------------------

-- Opening a profession makes the game's panel manager close the Auction
-- House. While it is open, each "Open <profession>" button (its confirm key:
-- the button itself, or a name for the key binding) asks first: the first
-- press only arms it, a second press on the same key for the same
-- profession within CONFIRM_TIME opens it. Away from the AH: one press.
local CONFIRM_TIME = 5
local confirm = { key = nil, skill = nil, timer = nil }

function Takeover.NeedsConfirm()
    return call(ns.AH, "IsOpen") and true or false
end

function Takeover.IsArmed(confirmKey, skillLineID)
    return confirmKey ~= nil and skillLineID ~= nil and confirm.key == confirmKey
        and confirm.skill == skillLineID and Takeover.NeedsConfirm()
end

-- Drops the armed press (used, timed out, or the AH closed).
function Takeover.ClearConfirm()
    if confirm.timer then confirm.timer:Cancel() end
    confirm.timer = nil
    if confirm.key == nil then return end
    confirm.key, confirm.skill = nil, nil
    Takeover.RefreshOverlays()
    ns.Fire("ProfessionOpenConfirm", nil)
end

-- The armed press's line (toast, chat and tooltip).
function Takeover.ConfirmText(skillLineID)
    return "This closes the auction house. Press again to open " .. profName(skillLineID) .. "."
end

-- The first press: arms this key; returns the line to show.
local function armConfirm(confirmKey, skillLineID)
    if confirm.timer then confirm.timer:Cancel() end
    confirm.key, confirm.skill = confirmKey, skillLineID
    confirm.timer = ns.NewTimer(CONFIRM_TIME, function()
        confirm.timer = nil
        Takeover.ClearConfirm()
    end, "profession open confirm")
    -- In the secure fallback the overlay goes on now, for the second press.
    Takeover.RefreshOverlays()
    ns.Fire("ProfessionOpenConfirm", confirmKey)
    return Takeover.ConfirmText(skillLineID)
end

-- Our "Open <profession>" buttons call this inside their OnClick. Returns
-- ok, message (a short line for a toast). onFail(message) runs if nothing
-- opened within OPEN_WAIT (the overlays are then in place: click again).
-- confirmKey (the button, or a name): while the Auction House is open the
-- first press returns false, message, "confirm" and only a second press on
-- the same key within CONFIRM_TIME opens it. No key: opens at once.
function Takeover.Open(skillLineID, onFail, confirmKey)
    if ns.dead or not skillLineID then return false end
    if InCombatLockdown() or state.fight then return false, "After combat" end
    if not Takeover.CanOpen(skillLineID) then
        return false, profName(skillLineID) .. " can't be opened on this character."
    end
    if confirmKey ~= nil and Takeover.NeedsConfirm() and not isLive(skillLineID) then
        if not Takeover.IsArmed(confirmKey, skillLineID) then
            return false, armConfirm(confirmKey, skillLineID), "confirm"
        end
        Takeover.ClearConfirm()
    end
    if reader.active then
        -- The player wants a profession now: stop reading, then open it.
        abortRead("you opened a profession")
        ns.After(0.5, function() doOpen(skillLineID, onFail) end, "profession open after read")
        return true
    end
    return doOpen(skillLineID, onFail)
end

---------------------------------------------------------------------------
-- Reading the professions quietly (login, and "Read my professions")
---------------------------------------------------------------------------

local READ_SETTLE = 3      -- seconds after the world has loaded
local READ_ARRIVE = 5      -- the trade skill must open and settle by then
local READ_SCAN = 20       -- and its recipes be saved by then
local READ_GAP = 0.5       -- between two professions
local READ_LATE = 1.5      -- a stopped open that may still arrive is closed until then
local CLOSE_WAIT = 3       -- how long the next profession waits for the last one to close
local CLOSE_STEP = 0.25    -- checks while it waits
local WAIT_EVERY = 2       -- checks for a quiet moment while waiting
local WAIT_LOGIN = 150     -- checks (5 minutes) after login
local WAIT_CLICK = 300     -- checks (10 minutes) after a click

-- Reasons a read waits instead of giving up.
local WAITABLE = { combat = true, panel = true, instance = true, open = true, crafting = true,
                   dead = true, taxi = true }

-- Frames that count as "something is open" besides the panel manager's slots.
local BUSY_FRAMES = { "AuctionHouseFrame", "MailFrame", "BankFrame", "MerchantFrame", "ClassTrainerFrame",
                      "GossipFrame", "QuestFrame", "TradeFrame", "LootFrame", "ProfessionsCustomerOrdersFrame",
                      "GuildBankFrame", "ItemUpgradeFrame" }
local PANEL_SLOTS = { "left", "center", "right", "doublewide", "fullscreen" }

-- The name of an open panel, or nil. GetUIPanel(key): UIParentPanelManager.lua:946.
local function busyPanel()
    if call(ns.AH, "IsOpen") then return "AuctionHouseFrame" end
    if type(GetUIPanel) == "function" then
        for _, key in ipairs(PANEL_SLOTS) do
            local ok, f = pcall(GetUIPanel, key)
            if ok and type(f) == "table" then
                local name = f.GetName and f:GetName()
                return name or key
            end
        end
    end
    for _, name in ipairs(BUSY_FRAMES) do
        local f = _G[name]
        if type(f) == "table" and type(f.IsShown) == "function" and f:IsShown() then return name end
    end
    return nil
end

-- nil when a read may start now, else a reason key (and a detail).
local function whyNotNow(source)
    if ns.dead then return "off" end
    if InCombatLockdown() or state.fight then return "combat" end
    -- ShowUIPanel refuses most panels while dead (UIParentPanelManager.lua:211).
    if type(UnitIsDeadOrGhost) == "function" then
        local ok, dead = pcall(UnitIsDeadOrGhost, "player")
        if ok and not ns.IsSecret(dead) and dead then return "dead" end
    end
    if type(UnitOnTaxi) == "function" then
        local ok, taxi = pcall(UnitOnTaxi, "player")
        if ok and not ns.IsSecret(taxi) and taxi then return "taxi" end
    end
    if not (Data.db and Data.db.setup and Data.db.setup.done) then return "setup" end
    if not Data.CanWrite() then return "readonly" end
    if Takeover.DaylightActive() then return "daylight" end
    if not tradeSkillAPI() then return "api" end
    local f = host()
    if state.open or (f and f:IsShown()) or call(Recipes(), "TradeSkillOpen") then return "open" end
    local Q = ns.Craft.Queue
    if Q and type(Q.CurrentRun) == "function" and Q.CurrentRun() then return "crafting" end
    if source == "login" and type(IsInInstance) == "function" then
        local ok, inside = pcall(IsInInstance)
        if ok and not ns.IsSecret(inside) and inside then return "instance" end
    end
    local panel = busyPanel()
    if panel then return "panel", panel end
    return nil
end

local function readState()
    local cur = reader.cur
    return {
        active = reader.active, index = reader.i, total = reader.list and #reader.list or 0,
        name = cur and cur.name, source = reader.source,
        pending = reader.pending, pendingWhy = reader.pendingWhy, pendingDetail = reader.pendingDetail,
        last = reader.last,
    }
end
Takeover.ReadState = readState

local function fireRead() ns.Fire("ProfessionReadChanged", readState()) end

-- One line for the pages while a read runs or waits, else nil.
function Takeover.ReadStatusText()
    if reader.active and reader.cur then
        return string.format("Reading %s%s %d of %d", tostring(reader.cur.name or "?"), ELLIPSIS,
            reader.i, reader.list and #reader.list or 0)
    end
    if reader.pending == "click" then
        local why = reader.pendingWhy
        if why == "combat" then return "Reads after combat" end
        if why == "panel" then
            if reader.pendingDetail == "AuctionHouseFrame" then return "Reads when you close the auction house" end
            return "Reads when you close the open window"
        end
        if why == "open" then return "Reads when the profession window closes" end
        if why == "crafting" then return "Reads when crafting stops" end
        return "Waiting to read" .. ELLIPSIS
    end
    return nil
end

local function refusalText(why)
    if why == "setup" then return "Finish the welcome first." end
    if why == "readonly" then return "Coffers can't save right now." end
    if why == "daylight" then return "Daylight UI runs your professions: open one there to save it." end
    if why == "api" then return "Open a profession once to save its recipes." end
    if why == "off" then return "EmberSoul Coffers is off." end
    return "Can't read right now."
end

-- This character's crafting professions to read: all of them (a click), or
-- the ones whose recipes are missing or out of date (login).
local function toRead(all)
    readProfessions()
    local out = {}
    for id, e in pairs(profSpells) do
        if e.craftUI == true then
            local why = call(Recipes(), "NeedsRead", id)
            if all or why then out[#out + 1] = { id = id, name = e.name, why = why } end
        end
    end
    table.sort(out, function(a, b)
        if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
        return a.id < b.id
    end)
    return out
end

local function stopTimer()
    if reader.timer then reader.timer:Cancel() end
    reader.timer = nil
end

local onInteraction   -- set below (registered only while a read runs)

local function finishRead(result)
    stopTimer()
    reader.token = reader.token + 1
    reader.active = false
    reader.phase = nil
    reader.cur = nil
    reader.list = nil
    reader.i = 0
    reader.last = { at = time(), source = reader.source, result = result }
    -- Quiet only while our frame is still up (abortRead's hide job needs it);
    -- otherwise the player's next open would be taken for a read.
    local f = host()
    if not (f and f:IsShown()) then state.silent = false end
    ns.Off("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", onInteraction)
    fireRead()
end

local function noteResult(item, result)
    if not item then return end
    reader.results[item.id] = { at = time(), result = result, source = reader.source, name = item.name }
end

-- Stops the run: closes what it opened and hands the frame back. The next
-- login tries again (a click can be pressed again).
abortRead = function(why)
    if not reader.active then return end
    stopTimer()
    reader.token = reader.token + 1
    noteResult(reader.cur, "stopped: " .. tostring(why))
    local wasOpening = reader.phase == "opening"
    reader.phase = "closing"
    local f = host()
    local shown = f and f:IsShown()
    -- A frame up without the quiet flag is the player's own open: leave it.
    local playersOwn = shown and not state.silent
    if playersOwn then
        -- nothing to close: the reader's own visit is already gone
    elseif shown or call(Recipes(), "TradeSkillOpen") then
        if C_TradeSkillUI and C_TradeSkillUI.CloseTradeSkill then pcall(C_TradeSkillUI.CloseTradeSkill) end
    elseif wasOpening and why ~= "nothing arrived" then
        -- Asked for, not here yet: if it still arrives soon, close it at once.
        -- (After "nothing arrived" READ_ARRIVE has passed: nothing more comes.)
        reader.lateUntil = GetTime() + READ_LATE
    end
    if not shown then state.silent = false end
    -- The frame hides with the trade skill (Camelot OnTradeSkillClosed). If
    -- it is still up, hide it now or after the fight; it stays parked meanwhile.
    ns.After(0.3, function()
        ns.AfterCombat(function()
            local fr = host()
            if state.silent and fr and fr:IsShown() then HideUIPanel(fr) end
        end, "prof read hide", "profession read hide")
    end, "profession read stop")
    finishRead("stopped: " .. tostring(why))
end

-- The player talked to something (vendor, mailbox, banker...): stop.
-- Opening a profession may be an interaction of its own (ProfessionsFrame's
-- OnHide clears Enum.PlayerInteractionType.Professions): that one is ours.
onInteraction = function(_, kind)
    if not reader.active then return end
    local PIT = Enum and Enum.PlayerInteractionType
    if PIT and not ns.IsSecret(kind) and kind == PIT.Professions then return end
    abortRead("another window opened")
end

local readNext

-- The current profession is saved (or gave up): close it, then the next one.
local function closeCurrent(result)
    stopTimer()
    noteResult(reader.cur, result)
    reader.phase = "closing"
    reader.token = reader.token + 1
    local token = reader.token
    if C_TradeSkillUI and C_TradeSkillUI.CloseTradeSkill then pcall(C_TradeSkillUI.CloseTradeSkill) end
    local fs = host()
    if not (fs and fs:IsShown()) then state.silent = false end
    ns.After(READ_GAP, function()
        if token ~= reader.token or not reader.active then return end
        local f = host()
        if f and f:IsShown() then
            -- Not quiet: the player opened one in the gap. Stop, close nothing.
            if not state.silent then return finishRead("stopped: you opened a profession") end
            if InCombatLockdown() or state.fight then return abortRead("combat") end
            HideUIPanel(f)
        end
        -- The close lands with TRADE_SKILL_CLOSE, which may come late: give
        -- it a moment before the next one, instead of stopping on "open".
        local waited = 0
        local function nextWhenClosed()
            if token ~= reader.token or not reader.active then return end
            if waited < CLOSE_WAIT and whyNotNow(reader.source) == "open" then
                waited = waited + CLOSE_STEP
                ns.After(CLOSE_STEP, nextWhenClosed, "profession read close wait")
                return
            end
            readNext()
        end
        nextWhenClosed()
    end, "profession read next")
end

readNext = function()
    if not reader.active then return end
    reader.i = reader.i + 1
    local item = reader.list and reader.list[reader.i]
    if not item then return finishRead("done") end
    local why = whyNotNow(reader.source)
    if why then
        reader.cur = nil
        local f = host()
        if why == "open" and f and f:IsShown() and not state.silent then
            -- The player's own window: stop without closing it.
            return finishRead("stopped: you opened a profession")
        end
        return abortRead(why)
    end
    reader.cur = item
    reader.phase = "opening"
    reader.token = reader.token + 1
    local token = reader.token
    state.silent = true
    fireRead()
    -- UNVERIFIED (T16): OpenTradeSkill opens it (TRADE_SKILL_SHOW shows the
    -- frame through GameEvent.HandleTradeSkillShow; we park it on show).
    local ok, opened = pcall(C_TradeSkillUI.OpenTradeSkill, item.id)
    if not ok or opened == false then
        state.silent = false
        noteResult(item, ok and "not opened" or ("error " .. tostring(opened)))
        ns.After(READ_GAP, function()
            if token == reader.token then readNext() end
        end, "profession read skip")
        return
    end
    reader.timer = ns.NewTimer(READ_ARRIVE, function()
        if token == reader.token and reader.phase == "opening" then abortRead("nothing arrived") end
    end, "profession read arrive")
end

local function startRead(source, list)
    reader.active = true
    reader.source = source
    reader.list = list
    reader.i = 0
    reader.cur = nil
    ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", onInteraction, "profession read interaction")
    readNext()
end

-- ok, why, detail. ok with why "nothing" when there is nothing to read.
local function tryStart(source)
    local why, detail = whyNotNow(source)
    if why then return false, why, detail end
    local list = toRead(source ~= "login")
    if #list == 0 then
        reader.last = { at = time(), source = source, result = "nothing to read" }
        return true, "nothing"
    end
    startRead(source, list)
    return true
end

local function stopWaiting()
    if reader.pendingTicker then reader.pendingTicker:Cancel() end
    reader.pendingTicker = nil
    reader.pending, reader.pendingWhy, reader.pendingDetail = nil, nil, nil
end

-- Checks every WAIT_EVERY seconds for a quiet moment (no OnUpdate).
local function waitFor(source, why, detail)
    stopWaiting()
    reader.pending, reader.pendingWhy, reader.pendingDetail = source, why, detail
    local tries = 0
    local limit = (source == "login") and WAIT_LOGIN or WAIT_CLICK
    reader.pendingTicker = ns.NewTicker(WAIT_EVERY, function()
        tries = tries + 1
        if reader.active then return end
        local src = reader.pending
        if not src then return stopWaiting() end
        local ok, w, d = tryStart(src)
        if ok then
            stopWaiting()
            fireRead()
            return
        end
        if not WAITABLE[w] or tries >= limit then
            reader.last = { at = time(), source = src, result = "not read: " .. tostring(w) }
            stopWaiting()
            fireRead()
            return
        end
        if w ~= reader.pendingWhy or d ~= reader.pendingDetail then
            reader.pendingWhy, reader.pendingDetail = w, d
            fireRead()
        end
    end, limit, "profession read wait")
    fireRead()
end

-- Reads now, or as soon as it may. source "click" (all crafting professions)
-- or "login" (only missing / out of date ones). Returns ok, message.
function Takeover.ReadProfessions(source)
    source = source or "click"
    if reader.active then return true end
    local ok, why, detail = tryStart(source)
    if ok then
        if reader.pending then stopWaiting() end
        if why == "nothing" then
            fireRead()
            if source == "click" then return true, "This character has no crafting profession to read." end
        end
        return true
    end
    if WAITABLE[why] then
        waitFor(source, why, detail)
        return true, Takeover.ReadStatusText()
    end
    reader.last = { at = time(), source = source, result = "not read: " .. tostring(why) }
    fireRead()
    return false, refusalText(why)
end

-- Recipes.lua saved a scan: the current profession is done.
ns.Listen("RecipesScanned", function()
    if reader.active and (reader.phase == "scanning" or reader.phase == "opening") then
        closeCurrent("saved")
    end
end, "profession read saved")

-- The profession is open and settled: now wait for its scan.
ns.Listen("ProfessionOpened", function()
    if not (reader.active and reader.phase == "opening") then return end
    stopTimer()
    reader.phase = "scanning"
    local token = reader.token
    reader.timer = ns.NewTimer(READ_SCAN, function()
        if token == reader.token and reader.phase == "scanning" then abortRead("scan took too long") end
    end, "profession read scan")
end, "profession read opened")

-- After login or a reload, once the world has loaded and settled.
local function onEnteringWorld()
    ns.Off("PLAYER_ENTERING_WORLD", onEnteringWorld)
    if reader.loginTried then return end
    reader.loginTried = true
    ns.After(READ_SETTLE, function()
        if Data.Get("craft.autoRead") == false then
            reader.last = { at = time(), source = "login", result = "off in settings" }
            return
        end
        if reader.active or reader.pending then return end
        local ok, why, detail = tryStart("login")
        if ok then return end
        if WAITABLE[why] then
            waitFor("login", why, detail)
        else
            reader.last = { at = time(), source = "login", result = "not read: " .. tostring(why) }
        end
    end, "profession read login")
end
ns.On("PLAYER_ENTERING_WORLD", onEnteringWorld, "profession read world")

ns.Listen("SettingsChanged", function(path, value)
    if path == "craft.autoRead" and value == false and reader.pending == "login" then
        stopWaiting()
        fireRead()
    end
end, "profession read setting")

---------------------------------------------------------------------------
-- Events and signals
---------------------------------------------------------------------------

ns.On("TRADE_SKILL_SHOW", function()
    tsSeen = tsSeen + 1
    if state.open and state.ours then scheduleEval() end
    ns.After(0.2, Takeover.RefreshOverlays, "profession buttons open")
end, "profession trade skill show")

-- A switch from one open profession to another may come without a new show.
ns.On("TRADE_SKILL_DATA_SOURCE_CHANGED", function()
    tsSeen = tsSeen + 1
end, "profession data source")

ns.On("TRADE_SKILL_CLOSE", function()
    if state.open and state.ours then scheduleEval() end
    ns.After(0.2, Takeover.RefreshOverlays, "profession buttons close")
end, "profession trade skill close")

ns.On("SKILL_LINES_CHANGED", function()
    ns.Debounce("prof spells", 0.5, function()
        readProfessions()
        Takeover.RefreshOverlays()
    end, "profession spells")
end, "profession skill lines")

ns.Listen("ProfessionOpened", function(skillLineID)
    if skillLineID then state.lastLive = skillLineID end
    if state.open and state.ours then scheduleEval() end
end, "profession opened")

local function onAddonLoaded(_, name)
    if name ~= BLIZZARD_PROF then return end
    installHooks()
    if state.hooked then ns.Off("ADDON_LOADED", onAddonLoaded) end
end
ns.On("ADDON_LOADED", onAddonLoaded, "profession addon loaded")

-- The AH opened or closed: overlays wait for (or no longer need) the confirm press.
ns.Listen("AHOpened", function() Takeover.RefreshOverlays() end, "profession open ah opened")
ns.Listen("AHClosed", function()
    Takeover.ClearConfirm()
    Takeover.RefreshOverlays()
end, "profession open ah closed")

ns.Listen("PlayerReady", function()
    if C_AddOns.IsAddOnLoaded(BLIZZARD_PROF) then
        installHooks()
        if state.hooked then ns.Off("ADDON_LOADED", onAddonLoaded) end
    end
    readProfessions()
    ns.AfterCombat(function() ensureHolder() end, "prof holder", "profession buttons holder")
end, "profession player ready")

-- Closing the main window while it is this visit's face closes the profession.
ns.Listen("WindowHidden", function()
    if state.open and state.ours and state.face and not state.closing then
        state.opened = false   -- it is already hidden
        Takeover.Close()
    end
end, "profession window hidden")

---------------------------------------------------------------------------
-- Owner changes (Settings, Welcome finishing)
---------------------------------------------------------------------------

local function applyOwner()
    local owner = Takeover.Owner()
    ns.Fire("OwnerChanged", "prof", owner)
    if not state.open or state.silent then return end
    if owner == "coffers" and not state.ours then
        if InCombatLockdown() then
            ns.Print("the change applies after this fight, the next time you open a profession.")
            return
        end
        local f = host()
        if foreignView() or (f and parkedByOther(f)) then return end
        state.ours, state.decided = true, true
        state.mode = nil
        park()
        scheduleEval()
    elseif owner ~= "coffers" and state.ours then
        handBack()
    end
end

ns.Listen("SettingsChanged", function(path)
    if path == "owners.prof" or path == "owners" then applyOwner() end
end, "profession owner setting")

ns.Listen("SetupDone", function() applyOwner() end, "profession setup done")

---------------------------------------------------------------------------
-- Probe (read-only): T16, T18, T19 facts.
---------------------------------------------------------------------------

local function yesno(v) return v and "yes" or "no" end

ns.Probe.Register("prof", function(add)
    add("owner setting: %s, effective: %s, DaylightUI profession window on: %s (T18)",
        tostring(wanted()), Takeover.Owner(), yesno(Takeover.DaylightActive()))
    add("frame open: %s, ours this visit: %s, parked: %s, mode: %s, hooks on: %s, closing: %s",
        yesno(state.open), yesno(state.ours), yesno(state.parked), tostring(state.mode),
        yesno(state.hooked), yesno(state.closing))
    add("main window is the face: %s, opened by us: %s, live skill line: %s, last live: %s, foreign view: %s",
        yesno(state.face), yesno(state.opened), tostring(liveSkill()), tostring(state.lastLive), yesno(foreignView()))
    local nAttached, nWanted, nFree = 0, 0, #free
    for _ in pairs(attached) do nAttached = nAttached + 1 end
    for _ in pairs(wantedOpen) do nWanted = nWanted + 1 end
    add("open buttons: %d made, %d attached, %d wanted, %d idle, holder: %s, in combat: %s (T16)",
        #all, nAttached, nWanted, nFree, yesno(holder ~= nil), yesno(InCombatLockdown()))
    add("direct OpenTradeSkill: present %s, tries %d, worked %d, last %s (%s, %s), fallback to secure overlays: %s%s (T16)",
        yesno(tradeSkillAPI()), direct.tries, direct.worked, tostring(direct.last), tostring(direct.lastID),
        direct.lastAt and (tostring(time() - direct.lastAt) .. " s ago") or "never",
        yesno(direct.broken), direct.why and (" (" .. tostring(direct.why) .. ")") or "")
    for p, b in pairs(attached) do
        add("overlay on %s: shown %s, strata %s/%s, level %s over %s, mouse over %s (T16)",
            tostring(p.esTipTitle or p:GetDebugName()), yesno(b:IsShown()), tostring(b:GetFrameStrata()),
            tostring(p:GetFrameStrata()), tostring(b:GetFrameLevel()), tostring(p:GetFrameLevel()),
            yesno(b:IsMouseOver()))
    end
    add("quiet read: active %s (%s %s/%s, %s, phase %s), waiting %s (%s %s), silent visit %s, at login %s (T16)",
        yesno(reader.active), tostring(reader.cur and reader.cur.name), tostring(reader.i),
        tostring(reader.list and #reader.list or 0), tostring(reader.source), tostring(reader.phase),
        tostring(reader.pending), tostring(reader.pendingWhy), tostring(reader.pendingDetail),
        yesno(state.silent), tostring(Data.Get("craft.autoRead") ~= false))
    local lr = reader.last
    add("last read: %s", lr and string.format("%s from %s, %s s ago", tostring(lr.result), tostring(lr.source),
        tostring(time() - (lr.at or time()))) or "none this session")
    for id, r in pairs(reader.results) do
        add("read %s (%s): %s from %s, %s s ago (T16)", tostring(r.name), tostring(id), tostring(r.result),
            tostring(r.source), tostring(time() - (r.at or time())))
    end
    for id, e in pairs(profSpells) do
        if e.craftUI == true then
            add("profession %s (%s) needs a read: %s", tostring(e.name), tostring(id),
                tostring(call(Recipes(), "NeedsRead", id) or "no"))
        end
    end
    local why, detail = whyNotNow("login")
    add("a read could start now: %s%s", why and ("no, " .. why) or "yes", detail and (" (" .. tostring(detail) .. ")") or "")
    for id, e in pairs(profSpells) do
        add("profession %s (%s): spell %s, CanTradeSkillShowCraftingUI %s (T19)",
            tostring(e.name), tostring(id), tostring(e.spellID), tostring(e.craftUI))
    end
    local f = host()
    if not f then
        add("ProfessionsFrame not loaded yet (open a profession, then probe again)")
        return
    end
    local prot, explicit = f:IsProtected()
    add("ProfessionsFrame protected: %s, explicitly: %s (T18)", tostring(prot), tostring(explicit))
    add("shown: %s, alpha: %.2f, scale: %.3f, mouse: %s, strata: %s, BookPage shown: %s",
        yesno(f:IsShown()), f:GetAlpha() or -1, f:GetScale() or -1, yesno(f:IsMouseEnabled()),
        tostring(f:GetFrameStrata()), yesno(f.BookPage and f.BookPage:IsShown()))
    local point, rel, relPoint, x, y = f:GetPoint(1)
    add("point: %s %s %s %s %s (does the panel manager move it? T18)", tostring(point),
        tostring(rel and rel.GetName and rel:GetName()), tostring(relPoint), tostring(x), tostring(y))
    add("in UIPanelWindows: %s", yesno(UIPanelWindows and UIPanelWindows["ProfessionsFrame"]))
end)
