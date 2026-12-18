if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Nameplates_DamagePrediction.lua
--
--  Damage Prediction on the nameplates (Extras, default off): a solid segment
--  back from the health fill's edge for the hit EllesmereUI_DamagePrediction.lua
--  tracks. The DoT Forecast stripes start past it (ns.DF_Anchor).
-------------------------------------------------------------------------------
local _, ns = ...
local I = ns._npInternals
-- Exports nothing to I, so it stays out of the I.broken chain.
if not I or I.broken then return end
local DP = EllesmereUI.DamagePrediction  -- nil off WoW Forever
local PlainGUID = DP and DP.PlainGUID

local UnitHealthMax = UnitHealthMax
local pairs = pairs
local defaults = I.defaults

local p
I.profileSetters[#I.profileSetters + 1] = function(v) p = v end

local FLAT_TEX = "Interface\\Buttons\\WHITE8X8"
local colorR, colorG, colorB, colorA  -- painted color (ApplyColor)
do
    local c = defaults.damagePredictionColor
    colorR, colorG, colorB, colorA = c.r, c.g, c.b, c.a
end

local built = {}      -- [plate] = true once it holds the prediction frames

--- Sizes the bar to the health bar and anchors it to the health fill. Run it
--- after every resize and texture swap (a swap makes a new fill).
function ns.DP_Fit(plate)
    local health, clip, bar = plate.health, plate._dpClip, plate._dpBar
    bar:SetSize(health:GetWidth(), health:GetHeight())
    local fill = health:GetStatusBarTexture()
    if plate._dpFill == fill then return end
    plate._dpFill = fill
    clip:ClearAllPoints()
    clip:SetPoint("TOPLEFT", health, "TOPLEFT", 0, 0)
    clip:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT", 0, 0)
    bar:ClearAllPoints()
    bar:SetPoint("TOPRIGHT", fill, "TOPRIGHT", 0, 0)
    bar:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT", 0, 0)
end

-- Health-bar sized so values share its scale; the clip to current health
-- carries visibility.
local function Build(plate)
    local health = plate.health
    local clip = CreateFrame("Frame", nil, health)
    clip:SetClipsChildren(true)
    clip:SetFrameLevel(health:GetFrameLevel() + 1)
    clip:Hide()
    local bar = CreateFrame("StatusBar", nil, clip)
    bar:SetReverseFill(true)
    bar:SetStatusBarTexture(FLAT_TEX)
    bar:SetStatusBarColor(colorR, colorG, colorB, colorA)
    bar:SetFrameLevel(clip:GetFrameLevel())
    bar:SetSize(health:GetWidth(), health:GetHeight())
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    local fill = bar:GetStatusBarTexture()
    if fill then
        -- Plates flatten render layers: the sublevel puts it above the absorb fill (1).
        fill:SetDrawLayer("ARTWORK", 2)
        if plate._absorbMask then fill:AddMaskTexture(plate._absorbMask) end
        EllesmereUI.RoundedAttach(plate, fill)
    end
    plate._dpClip, plate._dpBar = clip, bar
    built[plate] = true
    return bar
end

local function Hide(plate)
    plate._dpClip:Hide()
    plate._dpShown = nil
    if plate._dfFill then ns.DF_Anchor(plate) end
end

--- Paints plate's prediction; maxHealth may be secret (bar range only). Call
--- after the health bar took its value, before ns.DF_Paint.
function ns.DP_Paint(plate, maxHealth)
    if not plate._dpShown and not DP.Any() then return end
    local unit = plate.unit
    local guid = unit and PlainGUID(unit)
    local amount = guid and DP.Incoming(guid) or 0
    if amount <= 0 then
        if plate._dpShown then Hide(plate) end
        return
    end
    local bar = plate._dpBar or Build(plate)
    -- Shown and valued before anything anchors to its fill (AGENTS.md).
    if not plate._dpShown then
        plate._dpClip:Show()
        plate._dpShown = true
    end
    if not plate._dpFill then ns.DP_Fit(plate) end
    bar:SetMinMaxValues(0, maxHealth)
    bar:SetValue(amount)
    if plate._dfFill then ns.DF_Anchor(plate) end
end

-- Tracker consumer; guids nil repaints every plate.
local function Repaint(guids)
    for _, plate in pairs(ns.plates) do
        local unit = plate.unit
        if unit then
            local g = guids and PlainGUID(unit)
            if guids == nil or (g and guids[g]) then
                ns.DP_Paint(plate, UnitHealthMax(unit))
            end
        end
    end
end

local function ApplyColor()
    local c, d = (p and p.damagePredictionColor) or defaults.damagePredictionColor, defaults.damagePredictionColor
    local r, g, b, a = c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a
    if r == colorR and g == colorG and b == colorB and a == colorA then return end
    colorR, colorG, colorB, colorA = r, g, b, a
    for plate in pairs(built) do plate._dpBar:SetStatusBarColor(r, g, b, a) end
end

-------------------------------------------------------------------------------
--  Enable / disable
-------------------------------------------------------------------------------
--- Applies the damagePrediction settings; ns._dpOn gates the health paint hook.
function ns.DP_Apply()
    ApplyColor()
    local on = DP ~= nil and p ~= nil and p.damagePrediction == true and DP.Supported()
    if on == (ns._dpOn == true) then return end
    if on then
        ns._dpOn = true
        DP.SetConsumer("nameplates", Repaint)
        Repaint(nil)  -- hits already tracked for the Unit Frames
    else
        ns._dpOn = nil
        DP.SetConsumer("nameplates", nil)
        -- Pooled plates too, or a reused plate keeps its segment.
        for plate in pairs(built) do
            if plate._dpShown then Hide(plate) end
        end
    end
end
