if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_UnitFrames_DamagePrediction.lua
--
--  Damage Prediction on the target, focus, target of target and focus target
--  frames (opt-in, s.damagePrediction): a solid segment back from the health
--  edge for the hit EllesmereUI_DamagePrediction.lua tracks. The DoT Forecast
--  stripes start past it (UF_AnchorDotBars). The bar-bounds mask trims a
--  segment longer than current health, so no math touches secret health.
-------------------------------------------------------------------------------
local _, ns = ...
local DP = EllesmereUI.DamagePrediction
if not DP then return end

local UnitHealthMax = UnitHealthMax
local UnitKey, IsDead = DP.UnitKey, DP.IsDead
local pairs, next = pairs, next

local DMG_UNITS = { target = true, focus = true, targettarget = true, focustarget = true }
local active = {}  -- [unit] = frame with the prediction on

local function NewBar(ab)
    local bar = CreateFrame("StatusBar", nil, ab._curClip)
    bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
    local fill = bar:GetStatusBarTexture()
    if fill then fill:SetDrawLayer("ARTWORK", 2) end
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    bar:Hide()
    return bar
end

-- Re-anchors the DoT stripes, which start past a shown segment.
local function Hide(ab)
    local bar = ab._dmg
    if not (bar and bar._vis) then return end
    bar._vis = nil
    bar:Hide()
    if ab._dot then ns.UF_AnchorDotBars(ab) end
end

--- Seats the bar on the health fill's axis and direction (UF_SeatEdgeBar),
--- its start on the health fill's edge.
function ns.UF_SeatDmgBar(ab)
    local bar = ab._dmg
    local hpTex = bar and ab._hpBar:GetStatusBarTexture()
    if not hpTex then return end
    ns.UF_SeatEdgeBar(ab, bar)
    local l1, l2 = ns.UF_EdgeCorners(ab)
    bar:ClearAllPoints()
    bar:SetPoint(l1, hpTex, l1, 0, 0)
    bar:SetPoint(l2, hpTex, l2, 0, 0)
end

-- Painter for the dmgpred channel and the tracker: value, show, then the
-- DoT Forecast anchors past it.
local function Paint(frame, unit)
    local ab = ns.UF_ForecastHost(frame)
    if not (ab and ab._dmgOn) then return end
    local bar = ab._dmg
    if not (bar._vis or DP.Any()) then return end
    local guid = unit and UnitKey(unit)
    local amount = guid and DP.Incoming(guid) or 0
    if amount > 0 and IsDead(unit) then
        Hide(ab)
        DP.Drop(guid)
        return
    end
    if amount <= 0 then
        Hide(ab)
        return
    end
    local hp = ab._hpBar
    local w, h = hp:GetWidth(), hp:GetHeight()
    if bar._w ~= w or bar._h ~= h then
        bar._w, bar._h = w, h
        bar:SetSize(w, h)
    end
    bar:SetMinMaxValues(0, UnitHealthMax(unit))
    bar:SetValue(amount)
    if not bar._vis then
        bar._vis = true
        bar:Show()
    end
    if ab._dot then ns.UF_AnchorDotBars(ab) end
end
ns.Engine.SetPainter("dmgpred", Paint)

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

--- Settings pass for one frame (unitKey = its settings key). Run before
--- UF_DotApply, whose stripes anchor past this bar.
function ns.UF_DmgApply(frame, unitKey, s)
    local on = DMG_UNITS[unitKey] and s and s.damagePrediction == true and DP.Supported()
    local ab
    if on then ab = ns.UF_BuildForecastHost(frame, s) else ab = ns.UF_ForecastHost(frame) end
    if not (ab and ab._curClip) then return end
    if not on then
        if ab._dmgOn then
            ab._dmgOn = nil
            Hide(ab)
            active[unitKey] = nil
            ns.Engine.SetChannelOn(frame, "dmgpred", false)
            DP.SetConsumer("unitframes", next(active) and Repaint or nil)
        end
        return
    end
    -- Build now: the rounding pass runs after this one.
    if not ab._dmg then ab._dmg = NewBar(ab) end
    local c, d = s.damagePredictionColor or DP.DEFAULT_COLOR, DP.DEFAULT_COLOR
    ab._dmg:SetStatusBarColor(c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a)
    ns.UF_SeatDmgBar(ab)
    ab._dmgOn = true
    active[unitKey] = frame
    ns.Engine.SetChannelOn(frame, "dmgpred", true)
    DP.SetConsumer("unitframes", Repaint)
    if frame:IsShown() and frame._euiUnit then Paint(frame, frame._euiUnit) end
end
