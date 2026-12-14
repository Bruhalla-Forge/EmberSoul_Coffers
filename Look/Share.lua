-- EmberSoul Coffers: sharing a look as text (GPL-3.0, see Core.lua).
--
-- Look.Share.Encode(look) turns a look table into one short line of plain
-- text a player can paste in chat or a forum; Look.Share.Decode(text) turns
-- such a line back into look fields, checking every one. Our own format:
--
--   ESC1:s=c;bt=e;a=F26B24;b=9461C2;d=r;g=60;o=95;c=o;m=f;fh=b;fb=b;fs=13;sc=100:0a1b2c3d
--
--   "ESC" + format version, ":", then code=value pairs joined by ";", then
--   ":" and a checksum of everything before it (two Adler-style 16-bit
--   sums, 8 hex digits), so a cut or mistyped string is caught.
-- Rules on import: the text is only ever parsed, never run; keys come from
-- the FIELDS list below (and must exist in Data.LOOK_DEFAULTS), anything
-- else is dropped; numbers are clamped to their range and step; choices
-- must be one of the known values; colours are six hex digits. A newer
-- format version is refused with a plain message.
--
-- Look.LIMITS holds the ranges the Appearance page uses for its steppers,
-- so both files agree.

local ADDON, ns = ...
ns.Look = ns.Look or {}
local Look = ns.Look
Look.Share = Look.Share or {}
local Share = Look.Share
local Data = ns.Data

local VERSION = 1
local MAX_LEN = 1000   -- longer pastes are not a look

-- Ranges for the look's numbers. scale is stored as a fraction (1 = 100 %)
-- and shown and shared as a whole percent.
Look.LIMITS = {
    strength = { min = 0, max = 100, step = 10 },
    opacity = { min = 50, max = 100, step = 5 },
    fontSize = { min = 10, max = 18, step = 1 },
    scale = { min = 80, max = 130, step = 5 },
}
local LIMITS = Look.LIMITS

-- key: the look field; code: its short name in the text.
-- kind "choice": codes maps each allowed value to its letter.
-- kind "number": whole numbers within LIMITS[key]; kind "percent": the same,
-- stored as value / 100. kind "colour": { r, g, b } as RRGGBB.
local FIELDS = {
    { key = "scheme", code = "s", kind = "choice",
      codes = { embersoul = "e", class = "c", custom = "u" } },
    { key = "buttons", code = "bt", kind = "choice", codes = { ember = "e", class = "c" } },
    { key = "a", code = "a", kind = "colour" },
    { key = "b", code = "b", kind = "colour" },
    { key = "dir", code = "d", kind = "choice",
      codes = { RIGHT = "r", LEFT = "l", DOWN = "d", UP = "u" } },
    { key = "strength", code = "g", kind = "number" },
    { key = "opacity", code = "o", kind = "number" },
    { key = "corner", code = "c", kind = "choice", codes = { sharp = "s", soft = "o", round = "r" } },
    { key = "motion", code = "m", kind = "choice", codes = { off = "n", subtle = "s", full = "f" } },
    { key = "fontHead", code = "fh", kind = "choice", codes = { brand = "b", game = "g" } },
    { key = "fontBody", code = "fb", kind = "choice", codes = { brand = "b", game = "g" } },
    { key = "fontSize", code = "fs", kind = "number" },
    { key = "scale", code = "sc", kind = "percent" },
}

-- code -> field, and each choice field's letter -> value.
local BY_CODE = {}
for _, f in ipairs(FIELDS) do
    BY_CODE[f.code] = f
    if f.codes then
        f.values = {}
        for value, letter in pairs(f.codes) do f.values[letter] = value end
    end
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- Clamps n to a range and snaps it to the range's step (from min).
local function clampStep(n, lim)
    n = math.max(lim.min, math.min(lim.max, n))
    local step = lim.step or 1
    n = lim.min + math.floor((n - lim.min) / step + 0.5) * step
    return math.max(lim.min, math.min(lim.max, n))
end
Look.ClampStep = clampStep

-- A 0-1 channel as two hex digits (clamped).
local function hex2(v)
    v = tonumber(v) or 0
    v = math.max(0, math.min(1, v))
    return string.format("%02X", math.floor(v * 255 + 0.5))
end

-- Two Adler-style sums over the text, 4 hex digits each (kept as two
-- 16-bit numbers so string.format never sees a value past 32 bits).
local function checksum(s)
    local a, b = 1, 0
    for i = 1, #s do
        a = (a + string.byte(s, i)) % 65521
        b = (b + a) % 65521
    end
    return string.format("%04x%04x", b, a)
end

-- The value a look holds for a field, as its text code; nil when the look
-- has nothing usable for it.
local function encodeValue(f, v)
    if f.kind == "choice" then
        if f.key == "dir" and ns.Theme.NormalDir then v = ns.Theme.NormalDir(v) end
        return f.codes[v]
    elseif f.kind == "colour" then
        if type(v) ~= "table" or type(v[1]) ~= "number" then return nil end
        return hex2(v[1]) .. hex2(v[2]) .. hex2(v[3])
    elseif f.kind == "number" then
        v = tonumber(v)
        if not v then return nil end
        return tostring(clampStep(math.floor(v + 0.5), LIMITS[f.key]))
    elseif f.kind == "percent" then
        v = tonumber(v)
        if not v then return nil end
        return tostring(clampStep(math.floor(v * 100 + 0.5), LIMITS[f.key]))
    end
    return nil
