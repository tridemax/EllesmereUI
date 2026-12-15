if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EllesmereUI_HotForecast.lua
--
--  HoT Forecast tracker (WoW Forever druids, priests and shamans on English
--  clients): the healing the player's own HoTs have yet to do, per GUID, for
--  the Raid Frames and Unit Frames to draw. Runs only while a consumer is
--  registered.
--
--  Forever hides health and, in combat, every aura, so HoTs are tracked from
--  the player's own casts: the live description gives the amount (healing
--  bonus included) and duration, kept as a tick schedule. The recipient is
--  the unit SENT names (a group member, the friendly target, focus or one of
--  their targets; one the player cannot assist means auto self-cast); an
--  unreadable name falls back to the one group unit whose auras change as
--  the cast lands. Wild Growth heals the target's party: the party, or the
--  named target's raid subgroup, less those its aura did not reach. A
--  single-target HoT with a known recipient shows in full while it casts
--  (Regrowth beside its direct heal's prediction). A consumer that sees the
--  unit dead drops its HoTs. Not seen: dispels and early removal, pets.
--
--  Exception to "no wall-clock timers as logic gates": ticks, landing and
--  pending casts are timed (no combat log, no readable aura).
-------------------------------------------------------------------------------
if not EllesmereUI.IS_FOREVER then return end

local IsSecret = issecretvalue or function() return false end
local GetTime, UnitGUID, UnitName, GetUnitName = GetTime, UnitGUID, UnitName, GetUnitName
local UnitExists, UnitCanAssist, UnitIsUnit, UnitIsDeadOrGhost = UnitExists, UnitCanAssist, UnitIsUnit, UnitIsDeadOrGhost
local IsInRaid, GetNumGroupMembers, GetNumSubgroupMembers = IsInRaid, GetNumGroupMembers, GetNumSubgroupMembers
local GetRaidRosterInfo = GetRaidRosterInfo
local pairs, ipairs, next, select, type, tonumber, floor, wipe =
    pairs, ipairs, next, select, type, tonumber, math.floor, wipe

local HF = {}
EllesmereUI.HotForecast = HF
HF.DEFAULT_COLOR = { r = 0.75, g = 1, b = 0.75, a = 0.9 }
-- Tiles (256x128); the absorb catalogue's striped3 stretches.
HF.STRIPE_TEX = "Interface\\AddOns\\EllesmereUI\\media\\textures\\shields\\striped-5.png"

-- By English spell name (descriptions are read in English only). period:
-- seconds per tick; party: heals the target's party; decay: the step between
-- ticks of a front-loaded HoT, as a share of its mean tick. Swiftmend is
-- absent: it heals without consuming the HoT.
local HOTS = {
    DRUID = {
        ["Rejuvenation"] = { period = 3 },
        ["Regrowth"]     = { period = 3 },
        -- "applied quickly at first, and slows down"; the step is an estimate.
        ["Wild Growth"]  = { period = 1, party = true, decay = 0.05 },
    },
    PRIEST = {
        ["Renew"] = { period = 3 },
    },
    SHAMAN = {
        -- Heals over time only: Blizzard removed its direct heal.
        ["Riptide"] = { period = 3 },
    },
}
local LOCALES = { enUS = true, enGB = true }

-- A tick's heal can land slightly before its scheduled time.
local SLACK = 0.2
-- The recipients' aura changes may arrive just before SUCCEEDED or after it.
local LAND_BEFORE, LAND_AFTER = 0.3, 0.6
local LAND_KEEP = LAND_BEFORE + LAND_AFTER + 0.5
-- A cast with neither SUCCEEDED nor FAILED/INTERRUPTED by then is dropped.
local PENDING_TIMEOUT = 10

local PARTY_UNITS, RAID_UNITS = {}, {}
for i = 1, 4 do PARTY_UNITS[i] = "party" .. i end
for i = 1, 40 do RAID_UNITS[i] = "raid" .. i end
-- Non-group units SENT can name, checked in this order.
local OUTSIDE_UNITS = { "target", "focus", "targettarget", "focustarget" }
local IS_OUTSIDE = {}
for i = 1, #OUTSIDE_UNITS do IS_OUTSIDE[OUTSIDE_UNITS[i]] = true end

local consumers = {}  -- [key] = fn(guids): repaints what shows a GUID in the set (nil: everything)
local on = false
local defs            -- this class's HOTS entry, set on start
-- [GUID] = { [def] = { t0, period, ticks, byLeft } }; byLeft[ticks left] = healing still to come.
local records = {}
local pending = {}    -- [castGUID] = tracked cast between SENT and SUCCEEDED
local previews = {}   -- [GUID] = single-target HoT cast in progress on it
local watching = 0    -- casts waiting for their recipients' aura changes
local landUnits, landTimes, landHead, landTail = {}, {}, 1, 0
local epoch = 0       -- bumped on every start and stop, so older timers stand down
local castFrame = CreateFrame("Frame")  -- no events while no consumer is registered

--- True on a client and class the forecast can run on.
function HF.Supported()
    local _, classFile = UnitClass("player")
    return HOTS[classFile] ~= nil and LOCALES[GetLocale()] == true
end

--- unit's GUID, nil when unknown or secret.
local function PlainGUID(unit)
    local g = UnitGUID(unit)
    if IsSecret(g) then return nil end
    return g
end
HF.PlainGUID = PlainGUID

--- True when unit is dead or a ghost (false when that is secret).
function HF.IsDead(unit)
    local dead = UnitIsDeadOrGhost(unit)
    return not IsSecret(dead) and dead == true
end

--- Healing still to come from the player's HoTs on guid.
--- A HoT being cast on guid counts in full, in place of the one of that
--- spell it will replace.
function HF.Remaining(guid)
    local hots, pv = records[guid], previews[guid]
    local now, sum = GetTime(), 0
    if hots then
        for def, rec in pairs(hots) do
            if not (pv and pv.def == def) then
                local left = rec.ticks - floor((now - rec.t0 + SLACK) / rec.period)
                if left > 0 then sum = sum + rec.byLeft[left] end
            end
        end
    end
    if pv then sum = sum + pv.rec.byLeft[pv.rec.ticks] end
    return sum
end

-- guids: a set of GUIDs, or nil for everything.
local function Repaint(guids)
    for _, fn in pairs(consumers) do fn(guids) end
end

local one = {}
local function RepaintOne(guid)
    wipe(one)
    one[guid] = true
    Repaint(one)
end

-------------------------------------------------------------------------------
--  Records
-------------------------------------------------------------------------------
-- byLeft[n] = total healing of the last n ticks; ticks weigh 1 + decay * (mid - k).
local function ByLeft(def, total, ticks)
    local byLeft, decay, mid, acc = {}, def.decay or 0, (ticks - 1) / 2, 0
    for left = 1, ticks do
        acc = acc + 1 + decay * (mid - (ticks - left))
        byLeft[left] = total * acc / ticks
    end
    return byLeft
end

-- One timer chain per cast: repaints its GUIDs at each tick until the HoT
-- ends, or a recast or death has taken every one of them.
local function Run(def, rec)
    local guids = rec.guids
    local function Step()
        if not on then return end
        for g in pairs(guids) do
            local hots = records[g]
            if not (hots and hots[def] == rec) then guids[g] = nil end
        end
        if next(guids) == nil then return end
        local now = GetTime()
        local done = floor((now - rec.t0 + SLACK) / rec.period)
        if done >= rec.ticks then
            for g in pairs(guids) do
                local hots = records[g]
                hots[def] = nil
                if next(hots) == nil then records[g] = nil end
            end
        else
            C_Timer.After(rec.t0 + (done + 1) * rec.period - SLACK - now + 0.01, Step)
        end
        Repaint(guids)
    end
    Step()
end

-- guids: the set of GUIDs the cast landed on; a recast replaces the running HoT.
local function Commit(guids, def, rec)
    if next(guids) == nil then return end
    rec.guids = guids
    for g in pairs(guids) do
        local hots = records[g]
        if not hots then
            hots = {}
            records[g] = hots
        end
        hots[def] = rec
    end
    Run(def, rec)
end

--- Forgets the player's HoTs on guid (a consumer saw the unit die).
function HF.Drop(guid)
    if not records[guid] then return end
    records[guid] = nil
    Repaint({ [guid] = true })
end

-------------------------------------------------------------------------------
--  Recipients
-------------------------------------------------------------------------------
local function GroupUnits(raid)
    local n = raid and GetNumGroupMembers() or GetNumSubgroupMembers()
    if IsSecret(n) then n = 0 end
    return raid and RAID_UNITS or PARTY_UNITS, n
end

--- True when sentName (a plain string) names unit, nil when unit's name is
--- secret. Forever: UnitName returns (first, surname); casts name "First
--- Surname", plus "-Realm" for another realm's player.
local lastSent, lastBare  -- sentName less its realm, for the last name asked
local function NameIs(unit, sentName)
    local full = GetUnitName(unit, true)
    if not IsSecret(full) and full == sentName then return true end
    local first, surname = UnitName(unit)
    if IsSecret(first) then return nil end
    if first == nil then return false end
    if sentName == first then return true end
    if IsSecret(surname) then return nil end
    -- UICore loads after this file: look the helper up at call time.
    local joined = type(surname) == "string" and surname ~= ""
        and EllesmereUI.WithSurname(first, surname, true) or nil
    if sentName == joined then return true end
    -- The last hyphen starts the realm: a surname may hold one.
    if sentName ~= lastSent then
        lastSent, lastBare = sentName, sentName:match("^(.+)%-[^%-]+$")
    end
    return lastBare ~= nil and (lastBare == first or lastBare == joined)
end
HF.NameIs = NameIs

-- The player's own token in the group's numbering ("player" outside a raid).
local function SelfUnit(raid)
    if not raid then return "player" end
    local units, n = GroupUnits(true)
    for i = 1, n do
        local same = UnitIsUnit(units[i], "player")
        if not IsSecret(same) and same then return units[i] end
    end
    return nil
end

local function SameName(unit, first, surname)
    local f, s = UnitName(unit)
    if IsSecret(f) or IsSecret(s) then return false end
    return f == first and s == surname
end

local lastMate  -- the group token UnitKey last matched by name

--- unit's GUID; where the client hides it but not the name (PvP matches),
--- the GUID of the group member of that name. nil otherwise.
function HF.UnitKey(unit)
    local g = PlainGUID(unit)
    if g then return g end
    local first, surname = UnitName(unit)
    if IsSecret(first) or IsSecret(surname) or first == nil then return nil end
    if lastMate and SameName(lastMate, first, surname) then return PlainGUID(lastMate) end
    local units, n = GroupUnits(IsInRaid())
    for i = 0, n do
        local mate = i == 0 and "player" or units[i]
        if SameName(mate, first, surname) then
            lastMate = mate
            return PlainGUID(mate)
        end
    end
    return nil
end

-- The unit SENT names: a group member, a friendly OUTSIDE_UNITS entry, or the
-- player (auto self-cast) for one the player cannot assist. false for any
-- other readable name, nil for an unreadable one.
local function RecipientUnit(sentName)
    if IsSecret(sentName) or type(sentName) ~= "string" or sentName == "" then return nil end
    local raid = IsInRaid()
    if not raid and NameIs("player", sentName) then return "player" end
    local units, n = GroupUnits(raid)
    for i = 1, n do
        if NameIs(units[i], sentName) then return units[i] end
    end
    local selfCast = false
    for i = 1, #OUTSIDE_UNITS do
        local unit = OUTSIDE_UNITS[i]
        if UnitExists(unit) and NameIs(unit, sentName) then
            local assist = UnitCanAssist("player", unit)
            if IsSecret(assist) then return nil end
            if assist then return unit end
            selfCast = true
        end
    end
    if selfCast then return SelfUnit(raid) end
    return false
end

-- Wild Growth's reach among the group: the whole party, or in a raid the
-- named target's subgroup; none for a unit outside the group.
local function PartyOf(sentUnit)
    if IS_OUTSIDE[sentUnit] then return {} end
    local raid = IsInRaid()
    local units, n = GroupUnits(raid)
    if not raid then
        local list = { "player" }
        for i = 1, n do list[#list + 1] = units[i] end
        return list
    end
    local idx = sentUnit and tonumber(sentUnit:match("^raid(%d+)$"))
    local sub = idx and select(3, GetRaidRosterInfo(idx))
    if IsSecret(sub) or sub == nil then return nil end
    local list = {}
    for i = 1, n do
        local s = select(3, GetRaidRosterInfo(i))
        if not IsSecret(s) and s == sub then list[#list + 1] = units[i] end
    end
    return list
end

local function StartWatching()
    watching = watching + 1
    if watching == 1 then castFrame:RegisterEvent("UNIT_AURA") end
end

local function StopWatching()
    watching = watching - 1
    if watching > 0 then return end
    watching = 0
    castFrame:UnregisterEvent("UNIT_AURA")
    wipe(landUnits)
    wipe(landTimes)
    landHead, landTail = 1, 0
end

local function IsGroupToken(unit)
    return unit == "player" or unit:find("^party%d") ~= nil or unit:find("^raid%d") ~= nil
end

-- An aura added or updated on a group unit; the lists are secret in combat,
-- their presence is not. Entries older than any open window are dropped.
local function OnAura(unit, info)
    if IsSecret(unit) or type(unit) ~= "string" or not IsGroupToken(unit) then return end
    if IsSecret(info) or type(info) ~= "table" then return end
    local added, updated = info.addedAuras, info.updatedAuraInstanceIDs
    if not (IsSecret(added) or added ~= nil or IsSecret(updated) or updated ~= nil) then return end
    local now = GetTime()
    landTail = landTail + 1
    landUnits[landTail], landTimes[landTail] = unit, now
    local cutoff = now - LAND_KEEP
    while landHead < landTail and landTimes[landHead] < cutoff do
        landUnits[landHead], landTimes[landHead] = nil, nil
        landHead = landHead + 1
    end
end

-- Commits a cast to the units whose auras changed around SUCCEEDED: within
-- its party for Wild Growth (the named target always), else exactly one.
local function Resolve(cast)
    local from, to = cast.rec.t0 - LAND_BEFORE, cast.rec.t0 + LAND_AFTER
    local landed, n = {}, 0
    for i = landHead, landTail do
        local t = landTimes[i]
        if t >= from and t <= to then
            local g = PlainGUID(landUnits[i])
            if g and not landed[g] then
                landed[g] = true
                n = n + 1
            end
        end
    end
    if cast.party then
        local guids = {}
        if cast.guid then guids[cast.guid] = true end
        for _, unit in ipairs(cast.party) do
            local g = PlainGUID(unit)
            if g and landed[g] then guids[g] = true end
        end
        Commit(guids, cast.def, cast.rec)
    elseif n == 1 then
        Commit(landed, cast.def, cast.rec)
    end
end

-------------------------------------------------------------------------------
--  Casts
-------------------------------------------------------------------------------
-- Reads the amount and duration of "<amount> [...] over <n> sec".
local function Parse(def, spellID)
    local desc = C_Spell.GetSpellDescription(spellID)
    if IsSecret(desc) or type(desc) ~= "string" then return nil end
    local amount, duration = desc:match("(%d[%d,]*)[^%d]-over (%d+) sec")
    amount = amount and tonumber((amount:gsub("%D", "")))
    duration = tonumber(duration)
    if not (amount and duration and amount > 0 and duration >= def.period) then return nil end
    local ticks = floor(duration / def.period + 0.5)
    return { period = def.period, ticks = ticks, byLeft = ByLeft(def, amount, ticks) }
end

-- True when cast was previewed (the caller repaints its GUID).
local function EndPreview(cast)
    if not (cast.guid and previews[cast.guid] == cast) then return false end
    previews[cast.guid] = nil
    return true
end

local function Release(castGUID, cast)
    if not cast or pending[castGUID] ~= cast then return end
    pending[castGUID] = nil
    if cast.land and cast.epoch == epoch then StopWatching() end
    if EndPreview(cast) then RepaintOne(cast.guid) end
end

-- STOP also comes just before a cast's SUCCEEDED: a cast still pending a
-- moment later was cancelled without FAILED or INTERRUPTED.
local function OnStop(castGUID)
    local cast = pending[castGUID]
    if not (cast and previews[cast.guid] == cast) then return end
    C_Timer.After(0.2, function()
        if pending[castGUID] == cast and EndPreview(cast) then RepaintOne(cast.guid) end
    end)
end

-- Amount, duration and recipient are read here, as the cast goes out.
local function OnSent(sentName, castGUID, spellID)
    if IsSecret(castGUID) or castGUID == nil or IsSecret(spellID) or spellID == nil then return end
    local name = C_Spell.GetSpellName(spellID)
    if IsSecret(name) or name == nil then return end
    local def = defs[name]
    if not def then return end
    local unit = RecipientUnit(sentName)
    if unit == false then return end
    local cast = { def = def, epoch = epoch }
    if unit then
        cast.guid = PlainGUID(unit)
        if not cast.guid then return end
    end
    cast.rec = Parse(def, spellID)
    if not cast.rec then return end
    if def.party then
        cast.party = PartyOf(unit)
        if not cast.party then return end
        cast.land = true
    else
        cast.land = cast.guid == nil
    end
    if cast.land then StartWatching() end
    pending[castGUID] = cast
    C_Timer.After(PENDING_TIMEOUT, function() Release(castGUID, cast) end)
    -- Shown while it casts, beside the heal prediction of its direct heal.
    if cast.guid and not cast.party then
        previews[cast.guid] = cast
        RepaintOne(cast.guid)
    end
end

local function OnSucceeded(castGUID)
    if IsSecret(castGUID) or castGUID == nil then return end
    local cast = pending[castGUID]
    if not cast then return end
    pending[castGUID] = nil
    EndPreview(cast)  -- the commit below repaints
    cast.rec.t0 = GetTime()
    if not cast.land then
        Commit({ [cast.guid] = true }, cast.def, cast.rec)
        return
    end
    C_Timer.After(LAND_AFTER, function()
        if cast.epoch ~= epoch then return end
        Resolve(cast)
        StopWatching()
    end)
end

castFrame:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
    if event == "UNIT_AURA" then
        OnAura(a1, a2)                 -- unit, updateInfo
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        OnSucceeded(a2)                -- unit, castGUID, spellID
    elseif event == "UNIT_SPELLCAST_SENT" then
        OnSent(a2, a3, a4)             -- unit, target name, castGUID, spellID
    elseif IsSecret(a2) or a2 == nil then
        return
    elseif event == "UNIT_SPELLCAST_STOP" then
        OnStop(a2)                     -- unit, castGUID, spellID
    else
        Release(a2, pending[a2])       -- FAILED / INTERRUPTED: unit, castGUID, spellID
    end
end)

-------------------------------------------------------------------------------
--  Consumers
-------------------------------------------------------------------------------
local function Reset()
    epoch = epoch + 1
    watching = 0
    wipe(pending)
    wipe(previews)
    wipe(landUnits)
    wipe(landTimes)
    landHead, landTail = 1, 0
    wipe(records)
end

--- Registers fn(guids) under key, or removes it (fn nil). Tracking runs while
--- any consumer is registered; fn repaints what shows a GUID in the set
--- (read it during the call only), everything for nil.
function HF.SetConsumer(key, fn)
    consumers[key] = fn
    local want = next(consumers) ~= nil and HF.Supported()
    if want == on then return end
    on = want
    Reset()
    if on then
        local _, classFile = UnitClass("player")
        defs = HOTS[classFile]
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_FAILED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_INTERRUPTED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_STOP", "player")
    else
        castFrame:UnregisterAllEvents()
    end
end
