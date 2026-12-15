if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_UnitFrames_HotForecast.lua
--
--  HoT Forecast on the player, target, focus, target of target and focus
--  target frames (WoW Forever druids, priests and shamans on English clients;
--  opt-in per unit, s.hotForecast): stripes the healing the player's own HoTs
--  have yet to do (EllesmereUI_HotForecast.lua tracks them) in missing health,
--  past the heal prediction (from the health edge while that is off;
--  UF_AnchorHotBar). The bar shares the prediction segments' parent and masks
--  (UF_SeatHotBar), so the same clip trims overhealing.
--  Cost: off builds nothing and registers nothing.
-------------------------------------------------------------------------------
local _, ns = ...
local HF = EllesmereUI.HotForecast
if not HF then return end

local UnitHealthMax = UnitHealthMax
local UnitKey, IsDead = HF.UnitKey, HF.IsDead
local pairs, next = pairs, next

ns.UF_HOT_UNITS = { player = true, target = true, focus = true, targettarget = true, focustarget = true }

local active = {}  -- [unitKey] = frame with the forecast on

local function BuildBar(ab)
    local bar = CreateFrame("StatusBar", nil, ab._missClip)
    bar:SetStatusBarTexture(HF.STRIPE_TEX)
    local fill = bar:GetStatusBarTexture()
    if fill then
        fill:SetDrawLayer("ARTWORK", 2)
        fill:SetHorizTile(true); fill:SetVertTile(true)
    end
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    bar:Hide()
    ab._hot = bar
    return bar
end

local function HideBar(bar)
    if not (bar and bar._vis) then return end
    bar._vis = nil
    bar:Hide()
end

-- Value, show, then anchor (UF_PaintHealPred re-anchors after its values).
local function Paint(frame, unit)
    local ab = ns.UF_ForecastHost(frame)
    if not (ab and ab._hotOn) then return end
    local bar = ab._hot
    local guid = unit and UnitKey(unit)
    local amount = guid and HF.Remaining(guid) or 0
    if amount > 0 and IsDead(unit) then
        HideBar(bar)
        HF.Drop(guid)
        return
    end
    if amount <= 0 then
        HideBar(bar)
        return
    end
    local hp = ab._hpBar
    bar:SetSize(hp:GetWidth(), hp:GetHeight())
    bar:SetMinMaxValues(0, UnitHealthMax(unit))
    bar:SetValue(amount)
    if not bar._vis then
        bar._vis = true
        bar:Show()
    end
    ns.UF_AnchorHotBar(ab)
end
ns.Engine.SetPainter("hotfc", Paint)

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

--- Style pass + tracker sync for one frame (unitKey = its settings key);
--- runs at spawn and on every settings reload, beside UF_HealPredApply.
function ns.UF_HotApply(frame, unitKey, s)
    local on = ns.UF_HOT_UNITS[unitKey] and s and s.hotForecast == true and HF.Supported()
    local ab
    if on then ab = ns.UF_BuildForecastHost(frame, s) else ab = ns.UF_ForecastHost(frame) end
    if not (ab and ab._missClip) then return end
    if not on then
        if ab._hotOn then
            ab._hotOn = nil
            HideBar(ab._hot)
            active[unitKey] = nil
            ns.Engine.SetChannelOn(frame, "hotfc", false)
            HF.SetConsumer("unitframes", next(active) and Repaint or nil)
        end
        return
    end
    local bar = ab._hot or BuildBar(ab)
    local c, d = s.hotForecastColor or HF.DEFAULT_COLOR, HF.DEFAULT_COLOR
    bar:SetStatusBarColor(c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a)
    ab._hotOn = true
    active[unitKey] = frame
    ns.UF_SeatHotBar(ab)
    ns.UF_AnchorHealPred(ab)
    ns.Engine.SetChannelOn(frame, "hotfc", true)
    HF.SetConsumer("unitframes", Repaint)
    if frame:IsShown() and frame._euiUnit then Paint(frame, frame._euiUnit) end
end
