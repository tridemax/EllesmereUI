if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_UnitFrames_DotForecast.lua
--
--  DoT Forecast on the target, focus, target of target and focus target
--  frames (opt-in, s.dotForecast): stripes the tracked DoT damage back from
--  the health edge; Rip's secret part is a second bar stacked past the first.
--  The bar-bounds mask trims stripes longer than current health, so no math
--  touches secret health.
-------------------------------------------------------------------------------
local _, ns = ...
local DF = EllesmereUI.DotForecast
if not DF then return end

local UnitHealthMax = UnitHealthMax
local PlainGUID, IsDead = DF.PlainGUID, DF.IsDead
local pairs, next, pcall = pairs, next, pcall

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

-- The health fill's leading corners (where the stripes start), then its
-- trailing ones (where a stacked bar starts).
local function Corners(ab)
    if ab._isVert then
        if ab._isReversed then return "BOTTOMLEFT", "BOTTOMRIGHT", "TOPLEFT", "TOPRIGHT" end
        return "TOPLEFT", "TOPRIGHT", "BOTTOMLEFT", "BOTTOMRIGHT"
    end
    if ab._isReversed then return "TOPLEFT", "BOTTOMLEFT", "TOPRIGHT", "BOTTOMRIGHT" end
    return "TOPRIGHT", "BOTTOMRIGHT", "TOPLEFT", "BOTTOMLEFT"
end

-- Past the plain stripes while they show, else at the health edge. Re-run
-- after every plain value.
local function AnchorCombo(ab)
    local bar, cb = ab._dot, ab._dotCombo
    local l1, l2, t1, t2 = Corners(ab)
    cb:ClearAllPoints()
    if bar._vis then
        local base = bar:GetStatusBarTexture()
        cb:SetPoint(l1, base, t1, 0, 0)
        cb:SetPoint(l2, base, t2, 0, 0)
    else
        local base = ab._hpBar:GetStatusBarTexture()
        cb:SetPoint(l1, base, l1, 0, 0)
        cb:SetPoint(l2, base, l2, 0, 0)
    end
end

--- Seats both bars on the health fill's axis and direction, one level above
--- the absorb overlays, under the bar-bounds and Blizzard Style masks.
function ns.UF_SeatDotBars(ab)
    local bar, cb = ab._dot, ab._dotCombo
    local hpTex = bar and ab._hpBar:GetStatusBarTexture()
    if not hpTex then return end
    local edge, shape = ab._absorbMask, ab._hpBar._blizzMask
    local level = ab._curClip:GetFrameLevel() + 1
    for i = 1, 2 do
        local b = i == 1 and bar or cb
        b:SetFrameLevel(level)
        b:SetOrientation(ab._isVert and "VERTICAL" or "HORIZONTAL")
        ns.ApplyFillRotation(b)
        b:SetReverseFill(not ab._isReversed)
        local fill = b:GetStatusBarTexture()
        if fill then
            if edge then
                pcall(fill.RemoveMaskTexture, fill, edge)
                fill:AddMaskTexture(edge)
            end
            if shape then
                pcall(fill.RemoveMaskTexture, fill, shape)
                if ab._hpBar._blizzMaskOn then fill:AddMaskTexture(shape) end
            end
        end
    end
    local l1, l2 = Corners(ab)
    bar:ClearAllPoints()
    bar:SetPoint(l1, hpTex, l1, 0, 0)
    bar:SetPoint(l2, hpTex, l2, 0, 0)
    AnchorCombo(ab)
end

-- Painter for the dotfc channel and the tracker: value, show, then anchor.
local function Paint(frame, unit)
    local ab = ns.UF_ForecastHost(frame)
    if not (ab and ab._dotOn) then return end
    local bar, cb = ab._dot, ab._dotCombo
    if not (bar._vis or cb._vis or DF.Any()) then return end
    local guid = unit and PlainGUID(unit)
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
            local g = guids and PlainGUID(unit)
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
