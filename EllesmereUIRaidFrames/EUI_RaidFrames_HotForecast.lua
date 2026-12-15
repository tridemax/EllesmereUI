if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_RaidFrames_HotForecast.lua
--
--  HoT Forecast on the raid and party frames (WoW Forever druids, priests and
--  shamans on English clients, default off): stripes the healing the player's
--  own HoTs have yet to do (EllesmereUI_HotForecast.lua tracks them) in
--  missing health, past the heal prediction (from the health edge while that
--  is hidden). The bar (EUI_RaidFrames_Absorb.lua) sits in the heal prediction's
--  clip frame, which trims overhealing, so no math touches the hidden health.
-------------------------------------------------------------------------------
local _, ns = ...
local I = ns._internals
-- Exports nothing to I, so it stays out of the I.broken chain.
if not I or I.broken then return end
local HF = EllesmereUI.HotForecast
if not HF then return end

local IsSecret = issecretvalue or function() return false end
local UnitHealthMax = UnitHealthMax
local PlainGUID, IsDead = HF.PlainGUID, HF.IsDead
local allButtons, GetFFD = I.allButtons, I.GetFFD

local db
I.dbSetters[#I.dbSetters + 1] = function(v) db = v end

local colorR, colorG, colorB, colorA, colorGen = 1, 1, 1, 1, 0

-- Value, then show, then the stripes seat past the heal prediction's fill
-- (UpdateAbsorb re-seats them after each prediction value). A dead unit's
-- HoTs are dropped.
local function PaintButton(btn, guid, unit)
    local ab = GetFFD(btn).absorbBar
    local bar = ab and ab._hot
    if not bar then return end
    local amount = (ns._hfOn and guid and unit) and HF.Remaining(guid) or 0
    if amount > 0 and IsDead(unit) then
        HF.Drop(guid)
        amount = 0
    end
    if amount <= 0 then
        ns._RFHide(bar)
        return
    end
    local w, h = ab._hpW, ab._hpH
    if not w or w == 0 then w, h = ab._hpBar:GetWidth(), ab._hpBar:GetHeight() end
    if bar._szW ~= w or bar._szH ~= h then
        bar._szW, bar._szH = w, h
        bar:SetWidth(w); bar:SetHeight(h)
    end
    if bar._hfColor ~= colorGen then
        bar._hfColor = colorGen
        bar:SetStatusBarColor(colorR, colorG, colorB, colorA)
    end
    local maxHealth = UnitHealthMax(unit)
    bar:SetMinMaxValues(0, maxHealth)
    bar._rMax = not IsSecret(maxHealth) and maxHealth or nil  -- UpdateAbsorb's range stamp
    bar:SetValue(amount)
    ns._RFShow(bar)
    ns.RF_AnchorHotBar(ab)
end

-- Read live: a header can assign a unit before the frame's assignment hook exists.
local function RepaintList(list, guids)
    for i = 1, #list do
        local btn = list[i]
        local unit = btn:IsVisible() and btn:GetAttribute("unit")
        if unit then
            local g = PlainGUID(unit)
            if guids == nil or (g ~= nil and guids[g]) then PaintButton(btn, g, unit) end
        end
    end
end

-- The tracker's consumer: guids nil repaints every shown button.
local function Repaint(guids)
    RepaintList(allButtons, guids)
    local party = ns._partyAllButtons
    if party then RepaintList(party, guids) end
end

local function ForButtons(fn)
    for i = 1, #allButtons do fn(allButtons[i]) end
    local party = ns._partyAllButtons
    if party then
        for i = 1, #party do fn(party[i]) end
    end
end

--- The frames' unit assignment hook (EUI_RaidFrames_Style.lua); unit nil = cleared.
function ns.HF_PaintButton(btn, unit)
    PaintButton(btn, unit and PlainGUID(unit), unit)
end

--- UpdateAbsorb saw unit dead with stripes up: its HoTs end.
function ns.HF_UnitDied(unit)
    local g = PlainGUID(unit)
    if g then HF.Drop(g) end
end

--- The stripe color in use (the saved one, or the default).
function ns.HF_Color() return colorR, colorG, colorB, colorA end

local function ApplyColor()
    local d = HF.DEFAULT_COLOR
    local c = (db and db.profile.hotForecastColor) or d
    local r, g, b, a = c.r or d.r, c.g or d.g, c.b or d.b, c.a or d.a
    if r == colorR and g == colorG and b == colorB and a == colorA then return false end
    colorR, colorG, colorB, colorA = r, g, b, a
    colorGen = colorGen + 1
    return true
end

--- Applies the hotForecast settings; run on every Raid Frames settings write.
--- ns._hfOn gates the bar's build (Absorb) and the assignment hook (Style).
function ns.HF_Apply()
    local recolored = ApplyColor()
    local on = db ~= nil and db.profile.hotForecast == true and HF.Supported()
    if on == (ns._hfOn == true) then
        if on and recolored then Repaint(nil) end
        return
    end
    if on then
        ns._hfOn = true
        -- Buttons styled before now get their bar here, rounded with the body.
        ForButtons(function(btn)
            local d = GetFFD(btn)
            local ab = d.absorbBar
            if ab and not ab._hot then
                ns.RF_BuildHotBar(ab)
                if d.UpdateBorder then d.UpdateBorder() end
            end
        end)
        HF.SetConsumer("raidframes", Repaint)
        -- HoTs the Unit Frames already track show now, not at their next tick.
        Repaint(nil)
    else
        ns._hfOn = nil
        HF.SetConsumer("raidframes", nil)
        ForButtons(function(btn)
            local ab = GetFFD(btn).absorbBar
            local bar = ab and ab._hot
            if bar then ns._RFHide(bar) end
        end)
    end
end
