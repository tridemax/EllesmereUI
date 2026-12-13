if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EllesmereUI_DotForecast.lua
--
--  DoT Forecast tracker (WoW Forever druids, English clients): the damage the
--  player's DoTs have yet to deal, per GUID, scheduled from the player's casts
--  and live spell descriptions. Tracks only while a consumer is set. A cast
--  counts once its victim's auras change, heard on the target or focus, or on
--  the nameplate or boss token of their targets. A target or focus whose GUID
--  the client hides (PvP matches) keeps its DoTs until that unit changes.
--  Exception to "no wall-clock timers as logic gates": Forever hides enemy
--  health, auras and the combat log, so ticks, landing and expiry are timed.
-------------------------------------------------------------------------------
if not EllesmereUI.IS_FOREVER then return end

local HF = EllesmereUI.HotForecast
local IsSecret = issecretvalue or function() return false end
local GetTime, UnitExists, UnitCanAttack = GetTime, UnitExists, UnitCanAttack
local pairs, next, type, tonumber, pcall, floor, wipe = pairs, next, type, tonumber, pcall, math.floor, wipe
local tremove = table.remove
local PlainGUID, NameIs = HF.PlainGUID, HF.NameIs

local DF = {}
EllesmereUI.DotForecast = DF
DF.DEFAULT_COLOR = { r = 1, g = 1, b = 1, a = 0.55 }
DF.STRIPE_TEX = HF.STRIPE_TEX
DF.PlainGUID, DF.IsDead = PlainGUID, HF.IsDead

-- base: rank 1 spell ID (ranks share its name). period: seconds per tick.
-- amount, duration: positions of those numbers in the description.
-- combo: the description lists "<n> point(s): <damage> damage over <sec> sec".
local DOTS = {
    DRUID = {
        -- "Rake the target for 42 damage and an additional 85 damage over 9 sec.  Awards 1 combo point."
        { base = 1822, period = 3, amount = 2, duration = 3 },
        -- "Burns the enemy for 71 to 84 Arcane damage and then an additional 132 Arcane damage over 12 sec."
        { base = 8921, period = 3, amount = 3, duration = 4 },
        -- "... decreasing their chance to hit by 2% and causing 66 Nature damage over 12 sec."
        { base = 5570, period = 2, amount = 2, duration = 3 },
        -- "... by your Attack Power:  1 point  : 111 damage over 12 sec.  2 points: 174 damage over 12 sec. ..."
        { base = 1079, period = 2, combo = true },
    },
}
local MAX_COMBO = 5
local LOCALES = { enUS = true, enGB = true }  -- descriptions are parsed in English

local SLACK = 0.2  -- a tick's health event can arrive this early
local EXPIRE_GRACE = 0.5
-- The victim's aura change can arrive before or after SUCCEEDED.
local LAND_BEFORE, LAND_AFTER = 0.3, 0.6
-- A watched nameplate or boss token is heard this long from SENT.
local WATCH_TIME = 3
-- Foes SENT can name, checked in this order; the last two have no unit events.
local FOE_UNITS = { "target", "focus", "targettarget", "focustarget" }
local UNHEARD = { targettarget = true, focustarget = true }
local CHANGED = { PLAYER_TARGET_CHANGED = "target", PLAYER_FOCUS_CHANGED = "focus" }
local FOE_TOKENS = {}  -- nameplate1..40, boss1..5
for i = 1, 40 do FOE_TOKENS[i] = "nameplate" .. i end
for i = 1, 5 do FOE_TOKENS[40 + i] = "boss" .. i end

local consumers = {}  -- [key] = fn(guids); guids nil: everything
local on = false
local byName          -- [spell name] = DOTS entry
-- [GUID] = { [def] = { t0, period, ticks, perTick | byLeft } }; byLeft[ticks left] = damage, maybe secret
local records = {}
local pending         -- DoT cast between SENT and SUCCEEDED
local comboCurves = {}  -- [ticks left] = step curve
local waiting = {}    -- casts not yet seen landing, oldest first
local lastAt = {}     -- [unit] = last aura change on a foe token
local lastGuid = {}   -- and that unit's key then
local standIn = {}    -- [target or focus] = key of the foe there whose GUID is hidden
local standIns = 0
local watched = {}    -- [nameplate or boss token] = when its watch ends
local epoch = 0       -- bumped on every start and stop; older timers stand down
local castFrame = CreateFrame("Frame")  -- events only while a consumer is set
local watchFrame = CreateFrame("Frame") -- UNIT_AURA of the watched tokens only

