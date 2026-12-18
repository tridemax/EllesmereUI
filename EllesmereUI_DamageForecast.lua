if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EllesmereUI_DamageForecast.lua
--
--  Foe matching shared by the WoW Forever DoT Forecast and Damage Prediction:
--  foe keys, the foes a SENT name fits, the token showing a foe, and the
--  numbers of a live spell description (English only). A target or focus with
--  a hidden GUID (PvP) is keyed by a stand-in that retires when the unit
--  changes. Events only while a tracker uses it.
-------------------------------------------------------------------------------
if not EllesmereUI.IS_FOREVER then return end

local HF = EllesmereUI.HotForecast
local IsSecret = issecretvalue or function() return false end
local UnitExists, UnitCanAttack = UnitExists, UnitCanAttack
local pairs, next, type, tonumber, wipe = pairs, next, type, tonumber, wipe
local PlainGUID, NameIs = HF.PlainGUID, HF.NameIs

local DMG = {}
EllesmereUI.DamageForecast = DMG

local LOCALES = { enUS = true, enGB = true }  -- descriptions are parsed in English
-- Foes SENT can name, checked in this order; the last two have no unit events.
local FOE_UNITS = { "target", "focus", "targettarget", "focustarget" }
DMG.UNHEARD = { targettarget = true, focustarget = true }
local CHANGED = { PLAYER_TARGET_CHANGED = "target", PLAYER_FOCUS_CHANGED = "focus" }
local FOE_TOKENS = {}  -- nameplate1..40, boss1..5
for i = 1, 40 do FOE_TOKENS[i] = "nameplate" .. i end
for i = 1, 5 do FOE_TOKENS[40 + i] = "boss" .. i end

local users = {}      -- [tracker] = fn(key) for a stand-in that retires
local standIn = {}    -- [target or focus] = key of the foe there whose GUID is hidden
local standIns = 0
local retireFrame = CreateFrame("Frame")  -- events only while a tracker uses this

--- True on a client whose descriptions the forecasts can read.
function DMG.English()
    return LOCALES[GetLocale()] == true
end

--- spellID's name; nil when it or the name is secret or missing.
function DMG.SpellName(spellID)
    if IsSecret(spellID) or spellID == nil then return nil end
    local name = C_Spell.GetSpellName(spellID)
    if IsSecret(name) or name == nil or name == "" then return nil end
    return name
end

--- [spell name] = def for each def of defs (def.base: a rank 1 spell ID;
--- ranks share its name).
function DMG.ByName(defs)
    local map = {}
    for i = 1, #defs do
        local name = DMG.SpellName(defs[i].base)
        if name then map[name] = defs[i] end
    end
    return map
end

--- The numbers in spellID's live description, in order: thousands commas
--- dropped, decimals kept ("1.5 sec" is 1.5); nil when it is unreadable.
function DMG.Description(spellID)
    local desc = C_Spell.GetSpellDescription(spellID)
    if IsSecret(desc) or desc == nil then return nil end
    local out = {}
    for s in desc:gmatch("%d[%d,]*%.?%d*") do
        out[#out + 1] = tonumber((s:gsub(",", "")))  -- "5." (a sentence's end) reads 5
    end
    return out
end

--- A foe's GUID; for a target or focus whose GUID is hidden, a stand-in
--- that retires when that unit changes. Records and frames key on this.
local function FoeKey(unit)
    if not (UnitExists(unit) and UnitCanAttack("player", unit)) then return nil end
    local guid = PlainGUID(unit)
    if guid or (unit ~= "target" and unit ~= "focus") then return guid end
    local key = standIn[unit]
    if not key then
        standIns = standIns + 1
        key = unit .. "#" .. standIns
        standIn[unit] = key
    end
    return key
end
DMG.UnitKey = FoeKey

-- A new unit at target or focus: its stand-in retires.
retireFrame:SetScript("OnEvent", function(_, event)
    local unit = CHANGED[event]
    local key = unit and standIn[unit]
    if not key then return end
    standIn[unit] = nil
    for _, fn in pairs(users) do fn(key) end
end)

--- Sets tracker's fn(key), run when a stand-in key retires, or removes it
--- (fn nil). Stand-ins retire only while a tracker is set.
function DMG.Use(tracker, fn)
    users[tracker] = fn
    if next(users) ~= nil then
        for event in pairs(CHANGED) do retireFrame:RegisterEvent(event) end
    else
        retireFrame:UnregisterAllEvents()
        wipe(standIn)
    end
end

--- The foes SENT's name fits, one per key, as { unit, guid }, or nil. An
--- unreadable name fits the target if it is a foe, else every foe; a secret
--- target name fits the target when no other unit does.
function DMG.SentFoes(sentName)
    local readable = not IsSecret(sentName) and type(sentName) == "string" and sentName ~= ""
    local foes, unsure
    for i = 1, #FOE_UNITS do
        local unit = FOE_UNITS[i]
        local guid = FoeKey(unit)
        if guid then
            local fits = true
            if readable then fits = NameIs(unit, sentName) end
            if fits then
                foes = foes or {}
                local dup = false
                for j = 1, #foes do
                    if foes[j].guid == guid then dup = true break end
                end
                if not dup then foes[#foes + 1] = { unit = unit, guid = guid } end
                if not readable and i == 1 then return foes end
            elseif fits == nil and i == 1 then
                unsure = guid
            end
        end
    end
    if not foes and unsure then foes = { { unit = "target", guid = unsure } } end
    return foes
end

--- The nameplate or boss token showing guid, or nil.
function DMG.HeardToken(guid)
    for i = 1, #FOE_TOKENS do
        local token = FOE_TOKENS[i]
        if PlainGUID(token) == guid then return token end
    end
    return nil
end
