-- EmberSoul Coffers: the mailbox takeover (GPL-3.0, see Core.lua).
--
-- Who runs the mail window is a setting (owners.mail): "coffers" or
-- "blizzard". When it is ours, the game's MailFrame is "parked": it stays
-- shown (its OnHide closes the mail session, MailFrame.lua:49-57), but it
-- is see-through, takes no mouse and is shrunk to a dot, and our window
-- opens on the Mailbox pages (Mail/Inbox.lua, Mail/Send.lua) instead. The
-- game's letter window (OpenMailFrame) is parked the same way if a letter
-- was open in it when we took the visit over (its OnHide may delete the
-- letter, MailFrame.lua:564-590, so it is never hidden by us).
--
-- Rules kept here (the AH takeover's, AH/Takeover.lua):
--   * Parking and unparking only happen out of combat. If combat is on when
--     the mailbox opens, the game's window is left alone this visit.
--   * Nothing is parked before Welcome is finished.
--   * We step aside (the game's or DaylightUI's window opens, one chat line
--     a session) when DaylightUI's own Mailbox window is on, when Postal,
--     Postalmax or TradeSkillMaster is loaded (they build on MailFrame), or
--     when another addon already holds MailFrame shrunk or see-through.
--   * Every park records an undo, so the fail-safe hands the frames back.
--   * Closing our window closes the mailbox (CloseMail); MAIL_CLOSED closes
--     our Mailbox pages and unparks.
--   * When the game's window runs the visit, a small Coffers button on its
--     title bar switches back to ours.
--
-- API: Mail.Takeover.Owner(), Wanted(), StepAsideReason(), IsOurs(),
-- IsParked(), UseGameWindow(), UseGameThisVisit(), UseCoffersWindow(),
-- SwapMenu(anchor), SetSendShowing(on).
-- Signals: OwnerChanged("mail", owner).

local ADDON, ns = ...
local Mail = ns.Mail
local Data, UI, Theme = ns.Data, ns.UI, ns.Theme

Mail.Takeover = Mail.Takeover or {}
local Takeover = Mail.Takeover

local MAIL_PAGES = { inbox = true, send = true }
local PARK_SCALE = 0.01        -- the AH's parked scale (AH/Takeover.lua, T2/T38)
-- Mail addons that build on the game's MailFrame: we make way for them (D2).
local MAKE_WAY = {
    { name = "Postal", label = "Postal" },
    { name = "Postalmax", label = "Postalmax" },
    { name = "TradeSkillMaster", label = "TradeSkillMaster" },
}

if UI.GLYPHS and not UI.GLYPHS.swap then
    -- Two arrows, one each way (the swap icon; also made by the profession window).
    UI.GLYPHS.swap = {
        { 0.42, 0.17, -0.42, 0.17 }, { -0.42, 0.17, -0.24, 0.35 }, { -0.42, 0.17, -0.24, -0.01 },
        { -0.42, -0.17, 0.42, -0.17 }, { 0.42, -0.17, 0.24, 0.01 }, { 0.42, -0.17, 0.24, -0.35 },
    }
end

local state = {
    open = false,           -- between MAIL_SHOW and MAIL_CLOSED
    decided = false,        -- the owner of this visit has been decided
    ours = false,           -- we run this visit (MailFrame is parked)
    parked = false,
    undo = nil,             -- ns.AddUndo handle while MailFrame is parked
    savedScale = nil,
    letterParked = false,   -- OpenMailFrame parked too
    letterUndo = nil,
    letterScale = nil,
    hooked = false,
    letterHooked = false,
    thisVisitGame = false,  -- "Game window, this visit only" (no setting changed)
    sendShowing = false,    -- we told the game the send form shows (SetSendMailShowing)
    sendUndo = nil,
    noted = {},             -- chat lines already printed this session, by key
}

local function call(mod, name, ...)
    local fn = mod and mod[name]
    if type(fn) == "function" then return fn(...) end
end

local function host() return _G.MailFrame end
local function letterHost() return _G.OpenMailFrame end

local function isFrame(f)
    return type(f) == "table" and type(f.GetObjectType) == "function"
end

-- One chat line per session for each key.
local function noteOnce(key, text)
    if state.noted[key] then return end
    state.noted[key] = true
    ns.Print(text)
end

---------------------------------------------------------------------------
-- Owner
---------------------------------------------------------------------------

-- DaylightUI's own Mailbox window is on. Its API.md: GetSetting(scope, path)
-- is read only and nil while the module is off; the module registers as
-- "Mailbox" (DaylightUI Mail/Module.lua). UNVERIFIED (T49).
function Takeover.DaylightActive()
    local dui = _G.DaylightUI
    if type(dui) ~= "table" then return false end
    local api = dui.API
    if type(api) ~= "table" or api.major ~= 1 or type(api.GetSetting) ~= "function" then return false end
    local ok, on = pcall(api.GetSetting, "Mailbox", "enabled")
    return ok and on == true
end

-- A mail addon we make way for, by its label, or nil.
local function makeWayAddon()
    if not (C_AddOns and C_AddOns.IsAddOnLoaded) then return nil end
    for _, a in ipairs(MAKE_WAY) do
        if C_AddOns.IsAddOnLoaded(a.name) then return a.label end
    end
    return nil
end

-- Why we leave the mailbox to someone else even when Coffers is picked,
-- as a short sentence, or nil.
function Takeover.StepAsideReason()
    if Takeover.DaylightActive() then
        return "DaylightUI's Mailbox window is on, so it runs the mailbox."
    end
    local other = makeWayAddon()
    if other then
        return other .. " is loaded, so the game's mailbox opens for it."
    end
    return nil
end

-- The owner the player picked, or nil before Welcome is done.
function Takeover.Wanted()
    if not (Data.db and Data.db.setup and Data.db.setup.done) then return nil end
    local want = Data.Get("owners.mail")
    if want ~= "blizzard" then want = "coffers" end
    return want
end

-- The effective owner of the mail window: "coffers", "daylight" or "blizzard".
function Takeover.Owner()
    local want = Takeover.Wanted()
    if not want then return "blizzard" end
    if Takeover.DaylightActive() then return "daylight" end
    if want == "blizzard" or state.thisVisitGame then return "blizzard" end
    if makeWayAddon() then return "blizzard" end
    return "coffers"
end

function Takeover.IsOurs() return state.open and state.ours end
function Takeover.IsParked() return state.parked end

---------------------------------------------------------------------------
-- Parking (MailFrame, and OpenMailFrame when a letter was open in it)
---------------------------------------------------------------------------

local updateSwapBack   -- defined with the Coffers button below

-- Hands MailFrame back. Plain code: the fail-safe undo runs it after we are off.
local function restoreFrame()
    state.parked = false
    local f = host()
    if not isFrame(f) then return end
    f:SetScale(state.savedScale or 1)
    f:SetAlpha(1)
    f:EnableMouse(true)
end

local function restoreLetter()
    state.letterParked = false
    local f = letterHost()
    if not isFrame(f) then return end
    f:SetScale(state.letterScale or 1)
    f:SetAlpha(1)
    f:EnableMouse(true)
end

-- An edit box of the parked frame (the game's Send fields, or the body its
-- Reply focuses) must not keep the keyboard while it can't be seen.
local function releaseFocusUnder(f)
    local fb = type(GetCurrentKeyBoardFocus) == "function" and GetCurrentKeyBoardFocus() or nil
    if not (type(fb) == "table" and fb.ClearFocus) then return end
    local p, guard = fb, 0
    while p and guard < 40 do
        if p == f then
            fb:ClearFocus()
            return
        end
        p = p.GetParent and p:GetParent() or nil
        guard = guard + 1
    end
end

local function applyParked(f)
    f:SetAlpha(0)
    f:EnableMouse(false)
    if f:GetScale() ~= PARK_SCALE then f:SetScale(PARK_SCALE) end
    releaseFocusUnder(f)
end

-- The panel manager keeps MailFrame's slot width from its last layout; a
-- panel opening beside it would leave a gap. Lays the panels out again with
-- Blizzard's own UpdateUIPanelPositions (UIParentPanelManager.lua:1192), a
-- frame later, out of combat, only while MailFrame holds the left slot
-- (UIPanelWindows.lua:21). UNVERIFIED (T38).
local function relayout()
    ns.After(0, function()
        if InCombatLockdown() or type(UpdateUIPanelPositions) ~= "function" then return end
        local f = host()
        if not (isFrame(f) and f:IsShown()) then return end
        if type(GetUIPanel) == "function" and GetUIPanel("left") ~= f then return end
        UpdateUIPanelPositions(f)
    end, "mail panel layout")
end

-- The game's letter window, if it is up: parked too, with its own undo.
local function parkLetter()
    local f = letterHost()
    if not (isFrame(f) and f:IsShown()) or InCombatLockdown() then return end
    if state.letterParked then
        applyParked(f)
        return
    end
    state.letterScale = f:GetScale()
    if not state.letterScale or state.letterScale <= PARK_SCALE then state.letterScale = 1 end
    applyParked(f)
    state.letterParked = true
    state.letterUndo = ns.AddUndo("unpark OpenMailFrame", restoreLetter, true)
end

-- Parks out of combat only. Safe to call again while parked.
local function park()
    local f = host()
    if not isFrame(f) or InCombatLockdown() then return end
    if state.parked then
        applyParked(f)
        parkLetter()
        return
    end
    state.savedScale = f:GetScale()
    if not state.savedScale or state.savedScale <= PARK_SCALE then state.savedScale = 1 end
    applyParked(f)
    state.parked = true
    state.undo = ns.AddUndo("unpark MailFrame", restoreFrame, true)
    parkLetter()
    relayout()
    if updateSwapBack then updateSwapBack() end
end

-- Unparks now, or after combat (keyed "mail park": a newer unpark replaces
-- a queued one). Does nothing if a new visit took the frame again meanwhile.
local function unpark()
    ns.AfterCombat(function()
        if state.open and state.ours then return end
        if state.parked then
            ns.RemoveUndo(state.undo)
            state.undo = nil
            restoreFrame()
            relayout()   -- still up (owner switched mid-visit): its full width again
        end
        if state.letterParked then
            ns.RemoveUndo(state.letterUndo)
            state.letterUndo = nil
            restoreLetter()
        end
        if updateSwapBack then updateSwapBack() end
    end, "mail park", "mail unpark")
end

-- Someone else has the frame shrunk or see-through: leave it to them.
local function parkedByOther(f)
    if state.parked or not isFrame(f) then return false end
    local a, s = f:GetAlpha(), f:GetScale()
    if ns.AnySecret(a, s) then return false end
    return (a and a < 0.05) or (s and s < 0.1) or false
end

---------------------------------------------------------------------------
-- The send form flag (right-click a bag item to attach it, T45)
---------------------------------------------------------------------------

-- The game uses SetSendMailShowing to make a right-click on a bag item
-- attach it (MailFrame.lua:208, 216). The parked frame stays on its Inbox
-- tab, so our Send page sets it while it shows on a visit we run.
-- UNVERIFIED for addons (T45): the fail-safe undo turns it off.
function Takeover.SetSendShowing(on)
    if type(SetSendMailShowing) ~= "function" then return end
    on = (on and state.open and state.ours) and true or false
    if on == state.sendShowing then return end
    state.sendShowing = on
    SetSendMailShowing(on)
    if on and not state.sendUndo then
        state.sendUndo = ns.AddUndo("mail send form flag", function()
            if type(SetSendMailShowing) == "function" then SetSendMailShowing(false) end
        end)
    elseif not on and state.sendUndo then
        ns.RemoveUndo(state.sendUndo)
        state.sendUndo = nil
    end
end

---------------------------------------------------------------------------
-- Our window
---------------------------------------------------------------------------

local function setNotes(open)
    call(ns.Window, "SetGroupNote", "mail", open and "Open \194\183 at the mailbox" or "Visit a mailbox",
        open and "good" or "neutral")
end

local function openWindow()
    call(ns.Window, "SetStrata", "HIGH")
    call(ns.Window, "Show", "inbox")
end

-- Another visit still wants our window on top (the AH, a profession).
local function otherVisitHoldsStrata()
    if call(ns.AH, "IsOpen") then return true end
    local craft = ns.Craft and ns.Craft.Takeover
    if call(craft, "Mode") then return true end
    return false
end

local function closeOurMailView()
    local W = ns.Window
    if call(W, "IsShown") and MAIL_PAGES[call(W, "CurrentPage") or ""] then
        call(W, "Hide")
    end
    if not otherVisitHoldsStrata() then call(W, "SetStrata", "MEDIUM") end
end

---------------------------------------------------------------------------
-- Who runs this visit
---------------------------------------------------------------------------

-- Prints why the game's (or DaylightUI's) window runs it, once a session.
local function noteStepAside()
    if Takeover.Wanted() ~= "coffers" or state.thisVisitGame then return end
    local why = Takeover.StepAsideReason()
    if why then noteOnce("aside", why .. " Coffers still books your mail gold.") end