--- True on a client and class the forecast can run on.
function DF.Supported()
    if not LOCALES[GetLocale()] then return false end
    local _, classFile = UnitClass("player")
    local defs = DOTS[classFile]
    if not defs then return false end
    if not (byName and next(byName)) then
        byName = {}
        for i = 1, #defs do
            local def = defs[i]
            local name = C_Spell.GetSpellName(def.base)
            if not IsSecret(name) and name ~= nil and name ~= "" then byName[name] = def end
        end
    end
    return next(byName) ~= nil
end

--- True while any DoT is tracked.
function DF.Any()
    return next(records) ~= nil
end

--- Damage left on guid: the plain part, the secret part (bar values only)
--- and whether a secret part exists.
function DF.Remaining(guid)
    local dots = records[guid]
    if not dots then return 0, nil, false end
    local now = GetTime()
    local plain, secret, hasSecret = 0, nil, false
    for _, rec in pairs(dots) do
        local left = rec.ticks - floor((now - rec.t0 + SLACK) / rec.period)
        if left > 0 then
            if rec.perTick then
                plain = plain + left * rec.perTick
            else
                local v = rec.byLeft[left]
                if IsSecret(v) then
                    secret, hasSecret = v, true
                else
                    plain = plain + v
                end
            end
        end
    end
    return plain, secret, hasSecret
end

local one = {}
local function RepaintOne(guid)
    wipe(one)
    one[guid] = true
    for _, fn in pairs(consumers) do fn(one) end
end

--- Forgets guid's DoTs (call when its unit is dead).
function DF.Drop(guid)
    if not records[guid] then return end
    records[guid] = nil
    RepaintOne(guid)
end

-------------------------------------------------------------------------------
--  Records
-------------------------------------------------------------------------------
local function Commit(guid, def, rec)
    local dots = records[guid]
    if not dots then
        dots = {}
        records[guid] = dots
    end
    dots[def] = rec  -- a recast replaces the running DoT
    C_Timer.After(rec.ticks * rec.period + EXPIRE_GRACE, function()
        if dots[def] ~= rec then return end
        dots[def] = nil
        if next(dots) == nil and records[guid] == dots then records[guid] = nil end
        if on then RepaintOne(guid) end
    end)
    RepaintOne(guid)
end

-- A miss adds no aura: a cast counts once its victim's UNIT_AURA adds or
-- updates one, from LAND_BEFORE before SUCCEEDED to LAND_AFTER after it.
local function LandedSince(guid, from)
    for unit, t in pairs(lastAt) do
        if lastGuid[unit] == guid and t >= from then return true end
    end
    return false
end

