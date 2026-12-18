if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_UnitFrames_DotForecast.lua
--
--  DoT Forecast on the target, focus, target of target and focus target
--  frames (opt-in, s.dotForecast): stripes the tracked DoT damage back from
--  the health edge, past the Damage Prediction segment while it shows; Rip's
--  secret part is a second bar stacked past the first.
--  The bar-bounds mask trims stripes longer than current health, so no math
--  touches secret health.
-------------------------------------------------------------------------------
local _, ns = ...
local DF = EllesmereUI.DotForecast
if not DF then return end

local UnitHealthMax = UnitHealthMax
local UnitKey, IsDead = DF.UnitKey, DF.IsDead
local pairs, next = pairs, next

local DOT_UNITS = { target = true, focus = true, targettarget = true, focustarget = true }
local active = {}  -- [unit] = frame with the forecast on

local function NewBar(ab)
    local bar = CreateFrame("StatusBar", nil, ab._curClip)
    bar:SetStatusBarTexture(DF.STRIPE_TEX)
    local fill = bar:GetStatusBarTexture()
    if fill then
        fill:SetDrawLayer("ARTWORK", 2)
        fill:SetHorizTile(true); fill:SetVertTile(true)
    end
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    bar:Hide()
    return bar
end

local function ShowBar(bar, w, h, maxHealth, value)
    if bar._w ~= w or bar._h ~= h then
        bar._w, bar._h = w, h
        bar:SetSize(w, h)
    end
    bar:SetMinMaxValues(0, maxHealth)
    bar:SetValue(value)
    if not bar._vis then
        bar._vis = true
        bar:Show()
    end
end

local function HideBar(bar)
    if not (bar and bar._vis) then return end
    bar._vis = nil
    bar:Hide()
end

-- Puts b's start on base: on its trailing corners when past (base is a bar
-- b stacks after), else on its leading ones (base is the health fill).
local function Place(ab, b, base, past)
    local l1, l2, t1, t2 = ns.UF_EdgeCorners(ab)
    b:ClearAllPoints()
    b:SetPoint(l1, base, past and t1 or l1, 0, 0)
    b:SetPoint(l2, base, past and t2 or l2, 0, 0)
end

-- Where the plain stripes start: past the Damage Prediction segment while it
-- shows, else at the health edge.
local function Start(ab)
    local dmg = ab._dmg
    if dmg and dmg._vis then return dmg:GetStatusBarTexture(), true end
    return ab._hpBar:GetStatusBarTexture(), false
end

-- Past the plain stripes while they show, else where they start. Re-run
-- after every plain value.
local function AnchorCombo(ab)
    local bar = ab._dot
    if bar._vis then
        Place(ab, ab._dotCombo, bar:GetStatusBarTexture(), true)
    else
        Place(ab, ab._dotCombo, Start(ab))
    end
end

--- Anchors the plain stripes where they start, and the combo bar with them.
--- The Damage Prediction painter re-runs it after each value it sets.
function ns.UF_AnchorDotBars(ab)
    Place(ab, ab._dot, Start(ab))
    AnchorCombo(ab)
end

--- Seats both bars on the health fill's axis and direction (UF_SeatEdgeBar)
--- and anchors them.
function ns.UF_SeatDotBars(ab)
    local bar = ab._dot
    if not (bar and ab._hpBar:GetStatusBarTexture()) then return end
    ns.UF_SeatEdgeBar(ab, bar)
    ns.UF_SeatEdgeBar(ab, ab._dotCombo)
    ns.UF_AnchorDotBars(ab)
end

-- Painter for the dotfc channel and the tracker: value, show, then anchor.
local function Paint(frame, unit)
    local ab = ns.UF_ForecastHost(frame)
    if not (ab and ab._dotOn) then return end
    local bar, cb = ab._dot, ab._dotCombo
    if not (bar._vis or cb._vis or DF.Any()) then return end
    local guid = unit and UnitKey(unit)
    local plain, secret, hasSecret = 0, nil, false
    if guid then plain, secret, hasSecret = DF.Remaining(guid) end
    if (plain > 0 or hasSecret) and IsDead(unit) then
        HideBar(bar); HideBar(cb)
        DF.Drop(guid)
        return
    end
    if plain <= 0 and not hasSecret then
        HideBar(bar); HideBar(cb)
        return
    end
    local hp = ab._hpBar
    local w, h = hp:GetWidth(), hp:GetHeight()
    local maxHealth = UnitHealthMax(unit)
    if plain > 0 then ShowBar(bar, w, h, maxHealth, plain) else HideBar(bar) end
    if hasSecret then
        ShowBar(cb, w, h, maxHealth, secret)
        AnchorCombo(ab)
    else
        HideBar(cb)
    end
end
ns.Engine.SetPainter("dotfc", Paint)

-- Tracker consumer; guids nil repaints every frame.
local function Repaint(guids)
    for _, frame in pairs(active) do
        local unit = frame._euiUnit
        if unit and frame:IsShown() then
            local g = guids and UnitKey(unit)
            if guids == nil or (g and guids[g]) then Paint(frame, unit) end
        end
    end
end

--- Settings pass for one frame (unitKey = its settings key), beside UF_HotApply.
function ns.UF_DotApply(frame, unitKey, s)
    local on = DOT_UNITS[unitKey] and s and s.dotForecast == true and DF.Supported()
    local ab
    if on then ab = ns.UF_BuildForecastHost(frame, s) else ab = ns.UF_ForecastHost(frame) end
    if not (ab and ab._curClip) then return end
    if not on then
        if ab._dotOn then
            ab._dotOn = nil
            HideBar(ab._dot); HideBar(ab._dotCombo)
            active[unitKey] = nil
            ns.Engine.SetChannelOn(frame, "dotfc", false)
            DF.SetConsumer("unitframes", next(active) and Repaint or nil)
        end
        return
    end
    -- Build both now: the rounding pass runs after this one.
    if not ab._dot then
        ab._dot = NewBar(ab)
        ab._dotCombo = NewBar(ab)
    end
    local c, d = s.dotForecastColor or DF.DEFAULT_COLOR, DF.DEFAULT_COLOR
    local r, g, b, a = c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a
    ab._dot:SetStatusBarColor(r, g, b, a)
    ab._dotCombo:SetStatusBarColor(r, g, b, a)
    ns.UF_SeatDotBars(ab)
    ab._dotOn = true
    active[unitKey] = frame
    ns.Engine.SetChannelOn(frame, "dotfc", true)
    DF.SetConsumer("unitframes", Repaint)
    if frame:IsShown() and frame._euiUnit then Paint(frame, frame._euiUnit) end
end