end

-- Decides once per visit whether we park. Prints at most one line.
local function decide()
    if state.decided then return state.ours end
    state.decided = true
    state.ours = false
    -- Still parked from a visit that closed in combat (the unpark waits for
    -- the fight to end): keep this visit, or nobody would see a mail window.
    if state.parked then
        state.ours = true
        return true
    end
    if Takeover.Owner() == "coffers" then
        if InCombatLockdown() then
            ns.Print("you are in combat, so the game's mailbox opens this time.")
        elseif parkedByOther(host()) then
            noteOnce("other", "another addon holds the game's mailbox, so Coffers leaves it alone.")
        else
            state.ours = true
        end
    else
        noteStepAside()
    end
    return state.ours
end

local function onHostShow()
    if decide() then
        park()
    end
    if updateSwapBack then updateSwapBack() end
end

local function onHostHide()
    if updateSwapBack then updateSwapBack() end
    -- The mailbox is closed and the game has hidden its frame: hand it back now.
    if (state.parked or state.letterParked) and not state.open then unpark() end
end

-- A letter opened in the game's window while we run the visit: park it too.
local function onLetterShow()
    if state.open and state.ours and state.parked then parkLetter() end
end

local function installHooks()
    if not state.hooked then
        local f = host()
        if isFrame(f) then
            state.hooked = true
            ns.HookScript(f, "OnShow", onHostShow, "mail host show")
            ns.HookScript(f, "OnHide", onHostHide, "mail host hide")
        end
    end
    if not state.letterHooked then
        local lf = letterHost()
        if isFrame(lf) then
            state.letterHooked = true
            ns.HookScript(lf, "OnShow", onLetterShow, "mail letter show")
        end
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local function onMailShow()
    state.open = true
    state.thisVisitGame = false
    installHooks()
    if decide() then
        local f = host()
        if isFrame(f) and f:IsShown() then park() end
        -- The interaction manager may show the frame after this event: check again.
        ns.After(0, function()
            if not (state.open and state.ours) then return end
            installHooks()
            local fr = host()
            if isFrame(fr) and fr:IsShown() then park() end
        end, "mail park check")
        openWindow()
    else
        ns.After(0, function()
            if state.open and updateSwapBack then updateSwapBack() end
        end, "mail swap-back check")
    end
    setNotes(true)
