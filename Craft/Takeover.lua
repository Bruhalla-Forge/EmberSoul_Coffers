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
--   * "book": the BookPage (no trade skill, e.g. the Professions button or
--     key with nothing open). Inside that press we open the character's
--     last used crafting profession (chars[charKey].lastProf) or the first
--     one, so the "craft" face (the compact window) shows every time; the
--     book stays parked meanwhile. Only with no crafting profession, no
--     certain press, combat, a blocked direct open, an open that would close
--     the Auction House, or nothing arriving, our main window shows its
--     Recipes page instead ("The book opens a profession", below).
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
-- Reading quietly, one profession per click: when a click (or our key)
-- shows a Crafting page (settings.craft.autoRead) or presses "Read my
-- professions", the next crafting profession whose recipes are missing or
-- out of date is opened with OpenTradeSkill inside that same click, while
-- the frame is parked and our own windows stay shut (a "silent" visit);
-- Recipes.lua saves it and it closes again. Out of combat, with no other
-- panel open. The Auction House may stay open where the profession fits
-- beside it (fitsBesideAH); where it doesn't, or where an open closed the
-- AH before (saved per build and screen), reads wait for the AH to close
-- and the Open buttons ask twice.
-- OpenTradeSkill is never called from a timer, event or signal: at login
-- Forever refused it (ADDON_ACTION_BLOCKED, 0.2.1). If the game blocks it
-- inside a click too, that is remembered for this client build
-- (EmberSoulCoffersDB.client.directOpenBlocked) and the read becomes a
-- secure "Read <profession>" button casting the profession spell, its
-- PreClick marking the visit silent.
--
-- Rules kept here:
--   * Nothing is parked before Welcome is finished (owner "blizzard" then).
--   * We never park while DaylightUI's profession window is on (one line).
--   * If combat is on when the frame opens, Blizzard's window is left alone.
--   * Every park records an undo, so the fail-safe hands the frame back; the
--     overlays have an undo too. Handing back also puts back the widths of
--     Blizzard's Create / Create All buttons (they fit their text while parked).
--   * While the game runs the window, a small Coffers button on its title bar
--     switches back to ours (updateSwapBack).
--
-- API (contract 8): Takeover.Owner(), DaylightActive(), UseGameWindow(),
-- Close(), IsOpen(), IsParked(), Mode(), AttachOpen(placeholder, skillLineID),
-- DetachOpen(placeholder), SetSpellAttributes(button, spellID), CanOpen(id).
-- Extras: FullWindow() (the compact window's "Full window" link),
-- UseCoffersWindow() (the Coffers button on the game's window),
-- SpellFor(skillLineID), RefreshOverlays(), Open(skillLineID, onFail, confirmKey),
-- NeedsConfirm(), OpenClosesAH(), NoteOpenAtAH(), IsArmed(confirmKey, skillLineID), ClearConfirm(), ConfirmText(id),
-- DirectOpenBroken(), ReadProfessions(source, preferID), ReadState(), ReadStatusText(),
-- ReadButtonInfo(preferID), ReadTipText(), AttachRead(placeholder, skillLineID).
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
    savedWidths = nil,     -- Create / Create All widths before parking (restoreWidths)
    mode = nil,            -- "book" | "craft" while ours
    shownSkill = nil,      -- skill line our craft view shows
    lastLive = nil,        -- last skill line that was open on this character
    face = false,          -- the main window is this visit's face: closing it closes the profession
    opened = false,        -- we opened the main window: closing the profession closes it
    closing = false,       -- Close() ran in combat; the frame hides after the fight
    daylightNoted = false, -- the DaylightUI line was printed this session
    silent = false,        -- this visit is a quiet read: parked, none of our windows
    fight = false,         -- PLAYER_REGEN_DISABLED seen (it fires before the lockdown)
    shownAt = nil,         -- GetTime() of the frame's last show (the book open needs this very frame)
}

-- The book face opening a profession instead (see "The book opens a
-- profession" below). While until is set, evaluate() shows no book face.
local BOOK_OPEN_WAIT = 1.5  -- the trade skill must arrive by then, else the Recipes page
local bookOpen = {
    untilT = nil,          -- GetTime() limit while our open from the book is on its way
    token = 0,
    hooked = false,        -- our post-hook is on ToggleProfessionsBook
    path = nil,            -- probe: which way the last book show went
    why = nil,             -- probe: and why
    at = nil,              -- probe: time() of that
}

-- Opening from our buttons: the direct call, or the secure fallback.
local direct = {
    broken = false,        -- the direct call failed this session: overlays from now on
    why = nil,             -- why it failed (probe)
    state = "untested",    -- "untested" | "works" | "blocked" (probe)
    savedBuild = nil,      -- blocked on this client build (saved): never tried again on it
    tries = 0, worked = 0,
    last = nil, lastAt = nil, lastID = nil,
}
local tsSeen = 0           -- TRADE_SKILL_SHOW / DATA_SOURCE_CHANGED count (open checks)

-- The quiet reader (filled in below). One profession per read.
local reader = {
    active = false, cur = nil, token = 0, source = nil,   -- source "click" | "button" | "spell"
    phase = nil,           -- "opening" | "scanning" | "closing"
    timer = nil,
    serial = 0,            -- counts reads started (the pages toast each new one)
    lateUntil = nil,       -- a stopped open may still arrive until then: close it
    autoTried = {},        -- skillLineID -> true: a page click tried it this session
    autoSkip = nil,        -- why the last page show did not read (probe)
    results = {},          -- skillLineID -> { at, result, source, name }
    last = nil,            -- { at, source, result } of the last read or refusal
}
local abortRead            -- abortRead(why), defined with the reader
local whyNotNow            -- whyNotNow(source), defined with the reader
local beginSpellRead       -- beginSpellRead(skillLineID), defined with the reader
local besideOnShow         -- besideOnShow(), defined with the beside-the-AH sums
local updateSwapBack       -- updateSwapBack(), defined with the game window's Coffers button
local readWish = {}        -- placeholder -> true: its overlay reads (Read <profession>)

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

-- Blizzard's Create and Create All buttons size themselves to their text
-- (UIButtonFitToTextBehaviorMixin:FitToText, SecureUIPanelTemplates.lua:88-92)
-- and never get narrower again (fitTextCanWidthDecrease false,
-- ThreeSliceButtonTemplate.xml:63). Measured while the frame is parked at
-- PARK_SCALE, their text reads far too wide, so after a parked visit Create
-- All stretched across the screen (0.2.3). park() notes their widths and
-- restoreFrame() puts them back, then fits them to their text again once
-- the frame is drawn at its own scale.
local FIT_BUTTONS = { "CreateButton", "CreateAllButton" }
local FIT_DEFAULT_W = 80    -- CreateControls' SetWidth(80) (Blizzard_ProfessionsCrafting.lua:253, 259)
local FIT_MAX_W = 400       -- wider than this is a parked measurement, never a real one

local function fitButtons()
    local f = host()
    local page = f and f.CraftingPage
    local out = {}
    if type(page) ~= "table" then return out end
    for _, key in ipairs(FIT_BUTTONS) do
        local b = page[key]
        if type(b) == "table" and type(b.GetWidth) == "function" and type(b.SetWidth) == "function" then
            out[key] = b
        end
    end
    return out
end

local function saneWidth(w)
    if w == nil or ns.IsSecret(w) or type(w) ~= "number" or w ~= w or w <= 0 or w > FIT_MAX_W then return nil end
    return w
end

-- Out of combat, before the frame shrinks.
local function noteWidths()
    local saved = {}
    for key, b in pairs(fitButtons()) do
        saved[key] = saneWidth(b:GetWidth()) or FIT_DEFAULT_W
    end
    state.savedWidths = saved
end

-- A frame after the scale is back: fit each button to its text (as
-- FitToText does: never narrower), but never to a parked measurement.
local function refitButtons()
    if state.parked or InCombatLockdown() then return end
    for _, b in pairs(fitButtons()) do
        if type(b.GetTextWidth) == "function" then
            local ok, tw = pcall(b.GetTextWidth, b)
            local pad = tonumber(b.fitTextWidthPadding) or 0
            local want = ok and saneWidth(tw) and saneWidth(tw + pad) or nil
            local cur = saneWidth(b:GetWidth())
            if not cur then
                -- Re-inflated after our restore (FitToText never shrinks): repair it.
                b:SetWidth(math.max(FIT_DEFAULT_W, want or FIT_DEFAULT_W))
            elseif want and want > cur then
                b:SetWidth(want)
            end
        end
    end
end

local function restoreWidths()
    local saved = state.savedWidths
    state.savedWidths = nil
    for key, b in pairs(fitButtons()) do
        local w = saved and saved[key]
        local cur = saneWidth(b:GetWidth())
        if w then
            b:SetWidth(w)
        elseif not cur then
            b:SetWidth(FIT_DEFAULT_W)
        end
    end
    if not ns.dead then ns.After(0, refitButtons, "profession buttons refit") end
end

-- Hands the frame back. Plain code: the fail-safe undo runs it after we are off.
local function restoreFrame()
    state.parked = false
    local f = host()
    if not f then return end
    f:SetScale(state.savedScale or 1)
    f:SetAlpha(1)
    f:EnableMouse(true)
    restoreWidths()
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
    noteWidths()
    applyParked()
    state.parked = true
    state.undo = ns.AddUndo("unpark ProfessionsFrame", restoreFrame, true)
    if updateSwapBack then updateSwapBack() end   -- our button on it goes away while parked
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

-- Saves the profession the player last had open on this character
-- (chars[charKey].lastProf), for the book's open. Never a quiet read's.
local function rememberProf(skill)
    if not skill or ns.IsSecret(skill) or state.silent or reader.active then return end
    if not Data.CanWrite() then return end
    local c = Data.Char(true)
    if c and c.lastProf ~= skill then c.lastProf = skill end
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
        if skill then
            state.lastLive = skill
            rememberProf(skill)
        end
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
    if updateSwapBack then updateSwapBack() end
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
    if m == "book" and bookOpen.untilT then
        -- Our open from the book is on its way: no face yet (no flash of
        -- the Recipes page). bookTimeout evaluates again when time is up.
        if GetTime() < bookOpen.untilT then return end
        bookOpen.untilT = nil
    elseif m ~= "book" then
        bookOpen.untilT = nil
    end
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
    state.shownAt = GetTime()
    -- An open or read at the AH: did it take the AH's place?
    if besideOnShow then besideOnShow() end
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
    if updateSwapBack then updateSwapBack() end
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
    if bookOpen.untilT and GetTime() < bookOpen.untilT then
        -- Closed while the Professions button's open was on its way: if it
        -- still arrives, close it quietly instead of popping up again.
        reader.lateUntil = bookOpen.untilT
    end
    bookOpen.untilT = nil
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

-- The swap icon (after its confirm): the game's own profession window from
-- now on. A real choice of the player's (owners.profChosen).
function Takeover.UseGameWindow()
    local parkedInCombat = state.parked and InCombatLockdown()
    Data.Set("owners.profChosen", true)
    Data.Set("owners.prof", "blizzard")   -- SettingsChanged hands the frame back
    if parkedInCombat then
        ns.Print("the game's profession window opens from now on (it shows once this fight ends). Switch back with the Coffers button on its title bar, or in Settings.")
    else
        ns.Print("the game's profession window opens from now on. Switch back with the Coffers button on its title bar, or in Settings.")
    end
end

-- The Coffers button on the game's window: our window from now on, and
-- right away (after the fight in combat). A real choice too.
function Takeover.UseCoffersWindow()
    Data.Set("owners.profChosen", true)
    Data.Set("owners.prof", "coffers")    -- SettingsChanged takes the frame (applyOwner)
    if Takeover.DaylightActive() then
        ns.Print("Daylight UI's profession window is on, so it runs your professions. Turn it off in Daylight UI's options to use Coffers there.")
    end
end

---------------------------------------------------------------------------
-- The "back to Coffers" button on the game's profession window
---------------------------------------------------------------------------
-- Our own child of ProfessionsFrame, made the first time the frame shows
-- with the game running professions, out of combat. It sits left of the
-- close button on the title bar (PortraitFrameTemplate's CloseButton; Camelot
-- puts nothing else there: Camelot/Blizzard_ProfessionsFrame.xml). Shown
-- and hidden out of combat only: ProfessionsFrame may be protected (T18).

local swapBack     -- the button once made

-- Shown while the game runs this visit's profession window: the player picked
-- the game (or DaylightUI while it is off), Welcome is done, and the frame
-- is not parked by us.
local function wantSwapBack()
    local f = host()
    if not (f and f:IsShown()) or state.ours or state.parked then return false end
    local want = wanted()
    if not want then return false end
    return Takeover.Owner() == "blizzard"
end

local function makeSwapBack(f)
    if swapBack then return swapBack end
    local b = UI.IconButton(f, ns.Theme.EMBLEM_PNG, "Use the EmberSoul Coffers profession window",
        function()
            Takeover.UseCoffersWindow()   -- in combat applyOwner says it waits for the fight
        end, { kind = "normal", size = 22, iconSize = 16, keepColor = true,
               desc = "Coffers' profession window opens from now on. Switch back with its swap icon, or in Settings." })
    if type(ns.Theme.SetEmblem) == "function" and b.esIcon then ns.Theme.SetEmblem(b.esIcon) end
    b:Hide()
    local close = f.CloseButton
    if type(close) == "table" and type(close.GetObjectType) == "function" then
        b:SetPoint("RIGHT", close, "LEFT", -2, 0)
        b:SetFrameLevel(math.min(10000, (close:GetFrameLevel() or 1) + 1))
    else
        b:SetPoint("TOPRIGHT", f, "TOPRIGHT", -30, -1)
    end
    swapBack = b
    ns.AddUndo("hide profession swap-back button", function() b:Hide() end, true)
    return b
end

-- Shows or hides it to suit the owner. Out of combat now, else after the fight.
updateSwapBack = function()
    if ns.dead then return end
    if InCombatLockdown() then
        ns.AfterCombat(updateSwapBack, "prof swapback", "profession swap-back button")
        return
    end
    local show = wantSwapBack()
    if show and not swapBack then
        local f = host()
        if not f then return end
        if not ns.Call(makeSwapBack, "profession swap-back button build", f) then return end
    end
    if swapBack then swapBack:SetShown(show and true or false) end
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
    -- The spell opens it beside the AH: if the AH closes right after, it didn't fit.
    if p and not readWish[p] then Takeover.NoteOpenAtAH() end
    if p and type(p.esAfterOpen) == "function" then p.esAfterOpen(p) end
end

-- A "Read <profession>" overlay: before the secure click casts the spell,
-- mark the visit silent so the profession opens out of sight. If a read
-- may not start now, the press casts nothing (attributes may change in a
-- PreClick out of combat; SecureActionButton_OnClick reads them after it).
local function overlayPreClick(self)
    local p = self.esPlaceholder
    if not (p and readWish[p]) then return end
    if beginSpellRead(wantedOpen[p]) then return end
    if not InCombatLockdown() then
        self:SetAttribute("type", nil)
        ns.After(0, Takeover.RefreshOverlays, "read button refresh")
    end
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
    ns.HookScript(b, "PreClick", overlayPreClick, "read button preclick")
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
    local skip
    if readWish[p] then
        -- "Read <profession>": only while a quiet read may start now.
        skip = not direct.broken or not spellID or reader.active or isLive(id) or not p:IsVisible()
            or (type(p.IsEnabled) == "function" and not p:IsEnabled()) or whyNotNow("spell") ~= nil
    else
        -- While the Auction House is open the first press must reach the
        -- placeholder (it asks to confirm); the overlay comes once it is armed.
        -- While a quiet read runs, a press must reach the placeholder too
        -- (Takeover.Open stops the read and asks for another press): a spell
        -- cast now would open the profession parked, as part of the read.
        local waitConfirm = Takeover.NeedsConfirm() and not Takeover.IsArmed(p, id)
        skip = not direct.broken or not spellID or not Takeover.CanOpen(id) or isLive(id) or not p:IsVisible()
            or waitConfirm or reader.active
    end
    if skip then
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
    readWish[placeholder] = nil
    hookPlaceholder(placeholder)
    if InCombatLockdown() then return false end
    return place(placeholder)
end

-- The same for a "Read <profession>" button (only used once the direct open
-- is blocked): the overlay casts the spell and its PreClick makes the visit
-- a quiet read. Shown only while a read may start.
function Takeover.AttachRead(placeholder, skillLineID)
    if ns.dead or type(placeholder) ~= "table" or type(placeholder.GetObjectType) ~= "function" then return false end
    if not skillLineID then
        Takeover.DetachOpen(placeholder)
        return false
    end
    wantedOpen[placeholder] = skillLineID
    readWish[placeholder] = true
    hookPlaceholder(placeholder)
    if InCombatLockdown() then return false end
    return place(placeholder)
end

function Takeover.DetachOpen(placeholder)
    if not placeholder then return end
    wantedOpen[placeholder] = nil
    readWish[placeholder] = nil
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

-- This client's build number (GetBuildInfo: BuildDocumentation.lua), or nil.
local function clientBuild()
    if type(GetBuildInfo) ~= "function" then return nil end
    local ok, _, build = pcall(GetBuildInfo)
    if ok and build ~= nil and not ns.IsSecret(build) then return tostring(build) end
    return nil
end

-- The game blocked our OpenTradeSkill. From now on the secure spell
-- overlays, and (persist) never again on this client build: the player
-- never sees that error twice. Persist only when the call surely ran
-- inside a press of the player's. quiet: no chat line (the press was the
-- game's Professions button, where "press the button again" makes no sense).
local function markBlocked(why, persist, quiet)
    direct.state = "blocked"
    local build = clientBuild()
    if persist and build and Data.db and not Data.readOnly then
        if type(Data.db.client) ~= "table" then Data.db.client = {} end
        Data.db.client.directOpenBlocked = build
        direct.savedBuild = build
    end
    local f = host()
    if not (f and f:IsShown()) then state.silent = false end
    local first = not direct.broken
    useFallback("blocked: " .. tostring(why))
    if first and not quiet then
        ns.Print("the game doesn't let addons open professions directly, so Coffers uses each profession's own spell instead. Press the button again.")
    end
end

-- Our OpenTradeSkill call in flight: ADDON_ACTION_BLOCKED / _FORBIDDEN are
-- synchronous (RestrictedActionsDocumentation.lua; payload addon name,
-- function: GameEvent.HandleActionBlocked passes arg1 to
-- AddonTooltip_ActionBlocked(addon)). The function reads "UNKNOWN()" on
-- Forever, so any refusal for us while the call runs counts.
local opening = { now = false, blocked = nil, at = nil, sure = false, quiet = false }

local function onActionRefused(event, addon, fn)
    if addon ~= ADDON then return end
    local how = ((event == "ADDON_ACTION_FORBIDDEN") and "forbidden " or "blocked ") .. tostring(fn)
    if opening.now then
        opening.blocked = how
    elseif opening.at and opening.at == GetTime() and direct.state ~= "blocked" then
        -- Came just after the call returned, in the same frame.
        markBlocked(how, opening.sure, opening.quiet)
        if reader.active and reader.phase == "opening" and reader.source ~= "spell" then abortRead("blocked") end
    end
end
ns.On("ADDON_ACTION_BLOCKED", onActionRefused, "profession open blocked")
ns.On("ADDON_ACTION_FORBIDDEN", onActionRefused, "profession open forbidden")

-- The only place that calls OpenTradeSkill, always inside a press of the
-- player's (an OnClick, or a page shown by one). sure: the press is certain.
-- quiet: a block prints no chat line. Returns ok, result, blocked.
local function callOpen(skillLineID, sure, quiet)
    -- Blocked on this client (saved or caught this session): never again.
    if direct.state == "blocked" then return false, "blocked", true end
    opening.now, opening.blocked, opening.at, opening.sure = true, nil, GetTime(), sure and true or false
    opening.quiet = quiet and true or false
    direct.tries = direct.tries + 1
    local ok, res = pcall(C_TradeSkillUI.OpenTradeSkill, skillLineID)
    opening.now = false
    direct.lastAt, direct.lastID = time(), skillLineID
    if opening.blocked then
        direct.last = opening.blocked
        markBlocked(opening.blocked, sure, quiet)
        return false, opening.blocked, true
    end
    direct.last = ok and ("returned " .. tostring(res)) or ("error " .. tostring(res))
    return ok, res, false
end

-- Saved: blocked on this very build. Read before any button is placed.
ns.Listen("DataReady", function(db)
    local saved = type(db) == "table" and type(db.client) == "table" and db.client.directOpenBlocked or nil
    local build = clientBuild()
    if saved ~= nil and build ~= nil and tostring(saved) == build then
        direct.broken = true
        direct.state = "blocked"
        direct.savedBuild = build
        direct.why = "blocked on build " .. build .. " (saved)"
    end
end, "profession open saved block")

local openToken = 0

local function againText(skillLineID)
    return "Press again to open " .. profName(skillLineID) .. "."
end

-- The direct call. Out of combat, from an ordinary click. sure (default
-- true): a block is saved for this build; false keeps it to this session.
-- quiet: a block prints no chat line.
local function doOpen(skillLineID, onFail, sure, quiet)
    if sure == nil then sure = true end
    if InCombatLockdown() or state.fight then return false, "After combat" end
    if isLive(skillLineID) then return true end
    if direct.state == "blocked" then
        -- The press reached the placeholder, not its spell overlay: put the
        -- overlay back on top for the next press; no direct call.
        Takeover.RefreshOverlays()
        return false, againText(skillLineID)
    end
    if not tradeSkillAPI() then
        useFallback("OpenTradeSkill missing")
        return false, againText(skillLineID)
    end
    reader.lateUntil = nil   -- this open is the player's, not a stopped read's
    local seen = tsSeen
    -- UNVERIFIED (T16b): OpenTradeSkill from an ordinary click opens this
    -- character's profession on Forever (it is refused from a timer).
    local ok, opened, blocked = callOpen(skillLineID, sure, quiet)
    if blocked then return false, againText(skillLineID) end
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
            if direct.state ~= "blocked" then direct.state = "works" end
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
-- Beside the Auction House: does a profession fit, or does it close the AH?
---------------------------------------------------------------------------

-- The AH is a "doublewide" panel (pushable 0, Blizzard_AuctionHouseFrame.lua:8)
-- and ProfessionsFrame a pushable "left" one with checkFit
-- (Blizzard_ProfessionsRegistration.lua). FramePositionDelegate:ShowUIPanel
-- (UIParentPanelManager.lua:313-330) first scales the profession frame to
-- fit (UpdateScaleForFit sets its scale to 1 or less, so parking it before
-- the open changes nothing), then puts it in the right slot beside the AH
-- if CanShowRightUIPanel passes, else in the left slot, which hides (and so
-- closes) the AH. SetUIPanel("right") then re-places everything
-- (UpdateUIPanelPositions:616), working RIGHT_OFFSET out again from the AH's
-- own width and scale (ours parks it at 0.01) and checking the fit again.
-- We redo both checks read-only: layout attributes, UIPanelWindows and the
-- frames' sizes. Blizzard's GetUIPanelWidth is not called: on a frame the
-- manager hasn't shown yet it writes the frame's layout attributes.
local PROF_PANEL_WIDTH = 750   -- Camelot's professionsFrameWidthOverride (Blizzard_Professions/Camelot/Blizzard_ProfessionsFrame.lua:1)
local CHECK_FIT_EXTRA = 20     -- CHECK_FIT_DEFAULT_EXTRA_WIDTH (UIParentPanelManager.lua:29)
local AH_CLOSE_WAIT = 2        -- an open at the AH counts as pending this long (until the profession shows)

local beside = {
    savedKey = nil,        -- client.readClosesAH (saved)
    last = nil,            -- the last fit sum (probe)
    openAt = nil,          -- GetTime() of an open at the AH (pending until the profession shows)
    openFit = false,       -- that open was expected to fit beside the AH
    session = false,       -- an open closed the AH this session
    ahHideAt = nil,        -- GetTime() of the AH frame's last hide
    showAt = nil,          -- GetTime() of a profession show that an open or read at the AH caused
    showKind = nil,        -- "open" | "read" for that show, until judged
    showFit = false,       -- that show was expected to fit beside the AH
}

local function num(v)
    if v == nil or ns.IsSecret(v) then return nil end
    return tonumber(v)
end

-- A frame's panel-manager attribute, read only: the frame's own copy once
-- the manager has set it, else the UIPanelWindows entry it is copied from.
local function panelAttr(f, frameName, name)
    if f and type(f.GetAttribute) == "function" then
        local ok, defined = pcall(f.GetAttribute, f, "UIPanelLayout-defined")
        if ok and defined and not ns.IsSecret(defined) then
            local ok2, v = pcall(f.GetAttribute, f, "UIPanelLayout-" .. name)
            if ok2 then return v end
        end
    end
    local t = type(UIPanelWindows) == "table" and UIPanelWindows[frameName]
    if type(t) == "table" then return t[name] end
    return nil
end

-- The screen's key for the saved flag: client build and the panel space.
local function screenKey(maxW)
    local build = clientBuild()
    if not (build and maxW) then return nil end
    return build .. "@" .. tostring(math.floor(maxW + 0.5))
end

-- true / false: a profession opens beside the AH (it stays open); nil when
-- the sums can't be done. Second value: the numbers (probe).
local function fitsBesideAH()
    local info = {}
    if type(GetUIPanelLayoutAttribute) ~= "function" or type(GetMaxUIPanelsWidth) ~= "function" then
        info.why = "layout functions missing"
        return nil, info
    end
    local okM, maxW = pcall(GetMaxUIPanelsWidth)
    local okR, stored = pcall(GetUIPanelLayoutAttribute, "RIGHT_OFFSET")
    local okL, leftOff = pcall(GetUIPanelLayoutAttribute, "LEFT_OFFSET")
    maxW, stored, leftOff = okM and num(maxW), okR and num(stored), okL and num(leftOff)
    if not (maxW and stored and leftOff) then
        info.why = "layout numbers unreadable"
        return nil, info
    end
    -- The profession panel's width once ShowUIPanel has scaled it to fit
    -- (only the width ratio: a height ratio could only make it narrower).
    local pf = host()
    local w = num(panelAttr(pf, "ProfessionsFrame", "width"))
    if not w and pf then w = num(pf:GetWidth()) end
    if not w or w <= 0 then w = PROF_PANEL_WIDTH end
    w = w + (num(panelAttr(pf, "ProfessionsFrame", "extraWidth")) or 0)
    local fitExtra = num(panelAttr(pf, "ProfessionsFrame", "checkFitExtraWidth")) or CHECK_FIT_EXTRA
    local parentW = num(UIParent:GetWidth())
    local scale = 1
    if parentW and parentW > 0 and (w + fitExtra) > 0 then
        local r = parentW / (w + fitExtra)
        if r < 1 then scale = r end
    end
    local profW = w * scale
    -- RIGHT_OFFSET as UpdateUIPanelPositions works it out again from the AH.
    local again = stored
    local ah = _G.AuctionHouseFrame
    if type(ah) == "table" and type(ah.GetWidth) == "function" then
        local aw = num(panelAttr(ah, "AuctionHouseFrame", "width")) or num(ah:GetWidth()) or 0
        aw = aw + (num(panelAttr(ah, "AuctionHouseFrame", "extraWidth")) or 0)
        local as = num(ah:GetScale()) or 1
        again = leftOff + aw * as + (num(panelAttr(ah, "AuctionHouseFrame", "xoffset")) or 0)
    end
    local need = math.max(stored, again) + profW
    info.maxW, info.stored, info.again, info.profW, info.scale, info.need = maxW, stored, again, profW, scale, need
    info.key = screenKey(maxW)
    return need <= maxW, info
end

-- Opening a profession now would close the Auction House: it is open, and
-- either the profession doesn't fit beside it or it closed it before on
-- this build and screen (saved). Not open: false.
local function openClosesAH()
    if not call(ns.AH, "IsOpen") then return false end
    local fits, info = fitsBesideAH()
    beside.last = info
    if fits ~= true then return true end
    if beside.session then return true end
    if beside.savedKey ~= nil and beside.savedKey == info.key then return true end
    return false
end
Takeover.OpenClosesAH = openClosesAH

-- Saves that opening a profession closed the AH on this build and screen;
-- from now on the old way: close it first (reads), press twice (Open).
-- Returns true the first time this session (the caller's chat line).
local function rememberAHCloses()
    local first = not beside.session
    beside.session = true   -- this session, even if the key can't be worked out
    local _, info = fitsBesideAH()
    local key = info.key
    if key and beside.savedKey ~= key then
        beside.savedKey = key
        if Data.db and not Data.readOnly then
            if type(Data.db.client) ~= "table" then Data.db.client = {} end
            Data.db.client.readClosesAH = key
        end
    end
    return first
end

-- A profession opened beside the AH and the AH stayed: forget that it
-- closed it before (this session and saved), so one press opens again.
local function forgetAHCloses()
    beside.session = false
    if beside.savedKey == nil then return end
    beside.savedKey = nil
    if Data.db and not Data.readOnly and type(Data.db.client) == "table" then
        Data.db.client.readClosesAH = nil
    end
end

-- An open at the AH just went out (our button or its spell overlay):
-- pending until the profession shows (besideOnShow judges it then).
local function noteOpenAtAH()
    if not call(ns.AH, "IsOpen") then return end
    beside.openAt = GetTime()
    beside.openFit = not openClosesAH()
end
Takeover.NoteOpenAtAH = noteOpenAtAH

-- The profession took the AH's place (judged once per show). Only news
-- where the sums said it fits (else closing the AH was expected).
local function tookAHPlace()
    local kind, fit = beside.showKind, beside.showFit
    beside.showKind = nil
    if not kind or not fit then return end
    if rememberAHCloses() then
        if kind == "read" then
            ns.Print("Reading closed the auction house on this screen; Coffers will wait until you close it from now on.")
        else
            ns.Print("Opening a profession closed the auction house on this screen; Coffers will ask first from now on.")
        end
    end
end

-- The profession frame showed. When an open or read at the AH caused it,
-- judge the fit: the panel manager hides the AH in the same call as the
-- profession's show, before it (SetUIPanel "left", or UpdateUIPanelPositions
-- finding the right slot too narrow), so a misfit is an AH hide in this
-- same frame. The AH still up: it fit.
besideOnShow = function()
    local now = GetTime()
    local kind, fit
    if reader.active and reader.atAH then
        kind, fit = "read", true   -- reads only start at the AH where it fits
    elseif beside.openAt and now - beside.openAt <= AH_CLOSE_WAIT then
        kind, fit = "open", beside.openFit
    end
    beside.openAt = nil
    if not kind then
        beside.showAt, beside.showKind = nil, nil
        return
    end
    beside.showAt, beside.showKind, beside.showFit = now, kind, fit
    if beside.ahHideAt == now then
        tookAHPlace()
        return
    end
    local ah = _G.AuctionHouseFrame
    if type(ah) == "table" and type(ah.IsShown) == "function" and ah:IsShown() and call(ns.AH, "IsOpen") then
        forgetAHCloses()
    end
end

-- The AH frame hid. In the same frame as a profession show from an open
-- at the AH (in case the order is ever the other way round): a misfit.
local function besideOnAHHide()
    local now = GetTime()
    beside.ahHideAt = now
    local f = host()
    if beside.showKind and beside.showAt == now and f and f:IsShown() then tookAHPlace() end
end

ns.Listen("DataReady", function(db)
    local saved = type(db) == "table" and type(db.client) == "table" and db.client.readClosesAH or nil
    beside.savedKey = type(saved) == "string" and saved or nil
end, "profession beside ah saved")

---------------------------------------------------------------------------
-- Two presses while opening would close the Auction House
---------------------------------------------------------------------------

-- Where a profession can't open beside the Auction House (openClosesAH),
-- each "Open <profession>" button (its confirm key: the button itself, or
-- a name for the key binding) asks first: the first press only arms it, a
-- second press on the same key for the same profession within CONFIRM_TIME
-- opens it. Where it fits beside the AH, or away from the AH: one press.
local CONFIRM_TIME = 5
local confirm = { key = nil, skill = nil, timer = nil }

function Takeover.NeedsConfirm()
    return openClosesAH() and true or false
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
        -- The player wants a profession now: stop reading. Opening waits for
        -- the next press (it may only happen inside a press, never later).
        abortRead("you opened a profession")
        return false, againText(skillLineID)
    end
    -- An open at the AH: noted before the call, which may show the
    -- profession (and close the AH) before it returns.
    local atAH = call(ns.AH, "IsOpen") and not isLive(skillLineID)
    if atAH then noteOpenAtAH() end
    local ok, msg = doOpen(skillLineID, onFail)
    if atAH and not ok then beside.openAt = nil end
    return ok, msg
end

---------------------------------------------------------------------------
-- Reading a profession quietly: one per press (a click that shows a
-- Crafting page, or "Read my professions"). Never from a timer or event.
---------------------------------------------------------------------------

local READ_ARRIVE = 5      -- the trade skill must open and settle by then
local READ_SCAN = 20       -- and its recipes be saved by then
local READ_LATE = 1.5      -- a stopped open that may still arrive is closed until then
-- A Crafting page shown inside a click (GetMouseButtonClicked), or in the
-- same frame as a mouse press (GLOBAL_MOUSE_DOWN / _UP, SystemDocumentation.lua)
-- or our toggle key, counts as shown by the player (PageShown listener below).
local CRAFT_PAGES = { recipes = true, make = true }

-- Frames that count as "something is open" besides the panel manager's slots.
local BUSY_FRAMES = { "AuctionHouseFrame", "MailFrame", "BankFrame", "MerchantFrame", "ClassTrainerFrame",
                      "GossipFrame", "QuestFrame", "TradeFrame", "LootFrame", "ProfessionsCustomerOrdersFrame",
                      "GuildBankFrame", "ItemUpgradeFrame" }
local PANEL_SLOTS = { "left", "center", "right", "doublewide", "fullscreen" }

-- The name of an open panel, or nil. GetUIPanel(key): UIParentPanelManager.lua:946.
-- The Auction House counts only where opening a profession would close it
-- (openClosesAH); where one fits beside it, the read goes ahead.
local function busyPanel()
    local ahOpen = call(ns.AH, "IsOpen") and true or false
    if ahOpen and openClosesAH() then return "AuctionHouseFrame" end
    local ah = _G.AuctionHouseFrame
    if type(GetUIPanel) == "function" then
        for _, key in ipairs(PANEL_SLOTS) do
            local ok, f = pcall(GetUIPanel, key)
            if ok and type(f) == "table" and not (ahOpen and f == ah) then
                local name = f.GetName and f:GetName()
                return name or key
            end
        end
    end
    for _, name in ipairs(BUSY_FRAMES) do
        local f = _G[name]
        if type(f) == "table" and not (ahOpen and f == ah) and type(f.IsShown) == "function" and f:IsShown() then
            return name
        end
    end
    return nil
end

-- nil when a read may start now, else a reason key (and a detail).
whyNotNow = function(source)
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
    if source ~= "spell" and not tradeSkillAPI() then return "api" end
    local f = host()
    if state.open or (f and f:IsShown()) or call(Recipes(), "TradeSkillOpen") then return "open" end
    local Q = ns.Craft.Queue
    if Q and type(Q.CurrentRun) == "function" and Q.CurrentRun() then return "crafting" end
    local panel = busyPanel()
    if panel then return "panel", panel end
    return nil
end

-- This character's crafting professions that need a read, sorted by name.
local function unreadList()
    if not next(profSpells) then readProfessions() end
    local out = {}
    for id, e in pairs(profSpells) do
        if e.craftUI == true then
            local why = call(Recipes(), "NeedsRead", id)
            if why then out[#out + 1] = { id = id, name = e.name, why = why } end
        end
    end
    table.sort(out, function(a, b)
        if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
        return a.id < b.id
    end)
    return out
end

-- Whether this character has a crafting profession: true, false (none, or
-- only ones without a crafting window), nil while one is still unknown.
function Takeover.HasCraftingProfession()
    if not next(profSpells) then readProfessions() end
    local unknown = false
    for _, e in pairs(profSpells) do
        if e.craftUI == true then return true end
        if e.craftUI == nil then unknown = true end
    end
    if unknown then return nil end
    return false
end

-- The next unread profession (skipID: not that one; skipTried: not one a
-- page click already tried this session).
local function nextUnread(skipID, skipTried)
    for _, item in ipairs(unreadList()) do
        if item.id ~= skipID and not (skipTried and reader.autoTried[item.id]) then return item end
    end
    return nil
end

-- What a press reads: the next unread profession, else preferID (one of
-- this character's crafting professions, read again on request).
local function pickItem(preferID)
    local item = nextUnread()
    if item then return item end
    local e = preferID and profSpells[preferID]
    if e and e.craftUI == true then return { id = preferID, name = e.name } end
    return nil
end

-- The read button's name for an item.
local function buttonName(item)
    if direct.broken and item then return "Read " .. tostring(item.name) end
    return "Read my professions"
end

local function readState()
    local cur = reader.cur
    return {
        active = reader.active, name = cur and cur.name, skillLineID = cur and cur.id,
        source = reader.source, phase = reader.phase, serial = reader.serial, last = reader.last,
    }
end
Takeover.ReadState = readState

local function fireRead() ns.Fire("ProfessionReadChanged", readState()) end

-- A reason a read had to wait can end with no other signal (fight over,
-- window closed, landed, alive again, craft done, professions changed):
-- tell the pages again, a moment later so the closing frame is gone.
local refireToken = 0
local function refireSoon()
    refireToken = refireToken + 1
    local token = refireToken
    ns.After(0.2, function()
        if token == refireToken and not reader.active then fireRead() end
    end, "profession read refire")
end
ns.On("PLAYER_REGEN_ENABLED", refireSoon, "profession read after combat")
ns.On("PLAYER_INTERACTION_MANAGER_FRAME_HIDE", refireSoon, "profession read window closed")
ns.On("PLAYER_CONTROL_GAINED", refireSoon, "profession read landed")
ns.On("PLAYER_ALIVE", refireSoon, "profession read alive")
ns.On("PLAYER_UNGHOST", refireSoon, "profession read unghost")
ns.Listen("CraftStopped", refireSoon, "profession read craft stopped")

-- Why a press can't read now, for the pages (nil when it can).
local function waitText(why, detail, item)
    local press = "press " .. buttonName(item)
    if why == "combat" then return "In combat. After the fight, " .. press .. "." end
    if why == "panel" then
        if detail == "AuctionHouseFrame" then
            return "On this screen a profession can't open next to the auction house. Close the auction house, then "
                .. press .. "."
        end
        return "Close the open window, then " .. press .. "."
    end
    if why == "crafting" then return "Crafting now. When it's done, " .. press .. "." end
    if why == "dead" then return "Not while dead." end
    if why == "taxi" then return "Not while flying. When you land, " .. press .. "." end
    if why == "open" and state.mode == "book" then return "Close the professions book, then " .. press .. "." end
    return nil
end

local function refusalText(why)
    if why == "setup" then return "Finish the welcome first." end
    if why == "readonly" then return "Coffers can't save right now." end
    if why == "daylight" then return "Daylight UI runs your professions: open one there to save it." end
    if why == "api" then return "Open a profession once to save its recipes." end
    if why == "off" then return "EmberSoul Coffers is off." end
    if why == "open" then return "A profession is open: its recipes are saved as you look." end
    return "Can't read right now."
end

-- One line for the pages while a read runs, or why a press can't read now
-- while a profession is still unread; else nil.
function Takeover.ReadStatusText()
    if reader.active and reader.cur then
        return string.format("Reading %s%s out of sight, a moment", tostring(reader.cur.name or "?"), ELLIPSIS)
    end
    local item = nextUnread()
    if not item then return nil end
    local why, detail = whyNotNow(direct.broken and "spell" or "button")
    if not why then return nil end
    return waitText(why, detail, item) or refusalText(why)
end

-- The read button: label, enabled, and (once the direct open is blocked)
-- the skill line its secure overlay reads; nil otherwise.
function Takeover.ReadButtonInfo(preferID)
    local item = pickItem(preferID)
    local why, detail = whyNotNow(direct.broken and "spell" or "button")
    local label = buttonName(item)
    if why == "panel" and detail == "AuctionHouseFrame" then label = "Close the auction house to read" end
    local enabled = why == nil and item ~= nil and not reader.active
    if enabled and direct.broken and not Takeover.SpellFor(item.id) then enabled = false end
    local wish = (enabled and direct.broken) and item.id or nil
    return label, enabled, wish
end

-- The read button's tooltip body.
function Takeover.ReadTipText(preferID)
    local item = pickItem(preferID)
    local why, detail = whyNotNow(direct.broken and "spell" or "button")
    if why then return waitText(why, detail, item) or refusalText(why) end
    if not item then
        if Takeover.HasCraftingProfession() == false then return "This character has no crafting profession yet." end
        return "Your crafting professions are all read."
    end
    local tip = "Opens " .. tostring(item.name) .. " out of sight for a moment and saves its recipes. One profession per press."
    if call(ns.AH, "IsOpen") then tip = tip .. " The auction house stays open." end
    return tip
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
    reader.atAH = false
    reader.last = { at = time(), source = reader.source, result = result }
    -- Quiet only while our frame is still up (the hide job needs it);
    -- otherwise the player's next open would be taken for a read.
    local f = host()
    if not (f and f:IsShown()) then state.silent = false end
    ns.Off("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", onInteraction)
    fireRead()
    -- A "Read <profession>" overlay may go back on (or move to the next one).
    ns.After(0.2, Takeover.RefreshOverlays, "read buttons after read")
end

local function noteResult(item, result)
    if not item then return end
    reader.results[item.id] = { at = time(), result = result, source = reader.source, name = item.name }
end

local REASONS = {
    ["nothing arrived"] = "it didn't open",
    ["scan took too long"] = "its recipes took too long",
    ["combat"] = "combat started",
    ["another window opened"] = "another window opened",
    ["closed"] = "its window was closed",
    ["you opened a profession"] = "you opened a profession",
    ["blocked"] = "the game blocked it",
    ["not opened"] = "the game didn't open it",
    ["auction house closed"] = "it closed the auction house",
}

local function recipeCount(skillLineID)
    local key = myKey()
    local p = key and call(Recipes(), "Get", key, skillLineID)
    local n = 0
    if type(p) == "table" and type(p.recipes) == "table" then
        for _ in pairs(p.recipes) do n = n + 1 end
    end
    return n
end

-- The chat line when a read ends, and which profession is still unread.
local function announce(item, result)
    if not item then return end
    if result == "saved" then
        ns.Print("Read %s: %d recipes.", tostring(item.name), recipeCount(item.id))
    else
        ns.Print("%s couldn't be read: %s.", tostring(item.name), REASONS[result] or tostring(result))
    end
    local nxt = nextUnread(item.id)
    if nxt then
        if direct.broken then
            ns.Print("%s is still unread: press Read %s on the Crafting page.", tostring(nxt.name), tostring(nxt.name))
        else
            ns.Print("%s next time you click Crafting, or press Read my professions.", tostring(nxt.name))
        end
    end
end

-- Stops the read: closes what it opened and hands the frame back.
-- quiet: no chat line (the caller prints its own).
abortRead = function(why, quiet)
    if not reader.active then return end
    local item = reader.cur
    stopTimer()
    reader.token = reader.token + 1
    noteResult(item, "stopped: " .. tostring(why))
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
    elseif wasOpening and why ~= "nothing arrived" and why ~= "blocked" then
        -- Asked for, not here yet: if it still arrives soon, close it at once.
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
    if not quiet then announce(item, why) end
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

-- The profession is saved: close it (closing may run from events and
-- timers; only opening needs the press).
local function closeCurrent(result)
    local item = reader.cur
    stopTimer()
    noteResult(item, result)
    reader.phase = "closing"
    reader.token = reader.token + 1
    if C_TradeSkillUI and C_TradeSkillUI.CloseTradeSkill then pcall(C_TradeSkillUI.CloseTradeSkill) end
    local fs = host()
    if not (fs and fs:IsShown()) then state.silent = false end
    -- Backup: the frame must not stay up while parked.
    ns.After(0.3, function()
        ns.AfterCombat(function()
            local f = host()
            if state.silent and f and f:IsShown() then HideUIPanel(f) end
        end, "prof read hide", "profession read hide")
    end, "profession read close")
    finishRead(result)
    announce(item, result)
end

-- Starts the bookkeeping for one read; the open itself is the caller's.
local function beginRead(source, item)
    stopTimer()
    reader.active = true
    reader.source = source
    reader.cur = item
    reader.phase = "opening"
    reader.serial = reader.serial + 1
    reader.token = reader.token + 1
    reader.lateUntil = nil
    reader.atAH = call(ns.AH, "IsOpen") and true or false   -- read beside the AH (close check)
    state.silent = true
    ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", onInteraction, "profession read interaction")
    local token = reader.token
    reader.timer = ns.NewTimer(READ_ARRIVE, function()
        if token == reader.token and reader.phase == "opening" then
            -- The direct call did nothing: the spell overlays from now on
            -- (this session only; only a real block is saved).
            if reader.source ~= "spell" and direct.state ~= "works" then
                direct.last = "read: nothing arrived"
                useFallback(direct.last)
            end
            abortRead("nothing arrived")
        end
    end, "profession read arrive")
    -- The "Open <profession>" overlays come off during the read (place).
    -- A frame later: this may run inside a secure overlay's PreClick, whose
    -- spell must cast before anything touches the overlays.
    ns.After(0, Takeover.RefreshOverlays, "overlays during read")
end

-- The direct read, inside the press. sure: the press is certain (our own
-- OnClick). Returns ok, message.
local function startDirectRead(source, item, sure)
    beginRead(source, item)
    -- UNVERIFIED (T16b): OpenTradeSkill inside a press opens it (TRADE_SKILL_SHOW
    -- shows the frame through GameEvent.HandleTradeSkillShow; we park it on show).
    local ok, opened, blocked = callOpen(item.id, sure)
    if blocked then
        abortRead("blocked")
        local label = Takeover.SpellFor(item.id) and ("Read " .. tostring(item.name)) or "Read my professions"
        return false, "Press " .. label .. " to read it."
    end
    if not ok or opened == false then
        -- item is one of this character's (profSpells): the call failed,
        -- so the spell overlays from now on, this session.
        useFallback(direct.last)
        abortRead("not opened")
        local label = Takeover.SpellFor(item.id) and ("Read " .. tostring(item.name)) or "Read my professions"
        return false, tostring(item.name) .. " couldn't be read: the game didn't open it. Press " .. label .. " to try again."
    end
    fireRead()
    return true, Takeover.ReadStatusText()
end

-- The secure "Read <profession>" overlay's PreClick (blocked builds): the
-- spell cast right after opens it; we only mark it quiet. true = go ahead.
beginSpellRead = function(skillLineID)
    if ns.dead or not skillLineID or reader.active or whyNotNow("spell") then return false end
    beginRead("spell", { id = skillLineID, name = profName(skillLineID) })
    -- Signalled a moment later: nothing may touch the button's attributes
    -- before its secure click has cast the spell.
    ns.After(0, fireRead, "profession read spell start")
    return true
end

-- "Read my professions" (the pages' button, inside its OnClick). Reads the
-- next unread profession, or preferID again when all are read.
-- Returns ok, message.
function Takeover.ReadProfessions(source, preferID)
    source = (source == "click") and "click" or "button"
    if reader.active then return true, Takeover.ReadStatusText() end
    local item = pickItem(preferID)
    local why, detail = whyNotNow(direct.broken and "spell" or source)
    if why then
        reader.last = { at = time(), source = source, result = "not read: " .. tostring(why) }
        fireRead()
        return false, waitText(why, detail, item) or refusalText(why)
    end
    if not item then return true, "Your crafting professions are all read." end
    if direct.broken then
        -- The secure overlay takes the next press (it is put back on top).
        ns.After(0, Takeover.RefreshOverlays, "read button refresh")
        return false, "Press " .. buttonName(item) .. " again."
    end
    return startDirectRead(source, item, true)
end

-- A different profession arrived while reading: the player opened it (his
-- spellbook, action bar, or a press during the read). Stop the read without
-- closing it and let his window show. true = it was another line.
local function otherLineArrived(line)
    local cur = reader.cur and reader.cur.id
    if type(line) ~= "number" or type(cur) ~= "number" or line == cur then return false end
    state.silent = false
    abortRead("you opened a profession")
    -- The quiet visit took the frame whoever owns it; now the owner's way
    -- (as decide() would have chosen for an ordinary open).
    if Takeover.Owner() == "coffers" and not InCombatLockdown() then
        scheduleEval()
    else
        handBack()
    end
    return true
end

-- Recipes.lua saved a scan: the current profession is done.
ns.Listen("RecipesScanned", function(line)
    if reader.active and (reader.phase == "scanning" or reader.phase == "opening") then
        if otherLineArrived(line) then return end
        closeCurrent("saved")
    end
end, "profession read saved")

-- The profession is open and settled: now wait for its scan.
ns.Listen("ProfessionOpened", function(line)
    if not (reader.active and reader.phase == "opening") then return end
    if otherLineArrived(line) then return end
    stopTimer()
    if reader.source ~= "spell" and direct.state ~= "blocked" then direct.state = "works" end
    reader.phase = "scanning"
    local token = reader.token
    reader.timer = ns.NewTimer(READ_SCAN, function()
        if token == reader.token and reader.phase == "scanning" then abortRead("scan took too long") end
    end, "profession read scan")
end, "profession read opened")

-- Mouse presses and our toggle key, for "this page was shown by a press".
-- Only the same frame counts (GetTime is the frame's time), never "recently".
local lastInput = 0
local function stampInput() lastInput = GetTime() end
local keyStamp = 0
local function stampKey() keyStamp = GetTime() end
local inputOn = false

-- A mouse click is being dispatched right now (GetMouseButtonClicked:
-- InputDocumentation.lua, the button name only inside an OnClick).
-- UNVERIFIED (T16b): it is set while our nav button's OnClick runs.
local function inClick()
    if type(GetMouseButtonClicked) ~= "function" then return false end
    local ok, b = pcall(GetMouseButtonClicked)
    if not ok or b == nil or ns.IsSecret(b) then return false end
    return b ~= ""
end

local function listenInput(on)
    on = on and true or false
    if on == inputOn then return end
    inputOn = on
    if on then
        ns.On("GLOBAL_MOUSE_DOWN", stampInput, "profession read mouse down")
        ns.On("GLOBAL_MOUSE_UP", stampInput, "profession read mouse up")
    else
        ns.Off("GLOBAL_MOUSE_DOWN", stampInput)
        ns.Off("GLOBAL_MOUSE_UP", stampInput)
    end
end

local function wantInput()
    listenInput(Data.Get("craft.autoRead") ~= false and not direct.broken)
end

-- A Crafting page was shown. If a press of the player's showed it (still
-- inside it), read one unread profession now. One try per profession per
-- session from here (the button can always try again).
ns.Listen("PageShown", function(id)
    if not CRAFT_PAGES[id] then return end
    if Data.Get("craft.autoRead") == false then reader.autoSkip = "off in settings" return end
    if direct.broken then reader.autoSkip = "direct open blocked" return end
    if reader.active then return end
    local now = GetTime()
    local click = inClick()
    reader.pageInClick = click
    -- Inside a click, or in the very frame of a mouse press or our toggle
    -- key: certain enough to call the API and to save a block if it fails.
    if not (click or now == keyStamp or now == lastInput) then
        reader.autoSkip = "not shown by a press"
        return
    end
    local why, detail = whyNotNow("click")
    if why then
        reader.autoSkip = why .. (detail and (" (" .. tostring(detail) .. ")") or "")
        return
    end
    local item = nextUnread(nil, true)
    if not item then reader.autoSkip = "nothing unread" return end
    reader.autoSkip = nil
    reader.autoTried[item.id] = true
    startDirectRead("click", item, true)
end, "profession read on click")

ns.Listen("SettingsChanged", function(path)
    if path == "craft.autoRead" or path == "craft" then wantInput() end
end, "profession read setting")

ns.Listen("ProfessionOpenFallback", function() wantInput() end, "profession read fallback")

ns.Listen("PlayerReady", function()
    wantInput()
    local tb = _G.EmberSoulCoffersToggleButton
    if type(tb) == "table" and type(tb.HookScript) == "function" and not tb.esReadHooked then
        tb.esReadHooked = true
        ns.HookScript(tb, "PreClick", stampKey, "profession read key")
    end
end, "profession read ready")

---------------------------------------------------------------------------
-- The book opens a profession: the Professions button or key with no trade
-- skill open shows the BookPage. Camelot reopens the last trade skill on
-- later shows (RecastSelectedProfession, Camelot/Blizzard_ProfessionsFrame.lua:91),
-- so only the first show in a session reaches the book. There, inside the
-- same press, we open the character's last used crafting profession
-- (chars[charKey].lastProf) or else the first one, so the compact window
-- shows every time. Both the micro button (ProfessionMicroButtonMixin:OnClick)
-- and the TOGGLEPROFESSIONBOOK binding (Bindings_Camelot.xml) call the global
-- ToggleProfessionsBook (Blizzard_ProfessionsBook_Bootstrap.lua:7); our
-- post-hook runs after the frame's OnShow and SelectBookPage, still inside
-- that press. The book stays parked meanwhile (evaluate holds the face).
-- The Recipes page stays the book's face when there is no crafting
-- profession, no press, combat, a blocked or broken direct open, an open
-- that would close the Auction House, or nothing arriving in BOOK_OPEN_WAIT.
---------------------------------------------------------------------------

local function noteBook(path, why)
    bookOpen.path, bookOpen.why, bookOpen.at = path, why, time()
end

-- One of the TOGGLEPROFESSIONBOOK keys is held now (a binding runs on key
-- down). GetBindingKey (ActionButton.lua:498), IsKeyDown (InputDocumentation.lua).
local function bookKeyDown()
    if type(GetBindingKey) ~= "function" or type(IsKeyDown) ~= "function" then return false end
    local keys = { GetBindingKey("TOGGLEPROFESSIONBOOK") }
    for _, k in ipairs(keys) do
        if type(k) == "string" and k ~= "" and not ns.IsSecret(k) then
            -- "CTRL-SHIFT-P" -> "P"; "SHIFT--" or "-" -> "-".
            local base = k:match("^.-%-([^%-]+)$") or (k:sub(-1) == "-" and "-") or k
            local ok, down = pcall(IsKeyDown, base)
            if ok and not ns.IsSecret(down) and down then return true end
        end
    end
    return false
end

-- How the player pressed for this show, or nil when no press is certain.
local function bookPress()
    if inClick() then return "click" end
    local now = GetTime()
    if inputOn and now == lastInput then return "mouse" end
    if bookKeyDown() then return "key" end
    return nil
end

-- The profession to open: the last one used on this character, else the
-- first crafting one by name. nil when there is none (gathering only).
local function bookPick()
    if not next(profSpells) then readProfessions() end
    local c = Data.Char()
    local last = type(c) == "table" and c.lastProf or nil
    local e = last and profSpells[last]
    if e and e.craftUI == true and Takeover.CanOpen(last) then return last, "last used" end
    local best
    for id, p in pairs(profSpells) do
        if p.craftUI == true and Takeover.CanOpen(id) then
            if not best or tostring(p.name) < tostring(profSpells[best].name)
                or (p.name == profSpells[best].name and id < best) then
                best = id
            end
        end
    end
    if best then return best, "first crafting profession" end
    return nil
end

local function bookTimeout(token)
    if token ~= bookOpen.token or not bookOpen.untilT then return end
    bookOpen.untilT = nil
    noteBook("recipes page", "nothing opened in " .. BOOK_OPEN_WAIT .. " s")
    scheduleEval()
end

local function onToggleBook()
    local f = host()
    -- A hide (the toggle closed it), or not a show from this very press.
    if not (f and f:IsShown() and state.open and state.shownAt == GetTime()) then return end
    if not state.ours or state.silent or reader.active then return end
    if not (f.BookPage and f.BookPage:IsShown()) then
        noteBook("game reopened", "a trade skill came back (recast), no book")
        return
    end
    if liveSkill() then return end
    local function keep(why)
        bookOpen.untilT = nil
        noteBook("recipes page", why)
    end
    if InCombatLockdown() or state.fight then return keep("combat") end
    -- As whyNotNow: an open that can't arrive would switch the session to
    -- the secure overlays (doOpen's check).
    if type(UnitIsDeadOrGhost) == "function" then
        local okD, dead = pcall(UnitIsDeadOrGhost, "player")
        if okD and not ns.IsSecret(dead) and dead then return keep("dead") end
    end
    if type(UnitOnTaxi) == "function" then
        local okT, taxi = pcall(UnitOnTaxi, "player")
        if okT and not ns.IsSecret(taxi) and taxi then return keep("flying") end
    end
    local press = bookPress()
    if not press then return keep("not inside a press") end
    if direct.state == "blocked" or direct.broken then
        return keep("direct open " .. (direct.state == "blocked" and "blocked" or "broken this session"))
    end
    if not tradeSkillAPI() then return keep("OpenTradeSkill missing") end
    if openClosesAH() then return keep("opening would close the auction house") end
    local skill, how = bookPick()
    if not skill then return keep("no crafting profession") end
    bookOpen.token = bookOpen.token + 1
    local token = bookOpen.token
    bookOpen.untilT = GetTime() + BOOK_OPEN_WAIT
    local ok, msg = doOpen(skill, function(text)
        -- Nothing arrived within OPEN_WAIT: the Recipes page already took over.
        if token == bookOpen.token then noteBook("recipes page", "open failed: " .. tostring(text)) end
    end, press == "click", true)   -- a block here: saved only from a certain click; never a chat line
    if not ok then return keep("open refused: " .. tostring(msg)) end
    noteBook("opened", string.format("%s (%s, %s, by %s)", profName(skill), tostring(skill), how, press))
    ns.After(BOOK_OPEN_WAIT + 0.05, function() bookTimeout(token) end, "profession book open wait")
end

ns.Listen("PlayerReady", function()
    if bookOpen.hooked or type(ToggleProfessionsBook) ~= "function" then return end
    bookOpen.hooked = true
    ns.HookSecure(nil, "ToggleProfessionsBook", onToggleBook, "profession book toggle")
end, "profession book hook")

-- Safety net for the fit sums: the AH frame hid in the same frame as a
-- profession show from an open or read at it (besideOnShow / besideOnAHHide).
-- The profession took the AH's place after all: from now on (saved for this
-- build and screen) reads wait for the AH to close and Open asks twice
-- there. A read that is running goes on: the profession is open, parked and
-- quiet either way.
--
-- A profession beside the AH moves to the left slot when the AH hides
-- (MoveUIPanel), and the panel manager's fit check sets its scale back to 1
-- (checkFit): a parked frame would then be full size, see-through, with
-- children still taking clicks. Park it again a frame later (after
-- Blizzard's HideUIPanel), or after the fight.
local function reparkSoon()
    ns.After(0, function()
        ns.AfterCombat(function()
            local f = host()
            if state.parked and f and f:IsShown() then park() end
        end, "prof repark", "profession repark")
    end, "profession repark check")
end

ns.Listen("AHFrameHidden", function()
    besideOnAHHide()
    reparkSoon()
end, "profession beside ah hidden")
-- The pages' read text and button follow the Auction House and combat.
ns.Listen("AHOpened", function() fireRead() end, "profession read ah opened")
ns.Listen("AHClosed", function() fireRead() end, "profession read ah closed")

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
        refireSoon()
    end, "profession spells")
end, "profession skill lines")

ns.Listen("ProfessionOpened", function(skillLineID)
    if skillLineID then state.lastLive = skillLineID end
    -- The game's own window counts too (owner "blizzard"); a read never does.
    if skillLineID and not foreignView() then rememberProf(skillLineID) end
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
    reparkSoon()   -- the profession may have moved to the AH's slot (see reparkSoon)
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

-- Takes the open frame for Coffers (or hands it back) to suit the owner.
-- Out of combat; in combat it runs again once the fight ends.
local function takeOrHandBack()
    if not state.open or state.silent then
        updateSwapBack()
        return
    end
    local owner = Takeover.Owner()
    if owner == "coffers" and not state.ours then
        if InCombatLockdown() then
            ns.AfterCombat(takeOrHandBack, "prof owner", "profession owner after combat")
            return
        end
        local f = host()
        if not (f and f:IsShown()) then return end
        if foreignView() or (f and parkedByOther(f)) then
            updateSwapBack()
            return
        end
        state.ours, state.decided = true, true
        state.mode = nil
        park()
        scheduleEval()
    elseif owner ~= "coffers" and state.ours then
        handBack()
    end
    updateSwapBack()
end

local function applyOwner()
    local owner = Takeover.Owner()
    ns.Fire("OwnerChanged", "prof", owner)
    if state.open and not state.silent and owner == "coffers" and not state.ours and InCombatLockdown() then
        ns.Print("the change applies once this fight ends.")
    end
    takeOrHandBack()
end

ns.Listen("SettingsChanged", function(path)
    if path == "owners.prof" or path == "owners" then applyOwner() end
end, "profession owner setting")

ns.Listen("SetupDone", function() applyOwner() end, "profession setup done")

ns.Listen("ThemeChanged", function()
    if swapBack and swapBack.esIcon then ns.Theme.SetEmblem(swapBack.esIcon) end
end, "profession swap-back emblem")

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
    local ch = Data.Char()
    local bookKey = type(GetBindingKey) == "function" and GetBindingKey("TOGGLEPROFESSIONBOOK") or nil
    add("book show: %s%s, %s; saved last used profession: %s; waiting: %s; Professions key: %s; hook on: %s",
        tostring(bookOpen.path or "none this session"), bookOpen.why and (" (" .. tostring(bookOpen.why) .. ")") or "",
        bookOpen.at and (tostring(time() - bookOpen.at) .. " s ago") or "-",
        tostring(type(ch) == "table" and ch.lastProf or "none"), yesno(bookOpen.untilT ~= nil),
        tostring(bookKey or "none"), yesno(bookOpen.hooked))
    local nAttached, nWanted, nFree = 0, 0, #free
    for _ in pairs(attached) do nAttached = nAttached + 1 end
    for _ in pairs(wantedOpen) do nWanted = nWanted + 1 end
    add("open buttons: %d made, %d attached, %d wanted, %d idle, holder: %s, in combat: %s (T16)",
        #all, nAttached, nWanted, nFree, yesno(holder ~= nil), yesno(InCombatLockdown()))
    add("direct OpenTradeSkill: present %s, tries %d, worked %d, last %s (%s, %s), fallback to secure overlays: %s%s (T16)",
        yesno(tradeSkillAPI()), direct.tries, direct.worked, tostring(direct.last), tostring(direct.lastID),
        direct.lastAt and (tostring(time() - direct.lastAt) .. " s ago") or "never",
        yesno(direct.broken), direct.why and (" (" .. tostring(direct.why) .. ")") or "")
    local savedBlock = Data.db and type(Data.db.client) == "table" and Data.db.client.directOpenBlocked or nil
    local stateText = direct.state
    if direct.state == "blocked" then
        stateText = "blocked" .. (direct.savedBuild and (" on build " .. direct.savedBuild) or " this session")
    end
    add("direct open state: %s (client build %s, saved block for build %s) (T16b)",
        stateText, tostring(clientBuild()), tostring(savedBlock or "none"))
    for p, b in pairs(attached) do
        add("overlay on %s (%s): shown %s, strata %s/%s, level %s over %s, mouse over %s (T16)",
            tostring(p.esTipTitle or p:GetDebugName()), readWish[p] and "read" or "open", yesno(b:IsShown()),
            tostring(b:GetFrameStrata()), tostring(p:GetFrameStrata()), tostring(b:GetFrameLevel()),
            tostring(p:GetFrameLevel()), yesno(b:IsMouseOver()))
    end
    add("quiet read: active %s (%s, from %s, phase %s), silent visit %s, read on Crafting click %s, last page-show skip: %s (T16b)",
        yesno(reader.active), tostring(reader.cur and reader.cur.name), tostring(reader.source),
        tostring(reader.phase), yesno(state.silent), tostring(Data.Get("craft.autoRead") ~= false),
        tostring(reader.autoSkip or "none"))
    add("last Crafting page show in click: %s (GetMouseButtonClicked present %s) (T16b)",
        reader.pageInClick == nil and "not yet" or yesno(reader.pageInClick), yesno(type(GetMouseButtonClicked) == "function"))
    local lr = reader.last
    add("last read: %s", lr and string.format("%s from %s, %s s ago", tostring(lr.result), tostring(lr.source),
        tostring(time() - (lr.at or time()))) or "none this session")
    for id, r in pairs(reader.results) do
        add("last read of %s (%s): %s from %s, %s s ago (T16b)", tostring(r.name), tostring(id), tostring(r.result),
            tostring(r.source), tostring(time() - (r.at or time())))
    end
    for id, e in pairs(profSpells) do
        if e.craftUI == true then
            add("profession %s (%s) needs a read: %s", tostring(e.name), tostring(id),
                tostring(call(Recipes(), "NeedsRead", id) or "no"))
        end
    end
    local why, detail = whyNotNow(direct.broken and "spell" or "click")
    add("a read could start now: %s%s", why and ("no, " .. why) or "yes", detail and (" (" .. tostring(detail) .. ")") or "")
    local fits, fi = fitsBesideAH()
    if fi.need then
        add("profession beside the AH: fits %s (needs %.0f of %.0f: RIGHT_OFFSET stored %.0f, from the AH %.0f, profession %.0f at scale %.3f)",
            fits and "yes" or "no", fi.need, fi.maxW, fi.stored, fi.again, fi.profW, fi.scale)
    else
        add("profession beside the AH: can't tell (%s)", tostring(fi.why))
    end
    local savedCloses = Data.db and type(Data.db.client) == "table" and Data.db.client.readClosesAH or nil
    add("opening closes the AH: saved for %s, this screen %s, seen this session %s, now %s",
        tostring(savedCloses or "none"), tostring(fi.key), yesno(beside.session),
        call(ns.AH, "IsOpen") and yesno(openClosesAH()) or "AH not open")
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
    local widths = {}
    for key, b in pairs(fitButtons()) do
        local w = b:GetWidth()
        widths[#widths + 1] = string.format("%s %s (saved %s)", key, ns.IsSecret(w) and "?" or tostring(math.floor((w or 0) + 0.5)),
            tostring(state.savedWidths and state.savedWidths[key] or "-"))
    end
    add("Create buttons: %s; Coffers button on the game's window: %s",
        #widths > 0 and table.concat(widths, ", ") or "not made yet",
        swapBack and (swapBack:IsShown() and "shown" or "hidden") or "not made yet")
end)
