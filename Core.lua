-- EmberSoul Coffers
-- Copyright (C) 2026 ExGadris
--
-- This program is free software: you can redistribute it and/or modify it
-- under the terms of the GNU General Public License as published by the Free
-- Software Foundation, either version 3 of the License, or (at your option)
-- any later version.
--
-- This program is distributed in the hope that it will be useful, but WITHOUT
-- ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
-- FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
-- more details.
--
-- You should have received a copy of the GNU General Public License along
-- with this program (the LICENSE file). If not, see
-- <https://www.gnu.org/licenses/>.
--
-- Core: the pieces every other file uses.
--   * ns.Print, the only way we write to chat.
--   * The event hub (ns.On / ns.Off) and internal signals (ns.Fire / ns.Listen).
--   * The fail-safe: every handler runs through ns.Guard. If our code errors,
--     ns.Disable hands every host window back (newest first), stops our
--     events and prints one line. The game's windows keep working.
--   * ns.IsSecret, the combat queue, timers and work spread across frames.
--   * Slash commands, the probe, the AddOns-menu (compartment) entry and the
--     public API table EmberSoulCoffersAPI.

local ADDON, ns = ...

ns.ADDON = ADDON
ns.TITLE = "EmberSoul Coffers"
ns.version = (C_AddOns and C_AddOns.GetAddOnMetadata and C_AddOns.GetAddOnMetadata(ADDON, "Version")) or "?"
ns.dead = false       -- true once the fail-safe has turned us off for the session
ns.deadReason = nil

-- Module tables are made here, so any file can keep a local reference at load
-- time. Files add fields to these tables; never replace them.
for _, name in ipairs({ "Data", "Theme", "Inv", "Prices", "Scan", "UI", "Charts", "Window",
                        "Tooltip", "AH", "Welcome", "Options", "Probe", "Craft", "Shopping",
                        "Disenchant", "Ledger", "Mail", "LedgerPage", "Insights", "Overview", "Look" }) do
    ns[name] = ns[name] or {}
end

---------------------------------------------------------------------------
-- Chat
---------------------------------------------------------------------------

local PREFIX = "|cffF36A24EmberSoul|r |cff9461C2Coffers|r: "

-- ns.Print("text") or ns.Print("format %s", value). Keep messages short.
function ns.Print(msg, ...)
    if select("#", ...) > 0 then
        msg = string.format(tostring(msg), ...)
    end
    print(PREFIX .. tostring(msg))
end

---------------------------------------------------------------------------
-- Secret values. issecretvalue is in the generated docs for this build
-- (FrameScriptDocumentation.lua:287). Called directly: no silent fallback.
---------------------------------------------------------------------------

function ns.IsSecret(v)
    return issecretvalue(v)
end

-- True if any of the arguments is secret.
function ns.AnySecret(...)
    for i = 1, select("#", ...) do
        if issecretvalue((select(i, ...))) then return true end
    end
    return false
end

---------------------------------------------------------------------------
-- Fail-safe
---------------------------------------------------------------------------

local undoList = {}   -- { name, fn, noCombat, live }, newest last
local combatQueue = {} -- { fn, key, where, evenWhenDead }
local combatFrame = CreateFrame("Frame")
local externalCallbacks = {} -- public API listeners: signal -> array of fn