local function Await(guid, def, rec)
    if LandedSince(guid, GetTime() - LAND_BEFORE) then
        Commit(guid, def, rec)
        return
    end
    local w = { guid = guid, def = def, rec = rec }
    waiting[#waiting + 1] = w
    C_Timer.After(LAND_AFTER, function()
        for i = #waiting, 1, -1 do
            if waiting[i] == w then tremove(waiting, i) end
        end
    end)
end

-- Several foes fit the cast's name: when the window closes, the one that
-- landed takes it; none or more, and it is dropped.
local function Settle(foes, def, rec)
    local e = epoch
    C_Timer.After(LAND_AFTER, function()
        if e ~= epoch then return end
        local from, hit = rec.t0 - LAND_BEFORE, nil
        for i = 1, #foes do
            if LandedSince(foes[i].guid, from) then
                if hit then return end
                hit = foes[i].guid
            end
        end
        if hit then Commit(hit, def, rec) end
    end)
end

-- A foe's GUID; for a target or focus whose GUID is hidden, a stand-in
-- that Retire ends. Records and frames key on this.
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
DF.UnitKey = FoeKey

-- A new unit at target or focus: its stand-in and that one's DoTs go.
local function Retire(unit)
    local key = standIn[unit]
    if not key then return end
    standIn[unit] = nil
    if not records[key] then return end
    records[key] = nil
    -- Everything: the frame that showed key already reads a new one.
    for _, fn in pairs(consumers) do fn(nil) end
end

-- The lists are secret in combat; their presence is not.
local function OnAura(unit, info)
    if IsSecret(info) or type(info) ~= "table" then return end
    local added, updated = info.addedAuras, info.updatedAuraInstanceIDs
    if not (IsSecret(added) or added ~= nil or IsSecret(updated) or updated ~= nil) then return end
    local guid = FoeKey(unit)
    if not guid then return end
    lastAt[unit], lastGuid[unit] = GetTime(), guid
    local i = 1
    while waiting[i] do
        local w = waiting[i]
        if w.guid == guid then
            tremove(waiting, i)
            Commit(w.guid, w.def, w.rec)
        else
            i = i + 1
        end
    end
end

-------------------------------------------------------------------------------
--  Casts
-------------------------------------------------------------------------------
-- The numbers in text, in order, separators dropped.
local function Numbers(text)
    local out = {}
    for s in text:gmatch("%d[%d,%.]*") do
        out[#out + 1] = tonumber((s:gsub("%D", "")))
    end
    return out
end

local function Description(spellID)
    local desc = C_Spell.GetSpellDescription(spellID)
    if IsSecret(desc) or desc == nil then return nil end
    return Numbers(desc)
end

local function DefFor(spellID)
    if IsSecret(spellID) or spellID == nil then return nil end
    local name = C_Spell.GetSpellName(spellID)
    if IsSecret(name) or name == nil then return nil end
    return byName[name]
end

-- The foes SENT's name fits, one per GUID, or nil. An unreadable name fits
-- the target if it is a foe, else every foe; a secret target name fits the
-- target when no other unit does.
local function SentFoes(sentName)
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

-- The nameplate or boss token showing guid, or nil.
local function HeardToken(guid)
    for i = 1, #FOE_TOKENS do
        local token = FOE_TOKENS[i]
        if PlainGUID(token) == guid then return token end
    end
    return nil
end

-- Registers UNIT_AURA for the two watches that end last.
local function Rewatch()
    local a, b, ta, tb
    for token, ends in pairs(watched) do
        if not a or ends > ta then
            a, ta, b, tb = token, ends, a, ta
        elseif not b or ends > tb then
            b, tb = token, ends
        end
    end
    watchFrame:UnregisterEvent("UNIT_AURA")
    if b then
        watchFrame:RegisterUnitEvent("UNIT_AURA", a, b)
    elseif a then
        watchFrame:RegisterUnitEvent("UNIT_AURA", a)
    end
end

local function Watch(token)
    local ends = GetTime() + WATCH_TIME
    watched[token] = ends
    Rewatch()
    local e = epoch
    C_Timer.After(WATCH_TIME, function()
        if e ~= epoch or watched[token] ~= ends then return end
        watched[token] = nil
        Rewatch()
    end)
end

watchFrame:SetScript("OnEvent", function(_, _, unit, info) OnAura(unit, info) end)

-- { A1 .. A5 } and the duration; nil unless the point counts read 1..5 in order.
local function ComboAmounts(nums)
    local duration = nums[3]
    local amounts = {}
    for k = 1, MAX_COMBO do
        local amount = nums[3 * k - 1]
        if nums[3 * k - 2] ~= k or nums[3 * k] ~= duration or not amount or amount <= 0 then return nil end
        amounts[k] = amount
    end
    return amounts, duration
end

-- byLeft for the combo points about to be spent on unit; secret when they are.
local function ComboByLeft(amounts, ticks, unit)
    local byLeft = {}
    local cp = GetComboPoints and GetComboPoints("player", unit)
    if not IsSecret(cp) and type(cp) == "number" and amounts[cp] then
        local amount = amounts[cp]
        for left = 1, ticks do byLeft[left] = amount * left / ticks end
        return byLeft
    end
    for left = 1, ticks do
        local curve = comboCurves[left]
        if not curve then
            curve = C_CurveUtil.CreateCurve()
            curve:SetType(Enum.LuaCurveType.Step)
            comboCurves[left] = curve
        end
        curve:ClearPoints()
        curve:AddPoint(0, 0)
        -- Steps half a point early: the fraction is a float.
        for k = 1, MAX_COMBO do
            curve:AddPoint((k - 0.5) / MAX_COMBO, amounts[k] * left / ticks)
        end
        local ok, v = pcall(UnitPowerPercent, "player", Enum.PowerType.ComboPoints, true, curve)
        if not ok or type(v) == "nil" then return nil end
        byLeft[left] = v
    end
    return byLeft
end

local function Ticks(def, duration)
    return floor(duration / def.period + 0.5)
end

-- The record for a cast at unit; SUCCEEDED sets t0.
local function NewRecord(def, nums, unit)
    if def.combo then
        local amounts, duration = ComboAmounts(nums)
        if not amounts or duration < def.period then return nil end
        local ticks = Ticks(def, duration)
        local byLeft = ComboByLeft(amounts, ticks, unit)
        if not byLeft then return nil end
        return { period = def.period, ticks = ticks, byLeft = byLeft }
    end
    local total, duration = nums[def.amount], nums[def.duration]
    if not (total and duration and total > 0 and duration >= def.period) then return nil end
    local ticks = Ticks(def, duration)
    return { period = def.period, ticks = ticks, perTick = total / ticks }
end

-- Read victim, description and combo points at SENT: by SUCCEEDED the target
-- may differ and the points are spent. Other spells keep pending (a macro's /use).
local function OnSent(sentName, castGUID, spellID)
    local def = DefFor(spellID)
    if not def then return end
    pending = nil
    if IsSecret(castGUID) or castGUID == nil then return end
    local foes = SentFoes(sentName)
    if not foes then return end
    -- Every foe's landing must be heard, or the cast is dropped.
    for i = 1, #foes do
        local foe = foes[i]
        if UNHEARD[foe.unit] then
            foe.token = HeardToken(foe.guid)
            if not foe.token then return end
        end
    end
    local nums = Description(spellID)
    if not nums then return end
    local rec = NewRecord(def, nums, foes[1].unit)
    if not rec then return end
    pending = { castGUID = castGUID, foes = foes, def = def, rec = rec }
    for i = 1, #foes do
        if foes[i].token then Watch(foes[i].token) end
    end
end

local function OnSucceeded(castGUID)
    local pend = pending
    if not pend or IsSecret(castGUID) or pend.castGUID ~= castGUID then return end
    pending = nil
    pend.rec.t0 = GetTime()
    if #pend.foes == 1 then
        Await(pend.foes[1].guid, pend.def, pend.rec)
    else
        Settle(pend.foes, pend.def, pend.rec)
    end
end

castFrame:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
    if event == "UNIT_AURA" then
        OnAura(a1, a2)               -- unit, updateInfo
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        OnSucceeded(a2)              -- unit, castGUID, spellID
    elseif event == "UNIT_SPELLCAST_SENT" then
        OnSent(a2, a3, a4)           -- unit, target name, castGUID, spellID
    else
        Retire(CHANGED[event])
    end
end)

-------------------------------------------------------------------------------
--  Consumers
-------------------------------------------------------------------------------
local function Reset()
    epoch = epoch + 1
    pending = nil
    wipe(waiting)
    wipe(lastAt)
    wipe(lastGuid)
    wipe(watched)
    watchFrame:UnregisterAllEvents()
    wipe(standIn)
    wipe(records)
end

--- Sets consumer key to fn(guids), or removes it (fn nil); fn repaints what
--- shows those GUIDs. Tracking runs while any consumer is set.
function DF.SetConsumer(key, fn)
    consumers[key] = fn
    local want = next(consumers) ~= nil and DF.Supported()
    if want == on then return end
    on = want
    Reset()
    if on then
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        castFrame:RegisterUnitEvent("UNIT_AURA", "target", "focus")
        for event in pairs(CHANGED) do castFrame:RegisterEvent(event) end
    else
        castFrame:UnregisterAllEvents()
    end
end