end

local function onMailClosed()
    if not state.open then return end
    state.open = false
    state.decided = false
    local wasOurs = state.ours
    state.ours = false
    state.thisVisitGame = false
    Takeover.SetSendShowing(false)
    if state.parked or state.letterParked then
        local f = host()
        if isFrame(f) and f:IsShown() then
            -- The game hides its frame right after this event; our OnHide hook
            -- unparks then (no flash). This is the fallback.
            ns.After(0.5, function()
                if (state.parked or state.letterParked) and not state.open then unpark() end
            end, "mail unpark fallback")
        else
            unpark()
        end
    end
    if wasOurs then closeOurMailView() end
    setNotes(false)
    if updateSwapBack then updateSwapBack() end
end

ns.On("MAIL_SHOW", onMailShow, "mail takeover show")
ns.On("MAIL_CLOSED", onMailClosed, "mail takeover closed")

-- MailFrame loads with the game (Blizzard_MailFrame has no LoadOnDemand).
ns.Listen("PlayerReady", function()
    installHooks()
    setNotes(state.open)
end, "mail takeover ready")

-- Closing our window (its X, Escape, the toggle key) closes the mailbox.
-- CloseMail is the game's own close (MailFrame.lua:50, 102). Fallbacks if
-- the mailbox stays open (T40): the interaction manager's clear, then
-- hiding the game's frame (its OnHide closes the mail itself).
local function closeMailbox()
    if type(CloseMail) == "function" then CloseMail() end
    ns.After(0.3, function()
        if not state.open then return end
        local pim = C_PlayerInteractionManager
        if pim and pim.ClearInteraction and Enum and Enum.PlayerInteractionType
                and Enum.PlayerInteractionType.MailInfo then
            pim.ClearInteraction(Enum.PlayerInteractionType.MailInfo)
        end
        ns.After(0.3, function()
            if not state.open or InCombatLockdown() then return end
            local f = host()
            if isFrame(f) and f:IsShown() and type(HideUIPanel) == "function" then HideUIPanel(f) end
        end, "mail close fallback 2")
    end, "mail close fallback")
