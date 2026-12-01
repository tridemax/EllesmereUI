if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Nameplates_DotForecast.lua
--
--  DoT Forecast (WoW Forever druids, Extras, default off): stripes the part of
--  an enemy's health that the player's Rake, Rip and Moonfire have yet to deal.
--
--  Forever hides enemy health, target auras (they error in combat) and the
--  combat log, so DoTs are tracked from the player's own casts: the live spell
--  description gives total and duration, kept per target GUID as a tick
--  schedule. Rip's combo points are secret: UnitPowerPercent maps them through
--  a curve engine-side, and its part draws on a second bar stacked to the left.
--  Not seen: early removal, target-side damage taken modifiers, and another
--  player's aura landing in a miss's window (it then shows).
--
--  Exception to "no wall-clock timers as logic gates": with no combat log or
--  readable aura, tick count (SLACK), landing (LAND_*) and expiry are timed.
-------------------------------------------------------------------------------
local _, ns = ...
local I = ns._npInternals
-- Exports nothing to I, so it stays out of the I.broken chain.
if not I or I.broken then return end

local IsSecret = issecretvalue or function() return false end
local GetTime, UnitGUID, UnitExists, UnitCanAttack = GetTime, UnitGUID, UnitExists, UnitCanAttack
local UnitHealthMax = UnitHealthMax
local pairs, next, type, tonumber, pcall, floor = pairs, next, type, tonumber, pcall, math.floor
local tremove = table.remove