end

-- The look value for a text code, or nil when it is not allowed.
local function decodeValue(f, s)
    if f.kind == "choice" then
        return f.values[s]
    elseif f.kind == "colour" then
        if not s:match("^%x%x%x%x%x%x$") then return nil end
        return { tonumber(s:sub(1, 2), 16) / 255, tonumber(s:sub(3, 4), 16) / 255,
                 tonumber(s:sub(5, 6), 16) / 255 }
    elseif f.kind == "number" or f.kind == "percent" then
        if not s:match("^%-?%d+$") or #s > 6 then return nil end
        local n = clampStep(tonumber(s), LIMITS[f.key])
        if f.kind == "percent" then return n / 100 end
        return n
    end
    return nil
end

-- Only fields the saved look really has (Data.LOOK_DEFAULTS).
local function known(f)
    local defaults = Data.LOOK_DEFAULTS
    return type(defaults) == "table" and defaults[f.key] ~= nil
end

---------------------------------------------------------------------------
-- Public
---------------------------------------------------------------------------

-- One line of text for a look table (missing fields take the defaults).
function Share.Encode(look)
    look = type(look) == "table" and look or {}
    local defaults = Data.LOOK_DEFAULTS or {}
    local parts = {}
    for _, f in ipairs(FIELDS) do
        if known(f) then
            local code = encodeValue(f, look[f.key])
            if code == nil then code = encodeValue(f, defaults[f.key]) end
            if code ~= nil then parts[#parts + 1] = f.code .. "=" .. code end
        end
    end
    local head = "ESC" .. VERSION .. ":" .. table.concat(parts, ";")
    return head .. ":" .. checksum(head)
end

-- Look fields from a shared line: fields, skipped (how many pairs were
-- dropped as unknown or out of range), or nil, errorText.
function Share.Decode(text)
    if type(text) ~= "string" then return nil, "Paste a look first." end
    if #text > MAX_LEN * 2 then return nil, "That text is too long to be a look." end
    -- Chat and forums add spaces and line breaks; a look has none.
    text = text:gsub("%s+", "")
    if text == "" then return nil, "Paste a look first." end
    if #text > MAX_LEN then return nil, "That text is too long to be a look." end
    local ver = text:match("^ESC(%d+):")
    if not ver then return nil, "That is not an EmberSoul Coffers look." end
    ver = tonumber(ver)
    if not ver or ver < 1 then return nil, "That is not an EmberSoul Coffers look." end
    if ver > VERSION then
        return nil, "This look was made by a newer version of EmberSoul Coffers. Update to use it."
    end
    local head, sum = text:match("^(.*):(%x%x%x%x%x%x%x%x)$")
    if not head then return nil, "This look is incomplete. Copy all of it again." end
    if checksum(head) ~= string.lower(sum) then
        return nil, "This look is damaged or incomplete. Copy all of it again."
    end
    local body = head:match("^ESC%d+:(.*)$") or ""
    local fields, count, skipped = {}, 0, 0
    for pair in body:gmatch("[^;]+") do
        local code, value = pair:match("^(%w+)=(%w+)$")
        local f = code and BY_CODE[code]
        local v = f and known(f) and fields[f.key] == nil and decodeValue(f, value)
        if v ~= nil and v ~= false then
            fields[f.key] = v
            count = count + 1
        else
            skipped = skipped + 1
        end
    end
    if count == 0 then return nil, "This look has no settings we can use." end
    return fields, skipped
end

-- Short words for a look (the import preview): "Class colour, soft corners,
-- full motion, size 13, 100%".
local NAMES = {
    scheme = { embersoul = "EmberSoul", class = "My class colour", custom = "Own colours" },
    corner = { sharp = "sharp corners", soft = "soft corners", round = "round corners" },
    motion = { off = "no motion", subtle = "subtle motion", full = "full motion" },
}
function Share.Describe(fields)
    if type(fields) ~= "table" then return "" end
    local out = {}
    local function add(s) if s then out[#out + 1] = s end end
    add(NAMES.scheme[fields.scheme])
    if fields.buttons == "class" and fields.scheme ~= "embersoul" then
        add(fields.scheme == "custom" and "colour 1 buttons" or "class colour buttons")
    end
    add(NAMES.corner[fields.corner])
    add(NAMES.motion[fields.motion])
    if fields.fontHead == "game" or fields.fontBody == "game" then add("game font") end
    if type(fields.fontSize) == "number" then add("size " .. fields.fontSize) end
    if type(fields.scale) == "number" then add(math.floor(fields.scale * 100 + 0.5) .. "%") end
    local text = table.concat(out, ", ")
    return (text:gsub("^%l", string.upper))
end

-- True when Encode -> Decode -> Encode gives the same text (probe self-test).
function Share.SelfTest(look)
    local a = Share.Encode(look)
    local fields, err = Share.Decode(a)
    if not fields then return false, a, err end
    local b = Share.Encode(fields)
    return a == b, a, b
end
