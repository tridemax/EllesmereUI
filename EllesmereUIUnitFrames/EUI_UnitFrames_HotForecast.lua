if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_UnitFrames_HotForecast.lua
--
--  HoT Forecast on the player, target and focus frames (WoW Forever druids
--  and priests on English clients; opt-in per unit, s.hotForecast): stripes the
--  healing the player's own HoTs have yet to do (EllesmereUI_HotForecast.lua
--  tracks them) in missing health, past the heal prediction (from the health
--  edge while that is off; UF_AnchorHotBar). The bar shares the prediction
--  segments' parent and masks (UF_SeatHotBar), so the same clip trims
--  overhealing.
--  Cost: off builds nothing and registers nothing. On, the tracker repaints a
--  frame at each of its HoT ticks, and the target and focus frames when
--  their unit changes.
-------------------------------------------------------------------------------
local _, ns = ...
local HF = EllesmereUI.HotForecast
if not HF then return end

local UnitHealthMax = UnitHealthMax
local PlainGUID, IsDead = HF.PlainGUID, HF.IsDead
local pairs, next = pairs, next

ns.UF_HOT_UNITS = { player = true, target = true, focus = true }
local CHANGE_EVENTS = { target = "PLAYER_TARGET_CHANGED", focus = "PLAYER_FOCUS_CHANGED" }

local active = {}                       -- [unit] = frame with the forecast on
local eventFrame = CreateFrame("Frame")  -- CHANGE_EVENTS of the frames that have it on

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
    if not bar._vis then return end
    bar._vis = nil
    bar:Hide()
end

-- Value, then show, then the stripes seat past the heal prediction's fill
-- (UF_PaintHealPred re-seats them after each prediction value). A dead
-- unit's HoTs are dropped.
local function Paint(unit)
    local frame = active[unit]
    if not frame then return end
    local ab = frame.HealthPrediction.damageAbsorb
    local bar = ab._hot
    local guid = PlainGUID(unit)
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

-- The tracker's consumer: guids nil repaints both frames.
local function Repaint(guids)
    for unit in pairs(active) do
        if guids == nil then
            Paint(unit)
        else
            local g = PlainGUID(unit)
            if g and guids[g] then Paint(unit) end
        end
    end
end

eventFrame:SetScript("OnEvent", function(_, event)
    Paint(event == "PLAYER_FOCUS_CHANGED" and "focus" or "target")
end)

local function Sync()
    HF.SetConsumer("unitframes", next(active) and Repaint or nil)
    for unit, event in pairs(CHANGE_EVENTS) do
        if active[unit] then
            eventFrame:RegisterEvent(event)
        else
            eventFrame:UnregisterEvent(event)
        end
    end
end

--- Style pass + tracker sync for one frame (unitKey = its settings key);
--- runs at spawn and on every settings reload, beside UF_HealPredApply.
function ns.UF_HotApply(frame, unitKey, s)
    local hpe = frame.HealthPrediction
    local ab = hpe and hpe.damageAbsorb
    if not (ab and ab._missClip) then return end
    local on = ns.UF_HOT_UNITS[unitKey] and s and s.hotForecast == true and HF.Supported()
    if not on then
        if active[unitKey] then
            active[unitKey] = nil
            HideBar(ab._hot)
            Sync()
        end
        return
    end
    local bar = ab._hot or BuildBar(ab)
    local c, d = s.hotForecastColor or HF.DEFAULT_COLOR, HF.DEFAULT_COLOR
    bar:SetStatusBarColor(c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a)
    active[unitKey] = frame
    ns.UF_SeatHotBar(ab)
    ns.UF_AnchorHealPred(ab)
    Sync()
    Paint(unitKey)
end