local p
I.profileSetters[#I.profileSetters + 1] = function(v) p = v end

-- base: rank 1 spell (ranks share its name); period: seconds per tick.
-- amount, duration: positions of those numbers in the description.
-- combo: the description lists "<n> point(s): <damage> damage over <sec> sec".
local DOTS = {
    DRUID = {
        -- "Rake the target for 42 damage and an additional 85 damage over 9 sec.  Awards 1 combo point."
        { base = 1822, period = 3, amount = 2, duration = 3 },
        -- "Burns the enemy for 71 to 84 Arcane damage and then an additional 132 Arcane damage over 12 sec."
        { base = 8921, period = 3, amount = 3, duration = 4 },
        -- "... by your Attack Power:  1 point  : 111 damage over 12 sec.  2 points: 174 damage over 12 sec. ..."
        { base = 1079, period = 2, combo = true },
    },
}
local MAX_COMBO = 5

-- A tick's health event can arrive slightly before its scheduled time.
local SLACK = 0.2
local EXPIRE_GRACE = 0.5

local STRIPE_TEX = ns.NP_ABSORB_STYLE_TEX.striped
local STRIPE_R, STRIPE_G, STRIPE_B, STRIPE_A = 1, 1, 1, 0.55

local byName          -- [spell name] = DOTS entry
-- [GUID] = { [DOTS entry] = { t0, period, ticks, perTick | byLeft } };
-- byLeft[ticks left] = remaining damage, possibly secret.
local records = {}
local pending         -- combo DoT between SENT and SUCCEEDED
local comboCurves = {}  -- [ticks left] = step curve
local castFrame = CreateFrame("Frame")  -- no events while the feature is off

-------------------------------------------------------------------------------
--  Forecast
-------------------------------------------------------------------------------
-- Returns the plain remainder, the secret combo remainder, and whether one exists.
local function Remaining(unit)
    local guid = UnitGUID(unit)
    if IsSecret(guid) or guid == nil then return 0, nil, false end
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

local function NewStripeBar(plate, parent)
    local bar = CreateFrame("StatusBar", nil, parent)
    bar:SetReverseFill(true)
    bar:SetStatusBarTexture(STRIPE_TEX)
    bar:SetStatusBarColor(STRIPE_R, STRIPE_G, STRIPE_B, STRIPE_A)
    local fill = bar:GetStatusBarTexture()
    if fill then
        -- Plates flatten render layers: the sublevel puts it above the absorb fill (1).
        fill:SetDrawLayer("ARTWORK", 2)
        if plate._absorbMask then fill:AddMaskTexture(plate._absorbMask) end
    end
    bar:SetFrameLevel(parent:GetFrameLevel())
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    return bar
end

local function Build(plate)
    local health = plate.health
    local clip = CreateFrame("Frame", nil, health)
    clip:SetClipsChildren(true)
    clip:SetFrameLevel(health:GetFrameLevel() + 1)
    clip:Hide()  -- the clip carries visibility; its bars stay shown
    plate._dfClip = clip
    plate._dfBar = NewStripeBar(plate, clip)
    return plate._dfBar
end

-- Re-run when the health fill object changes: a texture swap creates a new one.
local function Layout(plate, health, fill)
    local clip, bar = plate._dfClip, plate._dfBar
    clip:ClearAllPoints()
    clip:SetPoint("TOPLEFT", health, "TOPLEFT", 0, 0)
    clip:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT", 0, 0)
    bar:ClearAllPoints()
    bar:SetPoint("TOPRIGHT", fill, "TOPRIGHT", 0, 0)
    bar:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT", 0, 0)
    plate._dfFill = fill
    plate._dfComboMode = nil
end

-- Call after the plain bar took its value: "stack" rides its fill.
local function PaintCombo(plate, fill, w, h, maxHealth, plain, secret)
    local cb = plate._dfCombo
    if not cb then
        cb = NewStripeBar(plate, plate._dfClip)
        plate._dfCombo = cb
    end
    local mode = plain > 0 and "stack" or "edge"
    if mode == "stack" or plate._dfComboMode ~= mode then
        local to = mode == "stack" and plate._dfBar:GetStatusBarTexture() or fill
        local side = mode == "stack" and "LEFT" or "RIGHT"
        cb:ClearAllPoints()
        cb:SetPoint("TOPRIGHT", to, "TOP" .. side, 0, 0)
        cb:SetPoint("BOTTOMRIGHT", to, "BOTTOM" .. side, 0, 0)
        plate._dfComboMode = mode
    end
    if plate._dfComboW ~= w or plate._dfComboH ~= h then
        cb:SetSize(w, h)
        plate._dfComboW, plate._dfComboH = w, h
    end
    cb:SetMinMaxValues(0, maxHealth)
    cb:SetValue(secret)
    if not plate._dfComboShown then
        cb:Show()
        plate._dfComboShown = true
    end
end

--- Paints plate's forecast; maxHealth may be secret (bar range only). Call
--- after the health bar took its value.
function ns.DF_Paint(plate, maxHealth)
    if not plate._dfShown and next(records) == nil then return end
    local unit = plate.unit
    local plain, secret, hasSecret = 0, nil, false
    if unit then plain, secret, hasSecret = Remaining(unit) end
    if plain <= 0 and not hasSecret then
        if plate._dfShown then
            plate._dfClip:Hide()
            plate._dfShown = nil
        end
        return
    end
    local bar = plate._dfBar or Build(plate)
    -- Shown before anything anchors to a fill (AGENTS.md).
    if not plate._dfShown then
        plate._dfClip:Show()
        plate._dfShown = true
    end
    local health = plate.health
    local fill = health:GetStatusBarTexture()
    if plate._dfFill ~= fill then Layout(plate, health, fill) end
    -- Full health-bar width, so values share the health bar's scale.
    local w, h = health:GetWidth(), health:GetHeight()
    if plate._dfW ~= w or plate._dfH ~= h then
        bar:SetSize(w, h)
        plate._dfW, plate._dfH = w, h
    end
    bar:SetMinMaxValues(0, maxHealth)
    bar:SetValue(plain)
    if hasSecret then
        PaintCombo(plate, fill, w, h, maxHealth, plain, secret)
    elseif plate._dfComboShown then
        plate._dfCombo:Hide()
        plate._dfComboShown = nil
    end
end

local function RepaintGuid(guid)
    for _, plate in pairs(ns.plates) do
        local unit = plate.unit
        if unit then
            local g = UnitGUID(unit)
            if not IsSecret(g) and g == guid then
                ns.DF_Paint(plate, UnitHealthMax(unit))
            end
        end
    end
end

-------------------------------------------------------------------------------
--  Cast tracking
-------------------------------------------------------------------------------
-- Every number in text, in order; thousands separators dropped.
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

local function TargetGUID()
    if not (UnitExists("target") and UnitCanAttack("player", "target")) then return nil end
    local guid = UnitGUID("target")
    if IsSecret(guid) or guid == nil then return nil end
    return guid
end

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
        if ns._dfOn then RepaintGuid(guid) end
    end)
    RepaintGuid(guid)
end

-- A miss adds no aura: keep a cast only when the target's UNIT_AURA adds or
-- updates one within LAND_AFTER (or LAND_BEFORE earlier, as the events can
-- arrive in either order). The lists are secret in combat; their presence is not.
local LAND_BEFORE, LAND_AFTER = 0.3, 0.6
local lastAuraAt, lastAuraGuid = -1, nil
local waiting = {}    -- casts not yet seen landing, oldest first