end

ns.Listen("WindowHidden", function()
    if state.open and state.ours then closeMailbox() end
end, "mail window hidden")

---------------------------------------------------------------------------
-- Owner changes while the mailbox is open (Settings, swap icon, the
-- Coffers button, Welcome finishing)
---------------------------------------------------------------------------

local applyOwner
applyOwner = function()
    local owner = Takeover.Owner()
    ns.Fire("OwnerChanged", "mail", owner)
    if not state.open then
        if updateSwapBack then updateSwapBack() end
        return
    end
    if owner == "coffers" and not state.ours then
        if InCombatLockdown() then
            noteOnce("combatSwap", "the Coffers mailbox takes over once this fight ends.")
            ns.AfterCombat(applyOwner, "mail owner", "mail owner after combat")
            return
        end
        if parkedByOther(host()) then
            noteOnce("other", "another addon holds the game's mailbox, so Coffers leaves it alone.")
            return
        end
        state.ours, state.decided = true, true
        park()
        openWindow()
    elseif owner ~= "coffers" and state.ours then
        state.ours = false            -- first, so hiding our window keeps the mailbox open
        Takeover.SetSendShowing(false)
        unpark()
        closeOurMailView()
    end
    if updateSwapBack then updateSwapBack() end
end

ns.Listen("SettingsChanged", function(path)
    if path == "owners.mail" or path == "owners" then applyOwner() end
end, "mail owner setting")

