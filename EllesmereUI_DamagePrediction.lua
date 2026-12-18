if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EllesmereUI_DamagePrediction.lua
--
--  Damage Prediction tracker (WoW Forever, English clients): the damage of the
--  player's nukes and channels (HITS) still to land, per foe key
--  (EllesmereUI_DamageForecast.lua). Tracks only while a consumer is set.
--  A nuke lands on its victim's next health change after SUCCEEDED; a channel
--  fires one missile per period and lands one fired missile per change.
--  Exception to "no wall-clock timers as logic gates": Forever hides enemy
--  health and the combat log, so misses, lost casts and missiles are timed.
-------------------------------------------------------------------------------
if not EllesmereUI.IS_FOREVER then return end

local HF, DMG = EllesmereUI.HotForecast, EllesmereUI.DamageForecast
local IsSecret = issecretvalue or function() return false end
local pairs, next, wipe = pairs, next, wipe
local floor, min, max = math.floor, math.min, math.max
local tremove = table.remove
local GetTime, UnitChannelInfo = GetTime, UnitChannelInfo
local FoeKey, SentFoes, HeardToken = DMG.UnitKey, DMG.SentFoes, DMG.HeardToken

local DP = {}
EllesmereUI.DamagePrediction = DP
DP.DEFAULT_COLOR = { r = 1, g = 0.2, b = 0.2, a = 0.75 }
DP.PlainGUID, DP.IsDead, DP.UnitKey = HF.PlainGUID, HF.IsDead, FoeKey

-- base: rank 1 spell ID. Nuke: low, high = positions of its damage range in
-- the description. Channel: perTick = position of its missile damage;
-- missiles, or ranks[spellID] for fewer; period = seconds per missile when
-- the channel's length is unreadable.
local HITS = {
    DRUID = {
        -- "Causes <low> to <high> Arcane damage to the target."
        { base = 2912, low = 1, high = 2 },
        -- "Causes <low> to <high> Nature damage to the target."
        { base = 5176, low = 1, high = 2 },
    },
    SHAMAN = {
        -- "Casts a bolt of lightning at the target for <low> to <high> Nature damage."
        { base = 403, low = 1, high = 2 },
        -- "Hurls a lightning bolt at the enemy, dealing <low> to <high> Nature
        -- damage and then jumping ..." (the first target's share only)
        { base = 421, low = 1, high = 2 },
    },
    MAGE = {
        -- "Hurls a fiery ball that causes <low> to <high> Fire damage and an
        -- additional <n> Fire damage over <n> sec." (the hit only)
        { base = 133, low = 1, high = 2 },
        -- "Launches a bolt of frost at the enemy, causing <low> to <high> Frost damage ..."
        { base = 116, low = 1, high = 2 },
        -- "Hurls an immense fiery boulder that causes <low> to <high> Fire damage
        -- and an additional <n> Fire damage over <n> sec." (the hit only)
        { base = 11366, low = 1, high = 2 },
        -- "Scorch the enemy for <low> to <high> Fire damage."
        { base = 2948, low = 1, high = 2 },
        -- "Blasts the target with energy, dealing <low> to <high> Arcane damage. ..."
        { base = 400574, low = 1, high = 2 },
        -- "Launches a projectile of pure Arcane energy at the enemy target,
        -- causing <low> to <high> Arcane damage. ..."
        { base = 1326079, low = 1, high = 2 },
        -- "Launches Arcane Missiles at the enemy, causing <perTick> Arcane
        -- damage each second for <n> sec." Missiles by rank, never from <n>:
        -- Missile Barrage halves <n>, not the missiles.
        { base = 5143, perTick = 1, missiles = 5, ranks = { [5143] = 3, [5144] = 4 }, period = 1 },
    },
}

-- A cast with no end by then is dropped (longer than any channel and its last flight).
local PENDING_TIMEOUT = 10
-- STOP also comes just before SUCCEEDED: a cast not flying this long after was cancelled.
local STOP_GRACE = 0.2
-- Longer than any hit's flight; a miss shows until then.
local FLIGHT_MAX = 2
-- A CHANNEL_STOP this close to the channel's end is its natural end.
local END_SLACK = 0.25
-- Rounding guard for a missile count at a period's edge.
local EPS = 0.01