local function Await(guid, def, rec)
    if lastAuraGuid == guid and GetTime() - lastAuraAt <= LAND_BEFORE then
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

local function OnTargetAura(info)
    if IsSecret(info) or type(info) ~= "table" then return end
    local added, updated = info.addedAuras, info.updatedAuraInstanceIDs
    if not (IsSecret(added) or added ~= nil or IsSecret(updated) or updated ~= nil) then return end
    local guid = TargetGUID()
    if not guid then return end
    lastAuraAt, lastAuraGuid = GetTime(), guid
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

-- Returns { A1 .. A5 }, D; nil unless the point counts read 1..5 in order.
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

-- byLeft for the combo points about to be spent: plain if readable, else secret.
local function ComboByLeft(amounts, ticks)
    local byLeft = {}
    local cp = GetComboPoints and GetComboPoints("player", "target")
    if not IsSecret(cp) and cp ~= nil then
        local amount = amounts[cp]
        if not amount then return nil end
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

-- Combo DoTs read their points here, before the server spends them.
local function OnSent(castGUID, spellID)
    pending = nil
    local def = DefFor(spellID)
    if not (def and def.combo) or IsSecret(castGUID) or castGUID == nil then return end
    local guid = TargetGUID()
    if not guid then return end
    local nums = Description(spellID)
    if not nums then return end
    local amounts, duration = ComboAmounts(nums)
    if not amounts or duration < def.period then return end
    local ticks = floor(duration / def.period + 0.5)
    local byLeft = ComboByLeft(amounts, ticks)
    if not byLeft then return end
    pending = { castGUID = castGUID, guid = guid, def = def,
                rec = { period = def.period, ticks = ticks, byLeft = byLeft } }
end

local function OnSucceeded(castGUID, spellID)
    local def = DefFor(spellID)
    if not def then return end
    if def.combo then
        local pend = pending
        pending = nil
        if not pend or pend.def ~= def or IsSecret(castGUID) or castGUID == nil
           or pend.castGUID ~= castGUID then return end
        pend.rec.t0 = GetTime()
        Await(pend.guid, def, pend.rec)
        return
    end
    local guid = TargetGUID()
    if not guid then return end
    local nums = Description(spellID)
    if not nums then return end
    local total, duration = nums[def.amount], nums[def.duration]
    if not (total and duration and total > 0 and duration >= def.period) then return end
    local ticks = floor(duration / def.period + 0.5)
    Await(guid, def, { t0 = GetTime(), period = def.period, ticks = ticks, perTick = total / ticks })
end

castFrame:SetScript("OnEvent", function(_, event, _, a2, a3, a4)
    if event == "UNIT_AURA" then
        OnTargetAura(a2)             -- unit, updateInfo
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        OnSucceeded(a2, a3)          -- unit, castGUID, spellID
    else
        OnSent(a3, a4)               -- unit, target name, castGUID, spellID
    end
end)

-------------------------------------------------------------------------------
--  Enable / disable
-------------------------------------------------------------------------------
local function BuildNames()
    byName = {}
    local _, classFile = UnitClass("player")
    local defs = DOTS[classFile]
    if not defs then return end
    for i = 1, #defs do
        local def = defs[i]
        local name = C_Spell.GetSpellName(def.base)
        if not IsSecret(name) and name ~= nil and name ~= "" then byName[name] = def end
    end
end

--- Applies the dotForecast setting; ns._dfOn gates the health paint hook.
function ns.DF_Apply()
    local on = EllesmereUI.IS_FOREVER == true and p ~= nil and p.dotForecast == true
    if on then
        if not byName then BuildNames() end
        on = next(byName) ~= nil
    end
    if on == (ns._dfOn == true) then return end
    if on then
        ns._dfOn = true
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
        castFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        castFrame:RegisterUnitEvent("UNIT_AURA", "target")
    else
        ns._dfOn = nil
        castFrame:UnregisterAllEvents()
        pending = nil
        for i = #waiting, 1, -1 do waiting[i] = nil end
        lastAuraGuid = nil
        for guid in pairs(records) do records[guid] = nil end
        for _, plate in pairs(ns.plates) do
            if plate._dfShown then
                plate._dfClip:Hide()
                plate._dfShown = nil
            end
        end
    end
end