ns.Listen("SetupDone", function() applyOwner() end, "mail setup done")

-- The swap icon's first choice: the game's mailbox from now on. A real
-- choice of the player's (owners.mailChosen).
function Takeover.UseGameWindow()
    local parkedInCombat = state.parked and InCombatLockdown()
    Data.Set("owners.mailChosen", true)
    Data.Set("owners.mail", "blizzard")   -- SettingsChanged hands the frame back
    if parkedInCombat then
        ns.Print("the game's mailbox opens from now on (it shows once this fight ends). Switch back with the Coffers button on its title bar, or in Settings.")
    else
        ns.Print("the game's mailbox opens from now on. Switch back with the Coffers button on its title bar, or in Settings.")
    end
end

-- The swap icon's middle choice: the game's window for this visit only
-- (report spam, take a copy of a letter). No setting changes.
function Takeover.UseGameThisVisit()
    if not (state.open and state.ours) then return end
    state.thisVisitGame = true
    applyOwner()
end

-- The Coffers button on the game's window: ours from now on, and right
-- away (after the fight in combat). A real choice too.
function Takeover.UseCoffersWindow()
    state.thisVisitGame = false
    Data.Set("owners.mailChosen", true)
    Data.Set("owners.mail", "coffers")    -- SettingsChanged takes the frame (applyOwner)
    local why = Takeover.StepAsideReason()
    if why then ns.Print(why) end
end

