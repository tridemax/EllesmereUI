if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_Nameplates_DotForecast.lua
--
--  DoT Forecast on the nameplates (Extras, default off): stripes the DoT
--  damage EllesmereUI_DotForecast.lua tracks, past the Damage Prediction
--  segment while it shows; Rip's secret part stacks left.
-------------------------------------------------------------------------------
local _, ns = ...
local I = ns._npInternals
-- Exports nothing to I, so it stays out of the I.broken chain.
if not I or I.broken then return end
local DF = EllesmereUI.DotForecast  -- nil off WoW Forever
local PlainGUID = DF and DF.PlainGUID

local UnitHealthMax = UnitHealthMax
local pairs = pairs
local defaults = I.defaults

local p
I.profileSetters[#I.profileSetters + 1] = function(v) p = v end

local STRIPE_TEX = ns.NP_ABSORB_STYLE_TEX.striped
local colorR, colorG, colorB, colorA  -- painted color (ApplyColor)
do
    local c = defaults.dotForecastColor
    colorR, colorG, colorB, colorA = c.r, c.g, c.b, c.a
end

local built = {}      -- [plate] = true once it holds forecast frames

-------------------------------------------------------------------------------
--  Forecast
-------------------------------------------------------------------------------
-- Returns the plain remainder, the secret combo remainder, and whether one exists.
local function Remaining(unit)
    local guid = PlainGUID(unit)
    if not guid then return 0, nil, false end
    return DF.Remaining(guid)
end

-- Full health-bar size, so values share the health bar's scale.
local function NewStripeBar(plate, parent)
    local health = plate.health
    local bar = CreateFrame("StatusBar", nil, parent)
    bar:SetReverseFill(true)
    bar:SetStatusBarTexture(STRIPE_TEX)
    bar:SetStatusBarColor(colorR, colorG, colorB, colorA)
    local fill = bar:GetStatusBarTexture()
    if fill then
        -- Plates flatten render layers: the sublevel puts it above the absorb fill (1).
        fill:SetDrawLayer("ARTWORK", 2)
        if plate._absorbMask then fill:AddMaskTexture(plate._absorbMask) end
    end
    bar:SetFrameLevel(parent:GetFrameLevel())
    bar:SetSize(health:GetWidth(), health:GetHeight())
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    return bar
end

-- Where the stripes start: the Damage Prediction segment's far end while it
-- shows, else the health fill's edge (region, top point, bottom point).
local function Edge(plate)
    if plate._dpShown then return plate._dpBar:GetStatusBarTexture(), "TOPLEFT", "BOTTOMLEFT" end
    return plate._dfFill, "TOPRIGHT", "BOTTOMRIGHT"
end

-- mode "stack" rides the plain bar's fill, "edge" starts where it does.
local function AnchorCombo(plate, mode)
    local cb = plate._dfCombo
    local to, top, bottom
    if mode == "stack" then
        to, top, bottom = plate._dfBar:GetStatusBarTexture(), "TOPLEFT", "BOTTOMLEFT"
    else
        to, top, bottom = Edge(plate)
    end
    cb:ClearAllPoints()
    cb:SetPoint("TOPRIGHT", to, top, 0, 0)
    cb:SetPoint("BOTTOMRIGHT", to, bottom, 0, 0)
    plate._dfComboMode = mode
end

--- Anchors the plain stripes (and an edge-mode combo bar) where they start.
--- ns.DP_Paint re-runs it after each prediction value and visibility change.
function ns.DF_Anchor(plate)
    local bar = plate._dfBar
    local to, top, bottom = Edge(plate)
    bar:ClearAllPoints()
    bar:SetPoint("TOPRIGHT", to, top, 0, 0)
    bar:SetPoint("BOTTOMRIGHT", to, bottom, 0, 0)
    if plate._dfComboMode == "edge" then AnchorCombo(plate, "edge") end
end

--- Sizes plate's forecast bars to its health bar and anchors them to the
--- health fill. ApplyHealthBarTexture runs it after every resize and texture
--- swap (a swap mints a new fill object).
function ns.DF_Fit(plate)
    local health, clip, bar, cb = plate.health, plate._dfClip, plate._dfBar, plate._dfCombo
    local w, h = health:GetWidth(), health:GetHeight()
    bar:SetSize(w, h)
    if cb then cb:SetSize(w, h) end
    local fill = health:GetStatusBarTexture()
    if plate._dfFill == fill then return end
    plate._dfFill = fill
    clip:ClearAllPoints()
    clip:SetPoint("TOPLEFT", health, "TOPLEFT", 0, 0)
    clip:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT", 0, 0)
    ns.DF_Anchor(plate)
end

-- Each new stripe fill joins the rounded body (NP_ApplyRounding).
local function Build(plate)
    local health = plate.health
    local clip = CreateFrame("Frame", nil, health)
    clip:SetClipsChildren(true)
    clip:SetFrameLevel(health:GetFrameLevel() + 1)
    clip:Hide()  -- the clip carries visibility; its bars stay shown
    plate._dfClip = clip
    plate._dfBar = NewStripeBar(plate, clip)
    built[plate] = true
    if plate._npRounded then ns.NP_ApplyRounding(plate, "health") end
    return plate._dfBar
end

-- Call after the plain bar took its value: "stack" rides its fill.
local function PaintCombo(plate, maxHealth, plain, secret)
    local cb = plate._dfCombo
    if not cb then
        cb = NewStripeBar(plate, plate._dfClip)
        plate._dfCombo = cb
        if plate._npRounded then ns.NP_ApplyRounding(plate, "health") end
    end
    local mode = plain > 0 and "stack" or "edge"
    if mode == "stack" or plate._dfComboMode ~= mode then AnchorCombo(plate, mode) end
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
    if not plate._dfShown and not DF.Any() then return end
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
    if not plate._dfFill then ns.DF_Fit(plate) end
    bar:SetMinMaxValues(0, maxHealth)
    bar:SetValue(plain)
    if hasSecret then
        PaintCombo(plate, maxHealth, plain, secret)
    elseif plate._dfComboShown then
        plate._dfCombo:Hide()
        plate._dfComboShown = nil
    end
end

-- Tracker consumer; guids nil repaints every plate.
local function Repaint(guids)
    for _, plate in pairs(ns.plates) do
        local unit = plate.unit
        if unit then
            local g = guids and PlainGUID(unit)
            if guids == nil or (g and guids[g]) then
                ns.DF_Paint(plate, UnitHealthMax(unit))
            end
        end
    end
end

local function ApplyColor()
    local c, d = (p and p.dotForecastColor) or defaults.dotForecastColor, defaults.dotForecastColor
    local r, g, b, a = c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a
    if r == colorR and g == colorG and b == colorB and a == colorA then return end
    colorR, colorG, colorB, colorA = r, g, b, a
    for plate in pairs(built) do
        plate._dfBar:SetStatusBarColor(r, g, b, a)
        if plate._dfCombo then plate._dfCombo:SetStatusBarColor(r, g, b, a) end
    end
end

-------------------------------------------------------------------------------
--  Enable / disable
-------------------------------------------------------------------------------
--- Applies the dotForecast settings; ns._dfOn gates the health paint hook.
function ns.DF_Apply()
    ApplyColor()
    local on = DF ~= nil and p ~= nil and p.dotForecast == true and DF.Supported()
    if on == (ns._dfOn == true) then return end
    if on then
        ns._dfOn = true
        DF.SetConsumer("nameplates", Repaint)
        Repaint(nil)  -- DoTs already tracked for the Unit Frames
    else
        ns._dfOn = nil
        DF.SetConsumer("nameplates", nil)
        -- Pooled plates too: with the paint off, a reused plate keeps its stripes.
        for plate in pairs(built) do
            if plate._dfShown then
                plate._dfClip:Hide()
                plate._dfShown = nil
            end
        end
    end
end