-- Records how to hand one piece back to its owner (unpark a frame, release a
-- binding, ...). noCombat = true when the step must wait for the end of combat.
-- Returns a handle for ns.RemoveUndo, used when the piece is handed back the
-- normal way (e.g. the AH closed and we unparked it ourselves).
function ns.AddUndo(name, fn, noCombat)
    local entry = { name = name, fn = fn, noCombat = noCombat and true or false, live = true }
    undoList[#undoList + 1] = entry
    return entry
end

function ns.RemoveUndo(entry)
    if not entry then return end
    entry.live = false
    for i = #undoList, 1, -1 do
        if undoList[i] == entry then
            table.remove(undoList, i)
            break
        end
    end
end

local function queueForCombatEnd(fn, key, where, evenWhenDead)
    if key then
        for i = 1, #combatQueue do
            if combatQueue[i].key == key then
                combatQueue[i].fn = fn
                combatQueue[i].evenWhenDead = combatQueue[i].evenWhenDead or evenWhenDead
                return
            end
        end
    end
    combatQueue[#combatQueue + 1] = { fn = fn, key = key, where = where, evenWhenDead = evenWhenDead }
    combatFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
end

-- Turns the whole addon off for this session (the house pattern).
-- reason: short text for the chat line (usually "where: error").
function ns.Disable(reason)
    if ns.dead then return end
    ns.dead = true
    ns.deadReason = tostring(reason or "unknown")

    -- 1. Hand every host window back, newest first. Combat-locked steps wait.
    for i = #undoList, 1, -1 do
        local entry = undoList[i]
        if entry.live then
            entry.live = false
            if entry.noCombat and InCombatLockdown() then
                queueForCombatEnd(entry.fn, nil, entry.name, true)
            else
                pcall(entry.fn)
            end
        end
    end
    undoList = {}

    -- 2. Stop listening to the game.
    ns.eventFrame:UnregisterAllEvents()

    -- 3. Tell other addons that use our API (their errors never stop us).
    local list = externalCallbacks.Disabled
    if list then
        for i = 1, #list do pcall(list[i], "Disabled", ns.deadReason) end
    end

    -- 4. One line in chat.
    ns.Print("turned off for this session; the game's windows are back. Reason: %s", ns.deadReason)
end

local function pack(...)
    return { n = select("#", ...), ... }
end

local function finish(where, ok, ...)
    if ok then return ... end
    ns.Disable(tostring(where) .. ": " .. tostring((...)))
end

-- Wraps fn so it never runs once we are off, and any error turns us off.
-- Use it for every script, event, signal, hook and timer callback.
-- A restricted call (PostItem, PlaceBid, ...) made inside a guarded OnClick
-- still runs inside the click: pcall keeps the hardware event.
function ns.Guard(fn, where)
    where = where or "?"
    return function(...)
        if ns.dead then return end
        return finish(where, pcall(fn, ...))
    end
end

-- Calls fn(...) once, guarded.
function ns.Call(fn, where, ...)
    if ns.dead then return end
    return finish(where or "?", pcall(fn, ...))
end

-- Replaces owner[key] (a function in ANOTHER ADDON, never a Blizzard one)
-- with fn(original, ...). If fn errors, or once we are off, the original
-- runs. The undo restores the original only if nobody replaced it after us.
function ns.Replace(owner, key, fn, name)
    local original = owner and owner[key]
    if type(original) ~= "function" then return false end
    local mine
    mine = function(...)
        if ns.dead then return original(...) end
        local result = pack(pcall(fn, original, ...))
        if result[1] then return unpack(result, 2, result.n) end
        ns.Disable(tostring(name or key) .. ": " .. tostring(result[2]))
        return original(...)
    end
    owner[key] = mine
    ns.AddUndo(name or tostring(key), function()
        if owner[key] == mine then owner[key] = original end
    end)
    return true
end

-- hooksecurefunc through the fail-safe. Hooks cannot be removed, so once we
-- are off the hook simply returns. target may be a table/frame or nil (global).
function ns.HookSecure(target, method, fn, where)
    local guarded = ns.Guard(fn, where or method)
    if target then
        hooksecurefunc(target, method, guarded)
    else
        hooksecurefunc(method, guarded)
    end
end

-- frame:HookScript through the fail-safe.
function ns.HookScript(frame, script, fn, where)
    frame:HookScript(script, ns.Guard(fn, where or script))
end

-- One chat line when someone uses us after the fail-safe turned us off.
function ns.DeadNotice()
    ns.Print("is off for this session (%s). /reload to turn it back on.", ns.deadReason or "?")
end

---------------------------------------------------------------------------
-- Combat queue
---------------------------------------------------------------------------

combatFrame:SetScript("OnEvent", function()
    combatFrame:UnregisterEvent("PLAYER_REGEN_ENABLED")
    local list = combatQueue
    combatQueue = {}
    for i = 1, #list do
        local job = list[i]
        if job.evenWhenDead then
            pcall(job.fn)            -- undo steps run even after we are off
        elseif not ns.dead then
            ns.Call(job.fn, job.where or job.key or "AfterCombat")
        end
    end
end)

-- Runs fn now if out of combat, else at PLAYER_REGEN_ENABLED. With a key,
-- a newer job with the same key replaces the queued one.
-- Returns true if it ran now.
function ns.AfterCombat(fn, key, where)
    if not InCombatLockdown() then
        ns.Call(fn, where or key or "AfterCombat")
        return true
    end
    queueForCombatEnd(fn, key, where, false)
    return false
end

---------------------------------------------------------------------------
-- Event hub. One frame; an event is registered only while someone listens.
-- Handlers are called fn(event, ...), guarded.
---------------------------------------------------------------------------

local eventFrame = CreateFrame("Frame")
ns.eventFrame = eventFrame
local handlers = {} -- event -> array of { fn, g } (copied on change, so dispatch is safe)

eventFrame:SetScript("OnEvent", function(_, event, ...)
    local list = handlers[event]
    if not list then return end
    for i = 1, #list do
        list[i].g(event, ...)
    end
end)

function ns.On(event, fn, where)
    if ns.dead then return false end
    local old = handlers[event]
    local new = {}
    if old then
        for i = 1, #old do
            if old[i].fn == fn then return true end
            new[i] = old[i]
        end
    end
    new[#new + 1] = { fn = fn, g = ns.Guard(fn, where or event) }
    handlers[event] = new
    if not old then
        local ok, err = pcall(eventFrame.RegisterEvent, eventFrame, event)
        if not ok then
            handlers[event] = nil
            ns.Print("could not listen to %s (%s).", tostring(event), tostring(err))
            return false
        end
    end
    return true
end

function ns.Off(event, fn)
    local old = handlers[event]
    if not old then return end
    local new = {}
    for i = 1, #old do
        if old[i].fn ~= fn then new[#new + 1] = old[i] end
    end
    if #new == 0 then
        handlers[event] = nil
        eventFrame:UnregisterEvent(event)
    else
        handlers[event] = new
    end
end

-- Runs fn once on the next event, then stops listening.
function ns.Once(event, fn, where)
    local wrapper
    wrapper = function(...)
        ns.Off(event, wrapper)
        fn(...)
    end
    return ns.On(event, wrapper, where)
end

---------------------------------------------------------------------------
-- Internal signals. Listeners are called fn(...) with the payload only,
-- guarded. Signal names are listed in the contract (and below in the API).
---------------------------------------------------------------------------

local listeners = {} -- signal -> array of { fn, g }

-- Signals other addons may hear through EmberSoulCoffersAPI.RegisterCallback.
-- Each entry turns our payload into the public one.
local PUBLIC_SIGNALS = {
    ThemeChanged = function() return end,                              -- call API.Theme.Get() for the tokens
    PricesUpdated = function(marketKey) return marketKey end,
    Disabled = function(reason) return reason end,
}

function ns.Listen(signal, fn, where)
    local old = listeners[signal]
    local new = {}
    if old then
        for i = 1, #old do
            if old[i].fn == fn then return end
            new[i] = old[i]
        end
    end
    new[#new + 1] = { fn = fn, g = ns.Guard(fn, where or signal) }
    listeners[signal] = new
end

function ns.Unlisten(signal, fn)
    local old = listeners[signal]
    if not old then return end
    local new = {}
    for i = 1, #old do
        if old[i].fn ~= fn then new[#new + 1] = old[i] end
    end
    listeners[signal] = (#new > 0) and new or nil
end

local function fireExternal(signal, ...)
    local list = externalCallbacks[signal]
    if not list or not PUBLIC_SIGNALS[signal] then return end
    for i = #list, 1, -1 do
        local cb = list[i]
        local ok, err = pcall(cb, signal, PUBLIC_SIGNALS[signal](...))
        if not ok then
            -- Another addon's callback failed: drop it, say so once, carry on.
            table.remove(list, i)
            ns.Print("a callback from another addon failed and was removed: %s", tostring(err))
        end
    end
end

function ns.Fire(signal, ...)
    if ns.dead then return end
    local list = listeners[signal]
    if list then
        for i = 1, #list do
            list[i].g(...)
            if ns.dead then return end
        end
    end
    fireExternal(signal, ...)
end
ns.Emit = ns.Fire -- the plan's name for the same thing

---------------------------------------------------------------------------
-- Timers and spread work. All callbacks are guarded.
---------------------------------------------------------------------------

function ns.After(seconds, fn, where)
    C_Timer.After(seconds, ns.Guard(fn, where or "timer"))
end

-- Returns a handle with :Cancel().
function ns.NewTimer(seconds, fn, where)
    return C_Timer.NewTimer(seconds, ns.Guard(fn, where or "timer"))
end

-- Returns a handle with :Cancel(). iterations nil = forever. Use sparingly.
function ns.NewTicker(seconds, fn, iterations, where)
    return C_Timer.NewTicker(seconds, ns.Guard(fn, where or "ticker"), iterations)
end

local debounceTimers = {}
-- Runs fn once, `seconds` after the last call with the same key.
function ns.Debounce(key, seconds, fn, where)
    local old = debounceTimers[key]
    if old then old:Cancel() end
    debounceTimers[key] = C_Timer.NewTimer(seconds, ns.Guard(function()
        debounceTimers[key] = nil
        fn()
    end, where or tostring(key)))
end

-- Calls step(i) for i = 1..count, perFrame calls each frame, then done().
-- Returns a handle with :Cancel(). Use for heavy work (scan rows, pruning).
function ns.Spread(count, perFrame, step, done, where)
    local handle = { cancelled = false }
    function handle:Cancel() self.cancelled = true end
    local i = 1
    local tick
    tick = ns.Guard(function()
        if handle.cancelled then return end
        local last = math.min(count, i + perFrame - 1)
        for k = i, last do step(k) end
        i = last + 1
        if handle.cancelled then return end
        if i > count then
            handle.finished = true
            if done then done() end
        else
            C_Timer.After(0, tick)
        end
    end, where or "Spread")
    C_Timer.After(0, tick)
    return handle
end

-- Like ns.Spread over a table's keys: step(key, value). Keys are collected
-- first, so step may set tbl[key] = nil safely.
function ns.SpreadPairs(tbl, perFrame, step, done, where)
    local keys = {}
    for k in pairs(tbl) do keys[#keys + 1] = k end
    return ns.Spread(#keys, perFrame, function(i)
        local k = keys[i]
        local v = tbl[k]
        if v ~= nil then step(k, v) end
    end, done, where)
end

---------------------------------------------------------------------------
-- Opening things. These delegate to modules that load later.
---------------------------------------------------------------------------

-- Toggle the main window; before setup it opens Welcome instead.
function ns.ToggleMain()
    if ns.dead then return ns.DeadNotice() end
    local db = ns.Data.db
    if db and not db.setup.done and ns.Welcome.Open then
        ns.Welcome.Open()
    elseif ns.Window.Toggle then
        ns.Window.Toggle()
    end
end

function ns.OpenPage(pageID)
    if ns.dead then return ns.DeadNotice() end
    local db = ns.Data.db
    if db and not db.setup.done and ns.Welcome.Open then
        ns.Welcome.Open()
    elseif ns.Window.Show then
        ns.Window.Show(pageID)
    end
end

-- The gear, the compartment's right-click and /coffers settings. A UI addon
-- that hosts our settings panel may set an opener (API Settings.SetOpener);
-- otherwise our window opens on its Settings page (works in combat: our
-- window is not protected).
function ns.OpenSettings()
    if ns.dead then return ns.DeadNotice() end
    local opener = ns.Options.opener
    if opener then
        -- Another addon's function: its error must not turn us off.
        local ok, err = pcall(opener)
        if ok then return end
        ns.Print("another addon's settings opener failed (%s); opening ours.", tostring(err))
    end
    ns.OpenPage("settings")
end

---------------------------------------------------------------------------
-- Slash commands: /coffers and /cof
---------------------------------------------------------------------------

local slashCommands = {}   -- name -> { fn, help }
local slashOrder = {}      -- names in the order they were first registered
local RESERVED = { help = true, probe = true }

-- fn(rest) gets the text after the command name. A later registration with
-- the same name replaces the earlier one (modules override the defaults).
function ns.RegisterSlash(name, fn, help)
    name = string.lower(name)
    if RESERVED[name] and slashCommands[name] then return false end
    if not slashCommands[name] then slashOrder[#slashOrder + 1] = name end
    slashCommands[name] = { fn = fn, help = help }
    return true
end

local function slashHelp()
    ns.Print("/coffers opens or closes the window. Also /cof. Commands:")
    for _, name in ipairs(slashOrder) do
        local c = slashCommands[name]
        ns.Print("  /coffers %s - %s", name, c.help or "")
    end
end

SLASH_EMBERSOULCOFFERS1 = "/coffers"
SLASH_EMBERSOULCOFFERS2 = "/cof"
SlashCmdList.EMBERSOULCOFFERS = function(msg)
    local cmd, rest = string.match(msg or "", "^%s*(%S*)%s*(.-)%s*$")
    cmd = string.lower(cmd or "")
    if cmd == "" then
        if ns.dead then return ns.DeadNotice() end
        return ns.Call(ns.ToggleMain, "slash")
    end
    local c = slashCommands[cmd]
    if not c then
        ns.Print("unknown command '%s'.", cmd)
        return slashHelp()
    end
    -- help and probe work even after the fail-safe, so Nick can paste them.
    if cmd == "help" or cmd == "probe" then
        return c.fn(rest)
    end
    if ns.dead then return ns.DeadNotice() end
    ns.Call(c.fn, "slash " .. cmd, rest)
end

---------------------------------------------------------------------------
-- Probe: read-only test dumps for the in-game tests (T1-T15).
-- Each section runs in its own pcall: a failing probe prints its error and
-- never turns the addon off.
---------------------------------------------------------------------------

local Probe = ns.Probe
local probeSections = {} -- array of { name, fn }

-- fn(add): call add("text") or add("format %s", value) for each line.
function Probe.Register(name, fn)
    for i = 1, #probeSections do
        if probeSections[i].name == name then
            probeSections[i].fn = fn
            return
        end
    end
    probeSections[#probeSections + 1] = { name = name, fn = fn }
end

-- Runs every section, or only the one called `only`.
function Probe.Run(only)
    local build, buildNo, _, iface = GetBuildInfo()
    ns.Print("probe %s, client %s (%s), interface %s. Paste everything below.",
        ns.version, tostring(build), tostring(buildNo), tostring(iface))
    for _, section in ipairs(probeSections) do
        if not only or only == "" or only == section.name then
            local function add(text, ...)
                if select("#", ...) > 0 then
                    local ok, out = pcall(string.format, tostring(text), ...)
                    text = ok and out or tostring(text)
                end
                ns.Print("|cffFFB54A[%s]|r %s", section.name, tostring(text))
            end
            local ok, err = pcall(section.fn, add)
            if not ok then add("|cffE65B59probe error:|r %s", tostring(err)) end
        end
    end
    ns.Print("probe done.")
end

local function yesno(v) return v and "yes" or "no" end

-- Core's own section: client facts behind T1, T11 and the fail-safe state.
Probe.Register("core", function(add)
    add("fail-safe: %s%s", ns.dead and "OFF" or "on", ns.dead and (" (" .. tostring(ns.deadReason) .. ")") or "")
    add("issecretvalue: %s; in combat: %s", type(issecretvalue), yesno(InCombatLockdown()))
    local region = GetCurrentRegionName and GetCurrentRegionName()
    add("region name: '%s', region id: %s", tostring(region), tostring(GetCurrentRegion and GetCurrentRegion()))
    add("realm: '%s', normalized: '%s', id: %s (T1)", tostring(GetRealmName()),
        tostring(GetNormalizedRealmName and GetNormalizedRealmName()), tostring(GetRealmID and GetRealmID()))
    local faction = UnitFactionGroup("player")
    local _, classFile = UnitClass("player")
    add("faction: %s, class: %s", tostring(faction), tostring(classFile))
    add("DaylightUI loaded: %s, DaylightUI_AuctionHouse loaded: %s",
        yesno(C_AddOns.IsAddOnLoaded("DaylightUI")), yesno(C_AddOns.IsAddOnLoaded("DaylightUI_AuctionHouse")))
    add("mail addons loaded: Postal %s, Postalmax %s, TradeSkillMaster %s",
        yesno(C_AddOns.IsAddOnLoaded("Postal")), yesno(C_AddOns.IsAddOnLoaded("Postalmax")),
        yesno(C_AddOns.IsAddOnLoaded("TradeSkillMaster")))
    add("compartment frame: %s (T11)", yesno(AddonCompartmentFrame ~= nil))
    add("Settings API: %s, UISpecialFrames: %s", yesno(Settings and Settings.RegisterCanvasLayoutCategory),
        type(UISpecialFrames))
end)

---------------------------------------------------------------------------
-- Built-in slash commands. Modules replace look/ah/reset with their own
-- registrations when they have something better.
---------------------------------------------------------------------------

ns.RegisterSlash("help", function() slashHelp() end, "this list")
ns.RegisterSlash("probe", function(rest)
    if string.lower(rest or "") == "fail" then
        -- Forces a test error through the fail-safe (test 14).
        if ns.dead then return ns.DeadNotice() end
        ns.Call(function() error("test error from /coffers probe fail", 0) end, "probe fail")
        return
    end
    Probe.Run(rest)
end, "print test dumps to paste back; 'probe fail' forces a test error")
ns.RegisterSlash("ah", function() ns.OpenPage("browse") end, "open the Auction House pages")
ns.RegisterSlash("settings", function() ns.OpenSettings() end, "open the settings")
-- Look/Appearance.lua and Gold/LedgerPage.lua register these again with
-- their own handlers; the help keeps this order.
ns.RegisterSlash("ledger", function() ns.OpenPage("ledger") end, "open the gold ledger")
ns.RegisterSlash("look", function()
    if ns.Look.Open then return ns.Look.Open() end
    ns.OpenPage("appearance")
end, "open Appearance")
-- The setup window again (scheme, who runs each window, your market); the
-- only place the market is chosen. /coffers look opened it before 0.3.0.
ns.RegisterSlash("setup", function()
    if ns.Welcome and ns.Welcome.Open then ns.Welcome.Open(1) end
end, "run the setup again (colours, windows, your market)")
ns.RegisterSlash("reset", function()
    if ns.Window.ResetPosition then
        ns.Window.ResetPosition()
        ns.Print("window position and size reset.")
    end
end, "put the window back in the middle of the screen")

---------------------------------------------------------------------------
-- Key bindings: names shown in the game's Key Bindings list. The bindings
-- themselves click our named buttons (see the contract, T10).
---------------------------------------------------------------------------

BINDING_HEADER_EMBERSOULCOFFERS = ns.TITLE
_G["BINDING_NAME_CLICK EmberSoulCoffersToggleButton:LeftButton"] = "Open or close the window"
_G["BINDING_NAME_CLICK EmberSoulCoffersPostNextButton:LeftButton"] = "Post next"
_G["BINDING_NAME_CLICK EmberSoulCoffersCancelNextButton:LeftButton"] = "Cancel next undercut"
_G["BINDING_NAME_CLICK EmberSoulCoffersRepostNextButton:LeftButton"] = "Repost next expired"
_G["BINDING_NAME_CLICK EmberSoulCoffersCraftNextButton:LeftButton"] = "Craft next"
_G["BINDING_NAME_CLICK EmberSoulCoffersCollectNextButton:LeftButton"] = "Collect next letter"
_G["BINDING_NAME_CLICK EmberSoulCoffersGoldNextButton:LeftButton"] = "Collect next gold"

---------------------------------------------------------------------------
-- AddOns menu (compartment) entry. The client calls these by global name
-- (AddonCompartment.lua:124) with (addonName, buttonName) or (addonName, button).
-- UNVERIFIED (T11): the click arguments in game.
---------------------------------------------------------------------------

EmberSoulCoffers_OnCompartmentClick = function(_, buttonName)
    if ns.dead then return ns.DeadNotice() end
    if buttonName == "RightButton" then
        ns.Call(ns.OpenSettings, "compartment")
    else
        ns.Call(ns.ToggleMain, "compartment")
    end
end

EmberSoulCoffers_OnCompartmentEnter = ns.Guard(function(_, menuButton)
    if not menuButton then return end
    GameTooltip:SetOwner(menuButton, "ANCHOR_LEFT")
    GameTooltip:SetText(ns.TITLE, 1, 0.71, 0.29)
    GameTooltip:AddLine("Click: open or close the window", 0.95, 0.9, 0.85)
    GameTooltip:AddLine("Right-click: settings", 0.95, 0.9, 0.85)
    GameTooltip:Show()
end, "compartment enter")

EmberSoulCoffers_OnCompartmentLeave = function()
    GameTooltip:Hide()
end

---------------------------------------------------------------------------
-- Public API for other addons (EmberSoul UI, later skins for other UIs).
-- Small and stable. Everything here is safe to call at any time after our
-- files load; calls do nothing once the fail-safe has turned us off.
--
--   EmberSoulCoffersAPI.version                  -> 1
--   EmberSoulCoffersAPI.Theme.Get()              -> copy of the current theme tokens (table), or nil
--   EmberSoulCoffersAPI.Theme.SetOverride(source, tokens) -> ok, ignoredKeys
--        source: your addon's name. tokens: { tokenName = value, ... }.
--        Colours: "#RRGGBB", { r, g, b [, a] } or { r = , g = , b = [, a = ] } (0-1).
--        Fonts: fontHead / fontBody = a font file path; fontSize = number.
--        Corners (numbers, UI units): radiusWindow, radiusCard, radiusControl,
--        radiusSmall, radiusPill (99 = fully round pills, 0 = square).
--        Later calls from the same source replace its earlier table. Sources
--        apply in the order they first called, after the player's look.
--   EmberSoulCoffersAPI.Theme.ClearOverride(source)
--   EmberSoulCoffersAPI.Prices.GetUsual(itemIDOrItemKey) -> copper or nil (read-only)
--   EmberSoulCoffersAPI.RegisterCallback(signal, fn)   fn(signal, ...)
--        "ThemeChanged" ()          the theme changed; call Theme.Get()
--        "PricesUpdated" (marketKey) new prices were stored
--        "Disabled" (reason)        the fail-safe turned us off this session
--   EmberSoulCoffersAPI.UnregisterCallback(signal, fn)
--
--   Settings, for a UI addon that wants our settings inside its own frames:
--   EmberSoulCoffersAPI.Settings.BuildInto(parent) -> frame, or nil
--        Builds our settings panel into `parent` (a plain, unprotected frame
--        of yours) and returns it; it fills the parent, scrolls when it does
--        not fit, switches between one and two columns by width, and stays
--        in step with the saved settings. Calling again with the same parent
--        returns the same frame. Show and hide it with the parent.
--   EmberSoulCoffersAPI.Settings.SetOpener(fn or nil)
--        While set, our Settings button, the AddOns-menu right-click and
--        /coffers settings call fn() instead of opening our window's
--        Settings page. nil gives them back. -> true, or false for bad input.
--   EmberSoulCoffersAPI.Settings.HideBlizzardEntry(hide)
--        true: our entry in the game's Options > AddOns list is not added.
--        Call it before PLAYER_LOGIN (at your file load or ADDON_LOADED);
--        once the entry is added it stays until /reload. Nothing is saved:
--        call it every session. -> true if it applies this session.
---------------------------------------------------------------------------

local API = { version = 1, Theme = {}, Prices = {}, Settings = {} }

function API.Theme.Get()
    if ns.dead or not ns.Theme.GetCopy then return nil end
    return ns.Call(ns.Theme.GetCopy, "API Theme.Get")
end

function API.Theme.SetOverride(source, tokens)
    if ns.dead or not ns.Theme.SetOverride then return false end
    if type(source) ~= "string" or source == "" or type(tokens) ~= "table" then
        return false, "usage: SetOverride(sourceName, tokensTable)"
    end
    return ns.Call(ns.Theme.SetOverride, "API Theme.SetOverride", source, tokens)
end

function API.Theme.ClearOverride(source)
    if ns.dead or not ns.Theme.ClearOverride or type(source) ~= "string" then return false end
    return ns.Call(ns.Theme.ClearOverride, "API Theme.ClearOverride", source)
end

function API.Prices.GetUsual(item)
    if ns.dead or not ns.Prices.GetUsual then return nil end
    local itemID = item
    if type(item) == "table" then itemID = item.itemID end
    itemID = tonumber(itemID)
    if not itemID then return nil end
    return ns.Call(ns.Prices.GetUsual, "API Prices.GetUsual", itemID)
end

function API.Settings.BuildInto(parent)
    if ns.dead or not ns.Options.BuildInto then return nil end
    -- Only a real frame: a texture or font string would make CreateFrame
    -- error, and that error would turn the whole addon off.
    if type(parent) ~= "table" or type(parent.IsObjectType) ~= "function" then return nil end
    local okType, isFrame = pcall(parent.IsObjectType, parent, "Frame")
    if not (okType and isFrame) then return nil end
    return ns.Call(ns.Options.BuildInto, "API Settings.BuildInto", parent)
end

function API.Settings.SetOpener(fn)
    if fn ~= nil and type(fn) ~= "function" then return false end
    ns.Options.opener = fn
    return true
end

function API.Settings.HideBlizzardEntry(hide)
    if ns.dead or not ns.Options.SetBlizzardEntryHidden then return false end
    return ns.Call(ns.Options.SetBlizzardEntryHidden, "API Settings.HideBlizzardEntry", hide and true or false)
end

function API.RegisterCallback(signal, fn)
    if not PUBLIC_SIGNALS[signal] or type(fn) ~= "function" then return false end
    local list = externalCallbacks[signal] or {}
    externalCallbacks[signal] = list
    for i = 1, #list do
        if list[i] == fn then return true end
    end
    list[#list + 1] = fn
    return true
end

function API.UnregisterCallback(signal, fn)
    local list = externalCallbacks[signal]
    if not list then return end
    for i = #list, 1, -1 do
        if list[i] == fn then table.remove(list, i) end
    end
end

-- Read-only from outside: other addons cannot overwrite our functions.
EmberSoulCoffersAPI = setmetatable({}, {
    __index = API,
    __newindex = function() error("EmberSoulCoffersAPI is read-only", 2) end,
    __metatable = false,
})