-- The swap icon's menu (asks first, like the profession window's).
function Takeover.SwapMenu(anchor)
    if UI.IsPopoverOpenFor(anchor) then
        UI.ClosePopover()
        return
    end
    local items = {
        { value = "game", label = "Use the game's mailbox",
          tooltip = "From now on. Switch back with the Coffers button on its title bar, or in Settings." },
    }
    if state.open and state.ours then
        items[#items + 1] = { value = "visit", label = "Game window, this visit only",
            tooltip = "Changes no setting. For what these pages leave out: reporting spam, or taking a copy of a letter." }
    end
    items[#items + 1] = { value = "stay", label = "Keep this window" }
    UI.OpenPopover(anchor, items, function(value)
        if value == "game" then
            Takeover.UseGameWindow()
        elseif value == "visit" then
            Takeover.UseGameThisVisit()
        end
    end, { width = 250 })
end

---------------------------------------------------------------------------
-- The "back to Coffers" button on the game's mail window
---------------------------------------------------------------------------
-- Our own child of MailFrame, made the first time it is needed, out of
-- combat. It sits left of the close button on the title bar
-- (ButtonFrameTemplate's CloseButton, MailFrame.lua:71-76).

local swapBack

-- Shown while the game runs this visit's mail window because of the
-- player's choice or the fight: Welcome is done, nothing we make way for,
-- and the frame is not parked by us.
local function wantSwapBack()
    local f = host()
    if not (isFrame(f) and f:IsShown()) or state.ours or state.parked then return false end
    if not state.open or not Takeover.Wanted() then return false end
    if Takeover.StepAsideReason() or parkedByOther(f) then return false end
    return true
end

local function makeSwapBack(f)
    if swapBack then return swapBack end
    local b = UI.IconButton(f, Theme.EMBLEM_PNG, "Use the EmberSoul Coffers mailbox",
        function()
            Takeover.UseCoffersWindow()   -- in combat applyOwner waits for the fight
        end, { kind = "normal", size = 22, iconSize = 16, keepColor = true,
               desc = "Coffers' mailbox opens from now on. Switch back with its swap icon, or in Settings." })
    if type(Theme.SetEmblem) == "function" and b.esIcon then Theme.SetEmblem(b.esIcon) end
    b:Hide()
    local close = f.CloseButton
    if isFrame(close) then
        b:SetPoint("RIGHT", close, "LEFT", -2, 0)
        b:SetFrameLevel(math.min(10000, (close:GetFrameLevel() or 1) + 1))
    else
        b:SetPoint("TOPRIGHT", f, "TOPRIGHT", -30, -1)
    end
    swapBack = b
    ns.AddUndo("hide mail swap-back button", function() b:Hide() end, true)
    return b
end

-- Shows or hides it to suit the visit. Out of combat now, else after the fight.
updateSwapBack = function()
    if ns.dead then return end
    if InCombatLockdown() then
        ns.AfterCombat(updateSwapBack, "mail swapback", "mail swap-back button")
        return
    end
    local show = wantSwapBack()
    if show and not swapBack then
        local f = host()
        if not isFrame(f) then return end
        if not ns.Call(makeSwapBack, "mail swap-back button build", f) then return end
    end
    if swapBack then swapBack:SetShown(show and true or false) end
end

---------------------------------------------------------------------------
-- Nav group, slash command, probe
---------------------------------------------------------------------------

if ns.Window and ns.Window.RegisterNavGroup then
    ns.Window.RegisterNavGroup("mail", { title = "Mailbox", order = 25 })
end
setNotes(false)

ns.RegisterSlash("mail", function() call(Mail, "Open") end, "open the Mailbox pages")

local function yesno(v) return v and "yes" or "no" end

ns.Probe.Register("mailtake", function(add)
    add("owner setting: %s, chosen: %s, effective: %s", tostring(Takeover.Wanted()),
        tostring(Data.Get("owners.mailChosen")), Takeover.Owner())
    add("DaylightUI Mailbox on: %s, make way for: %s (T49)", yesno(Takeover.DaylightActive()),
        tostring(makeWayAddon() or "none"))
    add("mailbox open: %s, ours this visit: %s, game this visit only: %s, hooks on: %s/%s",
        yesno(state.open), yesno(state.ours), yesno(state.thisVisitGame), yesno(state.hooked), yesno(state.letterHooked))
    add("parked: %s, letter window parked: %s, send form flag: %s (T45)", yesno(state.parked),
        yesno(state.letterParked), yesno(state.sendShowing))
    local f = host()
    if not isFrame(f) then
        add("MailFrame missing")
        return
    end
    local prot, explicit = f:IsProtected()
    add("MailFrame protected: %s, explicitly: %s (T38)", tostring(prot), tostring(explicit))
    add("shown: %s, alpha: %.2f, scale: %.3f, mouse: %s, strata: %s",
        yesno(f:IsShown()), f:GetAlpha() or -1, f:GetScale() or -1, yesno(f:IsMouseEnabled()),
        tostring(f:GetFrameStrata()))
    local point, rel, relPoint, x, y = f:GetPoint(1)
    add("point: %s %s %s %s %s; left panel is MailFrame: %s (T38)", tostring(point),
        tostring(rel and rel.GetName and rel:GetName()), tostring(relPoint), tostring(x), tostring(y),
        yesno(type(GetUIPanel) == "function" and GetUIPanel("left") == f))
    local lf = letterHost()
    if isFrame(lf) then
        add("OpenMailFrame shown: %s, alpha: %.2f, scale: %.3f", yesno(lf:IsShown()), lf:GetAlpha() or -1,
            lf:GetScale() or -1)
    end
    add("Coffers button on the game's window: %s", swapBack and yesno(swapBack:IsShown()) or "not made")
    add("CloseMail %s, ClearInteraction %s, SetSendMailShowing %s (T40, T45)", type(CloseMail),
        type(C_PlayerInteractionManager and C_PlayerInteractionManager.ClearInteraction), type(SetSendMailShowing))
end)