local consumers = {}  -- [key] = fn(guids); guids nil: everything
local on = false
local byName          -- [spell name] = HITS entry
-- [castGUID] = { castGUID, guid, amount, unit, flying }; a channel adds name,
-- perTick, ticks, period, and from CHANNEL_START t0, t1, chanStart, landed, stopped.
local shots = {}
local flying = {}     -- shots landing on victim health changes, oldest first
local pendingChan     -- the channel sent last, before its CHANNEL_START
local liveChan        -- the channel running
local castFrame = CreateFrame("Frame")  -- events only while a consumer is set
local landFrame = CreateFrame("Frame")  -- UNIT_HEALTH of the flying shots' units only

--- True on a client and class the prediction can run on.
function DP.Supported()
    if not DMG.English() then return false end
    local _, classFile = UnitClass("player")
    local defs = HITS[classFile]
    if not defs then return false end
    if not (byName and next(byName)) then byName = DMG.ByName(defs) end
    return next(byName) ~= nil
end

--- The spells this character's prediction covers, for a tooltip:
--- "A, B or C" (nil when none).
function DP.SpellList()
    local _, classFile = UnitClass("player")
    local defs, names = HITS[classFile], {}
    for i = 1, defs and #defs or 0 do
        names[#names + 1] = DMG.SpellName(defs[i].base)
    end
    if #names == 0 then return nil end
    if #names == 1 then return names[1] end
    return table.concat(names, ", ", 1, #names - 1) .. " or " .. names[#names]
end

--- True while any hit is on its way.
function DP.Any()
    return next(shots) ~= nil
end

-- A started channel's missiles in all, past any pushback or early stop.
local function Missiles(shot)
    return min(shot.ticks, floor((shot.t1 - shot.t0) / shot.period + EPS))
end

-- The missiles a started channel has fired by now.
local function Fired(shot, now)
    local n = Missiles(shot)
    if shot.stopped then return n end
    return min(n, max(0, floor((now - shot.t0) / shot.period + EPS)))
end

-- A started channel counts missiles not landed when heard, else not fired.
local function Amount(shot, now)
    if not shot.t0 then return shot.amount end
    local landed = shot.unit and shot.landed or Fired(shot, now)
    local left = Missiles(shot) - landed
    return left > 0 and left * shot.perTick or 0
end

--- The damage on its way to guid.
function DP.Incoming(guid)
    local sum, now = 0, GetTime()
    for _, shot in pairs(shots) do
        if shot.guid == guid then sum = sum + Amount(shot, now) end
    end
    return sum
end

local one = {}
local function RepaintOne(guid)
    wipe(one)
    one[guid] = true
    for _, fn in pairs(consumers) do fn(one) end
end

-------------------------------------------------------------------------------
--  Shots
-------------------------------------------------------------------------------
-- Hears the landing of the two oldest flying shots.
local function ListenLand()
    landFrame:UnregisterEvent("UNIT_HEALTH")
    local a, b = flying[1], flying[2]
    a, b = a and a.unit, b and b.unit
    if b == a then b = nil end
    if b then
        landFrame:RegisterUnitEvent("UNIT_HEALTH", a, b)
    elseif a then
        landFrame:RegisterUnitEvent("UNIT_HEALTH", a)
    end
end

-- False when shot was already gone.
local function ForgetShot(shot)
    if not shot or shots[shot.castGUID] ~= shot then return false end
    shots[shot.castGUID] = nil
    if pendingChan == shot then pendingChan = nil end
    if liveChan == shot then liveChan = nil end
    if shot.flying then
        for i = #flying, 1, -1 do
            if flying[i] == shot then tremove(flying, i) end
        end
        ListenLand()
    end
    return true
end

local function EndShot(shot)
    if ForgetShot(shot) then RepaintOne(shot.guid) end
end

--- Forgets the hits on guid (call when its unit is dead).
function DP.Drop(guid)
    local had = false
    for _, shot in pairs(shots) do
        if shot.guid == guid and ForgetShot(shot) then had = true end
    end
    if had then RepaintOne(guid) end
end

-- A stand-in retired (a new unit at target or focus): its hits go.
local function Retire(key)
    local had = false
    for _, shot in pairs(shots) do
        if shot.guid == key and ForgetShot(shot) then had = true end
    end
    if not had then return end
    -- Repaint everything: the frame that showed key already reads a new unit.
    for _, fn in pairs(consumers) do fn(nil) end
end

-- The unit to hear guid's health on: its nameplate or boss token first, as
-- target and focus switch units on retarget; nil when none shows it.
local function HeardUnit(guid)
    local token = HeardToken(guid)
    if token then return token end
    if FoeKey("target") == guid then return "target" end
    if FoeKey("focus") == guid then return "focus" end
    return nil
end

-- Past SUCCEEDED a shot flies until its victim's health changes.
local function Fly(shot)
    shot.unit = HeardUnit(shot.guid)
    if not shot.unit then
        EndShot(shot)
        return
    end
    shot.flying = true
    flying[#flying + 1] = shot
    ListenLand()
    C_Timer.After(FLIGHT_MAX, function() EndShot(shot) end)
end

-- A victim health change lands its oldest shot: a nuke ends, a channel lands
-- one fired missile (a channel with none in the air passes it on).
landFrame:SetScript("OnEvent", function(_, _, unit)
    local key = FoeKey(unit)
    if not key then return end
    local now = GetTime()
    for i = 1, #flying do
        local shot = flying[i]
        if shot.guid == key then
            if not shot.t0 then
                EndShot(shot)
                return
            end
            if Fired(shot, now) > shot.landed then
                shot.landed = shot.landed + 1
                if shot.stopped and shot.landed >= Missiles(shot) then
                    EndShot(shot)
                else
                    RepaintOne(key)
                end
                return
            end
        end
    end
end)

-------------------------------------------------------------------------------
--  Casts
-------------------------------------------------------------------------------
-- Read victim and amount at SENT: by SUCCEEDED the target may differ. A name
-- that fits several foes shows nothing.
local function OnSent(sentName, castGUID, spellID)
    if IsSecret(castGUID) or castGUID == nil then return end
    local name = DMG.SpellName(spellID)
    local def = name and byName[name]
    if not def then return end
    local foes = SentFoes(sentName)
    if not foes or #foes ~= 1 then return end
    local nums = DMG.Description(spellID)
    if not nums then return end
    local shot = { castGUID = castGUID, guid = foes[1].guid }
    if def.perTick then
        local per = nums[def.perTick]
        if not (per and per > 0) then return end
        shot.name, shot.perTick, shot.period = name, per, def.period
        shot.ticks = def.ranks[spellID] or def.missiles
        shot.amount = per * shot.ticks  -- until CHANNEL_START
        if pendingChan then EndShot(pendingChan) end
        pendingChan = shot
    else
        local low = nums[def.low]
        if not (low and low > 0) then return end
        local high = nums[def.high]
        if not (high and high >= low) then high = low end
        shot.amount = (low + high) / 2
    end
    shots[castGUID] = shot
    C_Timer.After(PENDING_TIMEOUT, function() EndShot(shot) end)
    RepaintOne(shot.guid)
end

local function OnStop(castGUID)
    local shot = shots[castGUID]
    if not shot or shot.flying or shot.perTick then return end
    C_Timer.After(STOP_GRACE, function()
        if not shot.flying then EndShot(shot) end
    end)
end

-------------------------------------------------------------------------------
--  Channels
-------------------------------------------------------------------------------
-- The player's channel start and end in seconds; nil when none (or secret).
local function ChannelTimes()
    local _, _, _, startMS, endMS = UnitChannelInfo("player")
    if IsSecret(startMS) or IsSecret(endMS) or startMS == nil or endMS == nil then return nil end
    return startMS / 1000, endMS / 1000
end

-- Ends a channel: unfired missiles go, those in the air land within FLIGHT_MAX.
local function Finish(shot)
    if liveChan == shot then liveChan = nil end
    if shots[shot.castGUID] ~= shot then return end
    local now = GetTime()
    if now < shot.t1 - END_SLACK then shot.t1 = now end
    shot.stopped = true
    if not shot.unit or shot.landed >= Missiles(shot) then
        EndShot(shot)
        return
    end
    RepaintOne(shot.guid)
    C_Timer.After(FLIGHT_MAX, function() EndShot(shot) end)
end

-- castGUID may be nil on a channel: the channel sent last then.
local function OnChannelStart(castGUID, spellID)
    local shot = not IsSecret(castGUID) and castGUID ~= nil and shots[castGUID] or pendingChan
    if not (shot and shot.perTick and not shot.t0 and not shot.flying) then return end
    if DMG.SpellName(spellID) ~= shot.name then return end
    -- An instant recast can bring the old channel's STOP after this START.
    if liveChan then Finish(liveChan) end
    if pendingChan == shot then pendingChan = nil end
    -- Timed on GetTime from now; the channel's own times give only its length.
    local s, e = ChannelTimes()
    local length = s and e - s
    if length and length > 0 then
        shot.period, shot.chanStart = length / shot.ticks, s
    else
        length = shot.ticks * shot.period
    end
    shot.t0 = GetTime()
    shot.t1 = shot.t0 + length
    shot.landed = 0
    shot.unit = HeardUnit(shot.guid)
    if shot.unit then
        shot.flying = true
        flying[#flying + 1] = shot
        ListenLand()
    end
    liveChan = shot
    RepaintOne(shot.guid)
end

-- Pushback: the channel's end moved and the missiles past it are lost.
local function OnChannelUpdate()
    local shot = liveChan
    local s, e = ChannelTimes()
    if not (shot and s) then return end
    shot.t1 = shot.t0 + e - (shot.chanStart or s)
    RepaintOne(shot.guid)
end

local function OnChannelStop(castGUID)
    local shot = not IsSecret(castGUID) and castGUID ~= nil and shots[castGUID]
    if shot then
        if shot == liveChan then
            Finish(shot)
        elseif not shot.t0 and not shot.flying then
            EndShot(shot)
        end
        return
    end
    -- No ID and a channel still running: an older channel's late STOP, which
    -- the running one's START already finished.
    if ChannelTimes() then return end
    if liveChan then Finish(liveChan) end
end

castFrame:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
    if event == "UNIT_SPELLCAST_SENT" then
        OnSent(a2, a3, a4)           -- a1 unit, target name, castGUID, spellID
    elseif event == "UNIT_SPELLCAST_CHANNEL_START" then
        OnChannelStart(a2, a3)       -- unit, castGUID, spellID
    elseif event == "UNIT_SPELLCAST_CHANNEL_UPDATE" then
        OnChannelUpdate()
    elseif event == "UNIT_SPELLCAST_CHANNEL_STOP" then
        OnChannelStop(a2)            -- unit, castGUID, spellID
    elseif IsSecret(a2) or a2 == nil then
        return
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        local shot = shots[a2]       -- unit, castGUID, spellID; a channel's comes at its start
        if shot and not shot.flying and not shot.perTick then Fly(shot) end
    elseif event == "UNIT_SPELLCAST_STOP" then
        OnStop(a2)                   -- unit, castGUID, spellID
    else                             -- FAILED / INTERRUPTED: unit, castGUID, spellID
        local shot = shots[a2]
        if not (shot and shot.t0) then
            EndShot(shot)
        elseif not shot.stopped then
            Finish(shot)             -- a started channel: its missiles in the air still land
        end
    end
end)

-------------------------------------------------------------------------------
--  Consumers
-------------------------------------------------------------------------------
--- Sets consumer key to fn(guids), or removes it (fn nil); fn repaints what
--- shows those keys (everything for nil). Tracking runs while any consumer is set.
function DP.SetConsumer(key, fn)
    consumers[key] = fn
    local want = next(consumers) ~= nil and DP.Supported()
    if want == on then return end
    on = want
    wipe(shots)
    wipe(flying)
    pendingChan, liveChan = nil, nil
    landFrame:UnregisterAllEvents()
    if on then
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_FAILED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_INTERRUPTED", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_STOP", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_START", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_UPDATE", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_STOP", "player")
        DMG.Use("prediction", Retire)
    else
        castFrame:UnregisterAllEvents()
        DMG.Use("prediction", nil)
    end
end
