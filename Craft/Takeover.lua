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
-- "Open <profession>" buttons: a profession opens from its spell, which only
-- a secure button may cast from a click. Pooled SecureActionButtonTemplate
-- overlays (no global names) sit on a holder parented to UIParent, never in
-- our windows, and lie over our ordinary placeholder buttons out of combat.
-- They are cleared and hidden as combat starts and put back after it.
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
-- SpellFor(skillLineID), RefreshOverlays().
-- Signals: OwnerChanged("prof", owner), ProfessionFrameShown(mode),
-- ProfessionFrameHidden().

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
}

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

-- Own character, spell known, and the profession has a crafting window.
function Takeover.CanOpen(skillLineID)
    if not skillLineID or not Takeover.SpellFor(skillLineID) then return false end
    local e = profSpells[skillLineID]
    if e and e.craftUI ~= nil then return e.craftUI end
    local key = myKey()
    local cache = key and call(Recipes(), "Get", key, skillLineID)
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
    if decide() then
        park()
        scheduleEval()
    end
end

local function onHostHide()
    local wasOurs = state.ours
    state.open = false
    state.decided = false
    state.ours = false
    state.mode = nil
    state.shownSkill = nil
    state.closing = false
    if wasOurs then
        closeOurViews()
        ns.Fire("ProfessionFrameHidden")
    end
    if state.parked then unpark() end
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

-- Puts (or keeps) an overlay on a placeholder. Out of combat only.
local function place(p)
    if InCombatLockdown() then return false end
    local id = wantedOpen[p]
    local spellID = id and Takeover.SpellFor(id)
    if not spellID or not Takeover.CanOpen(id) or isLive(id) or not p:IsVisible() then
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
    b:SetFrameLevel(math.min(10000, p:GetFrameLevel() + OVERLAY_LEVELS))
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
    -- The mouse reached the placeholder, so it is over its overlay (our
    -- window was raised): lay the overlay back on top. The overlay's own
    -- OnEnter runs this hook too (overlayEnter), when nothing needs to move.
    ns.HookScript(p, "OnEnter", function(self)
        local b = attached[self]
        if not b or not wantedOpen[self] or InCombatLockdown() then return end
        if b:GetFrameStrata() ~= self:GetFrameStrata() or b:GetFrameLevel() <= self:GetFrameLevel() then
            place(self)
        end
    end, "open placeholder enter")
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
-- Events and signals
---------------------------------------------------------------------------

ns.On("TRADE_SKILL_SHOW", function()
    if state.open and state.ours then scheduleEval() end
    ns.After(0.2, Takeover.RefreshOverlays, "profession buttons open")
end, "profession trade skill show")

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
    if not state.open then return end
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
