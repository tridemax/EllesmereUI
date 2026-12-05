if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_ResourceBars_Totem.lua
--
--  The totem bar.
--  Reads the earlier Resource Bars files through ns and ns._internals.
-------------------------------------------------------------------------------
local _, ns = ...
local I = ns._internals
-- EllesmereUIResourceBars.lua or an earlier Resource Bars file failed to load.
if not I or I.broken then return end
I.broken = true

local UnitClass, InCombatLockdown = UnitClass, InCombatLockdown
local GetTotemInfo, UnitPosition, issecretvalue = GetTotemInfo, UnitPosition, issecretvalue

local ERB, GetRBFont, _totemBorderOverlays = I.ERB, I.GetRBFont, I._totemBorderOverlays
local SetTotemBarFrame = I.SetTotemBarFrame

local totemBarFrame
I.totemBarFrameSetters[#I.totemBarFrameSetters + 1] = function(v) totemBarFrame = v end

local _totemHooked = false
local _totemOrigParent
local _totemOrigStrata
local _totemOrigScale
-- TotemFrame is ours (reparented and dressed) until the next hand-back.
local _totemHeld = false

-- Totem Bar: reparents Blizzard TotemFrame, repositions buttons in a clean
-- row, adds overlay border frames (our own frames, never written to Blizzard).
local function GetTotemSettings()
    return ERB.db and ERB.db.profile and ERB.db.profile.totemBar
end

-- Whether the bar is on for the player's class (enabledClasses nil = off for all).
local function ActiveForClass(tb)
    local ec = tb and tb.enabledClasses
    if not ec then return false end
    local _, classFile = UnitClass("player")
    return (classFile and ec[classFile]) and true or false
end

-- Effective totem-bar grow direction, clamped to the CURRENT orientation. Horizontal:
-- RIGHT (default, left-anchored/grows-right) / LEFT (fixed right edge, grows left) /
-- CENTER (group centred). Vertical: DOWN (default, top-to-bottom) / UP (fixed bottom
-- edge) / CENTER. The clamp is applied on READ and never written back: a direction
-- valid for the OTHER orientation (e.g. LEFT while vertical) is stale, not wrong, and
-- persisting it would overwrite the user's horizontal choice when they flip orientation
-- and back. Reading through one helper keeps the stored value intact and stops layout
-- and unlock mode's menu from disagreeing. Unset (every existing profile) resolves to
-- the orientation default, reproducing the pre-setting layout exactly.
function EllesmereUI.GetTotemGrowDir()
    local tb = GetTotemSettings()
    local vertical = tb and tb.orientation == "VERTICAL"
    local dir = (tb and tb.growDirection or (vertical and "DOWN" or "RIGHT")):upper()
    if vertical then
        if dir ~= "UP" and dir ~= "DOWN" and dir ~= "CENTER" then dir = "DOWN" end
    else
        if dir ~= "LEFT" and dir ~= "RIGHT" and dir ~= "CENTER" then dir = "RIGHT" end
    end
    return dir, vertical
end

-- Cached layout state to avoid redundant work on every Update hook
local _totemLayoutCache = {}
local _totemActiveSet = {}  -- reusable set for O(1) cleanup lookups
-- Blizzard button -> its Corner Radius state (EllesmereUI.RoundAuraCorners'
-- table): kept here, never on Blizzard's pooled button. Made the first time a
-- button rounds.
local _totemRound = setmetatable({}, { __mode = "k" })

-- The icon cooldown's native countdown number is a C-rendered, secret-safe
-- FontString. We restyle that FontString (font/size/color) but never read its
-- value, giving a clean number with no "s" suffix in place of Blizzard's "Xs"
-- Duration text (which is a protected secret value we cannot read or rewrite).
local function GetCooldownNumberFS(cd)
    if not (cd and cd.GetRegions) then return nil end
    for _, region in ipairs({ cd:GetRegions() }) do
        if region.GetObjectType and region:GetObjectType() == "FontString" then
            return region
        end
    end
    return nil
end

-------------------------------------------------------------------------------
--  Out of Range Warning (WoW Forever, totemBar.rangeWarning, off by default)
--  A totem is out of range once you are farther than totemBar.rangeYards from
--  where it landed: at your feet on its drop, or where Totemic Call moved it.
--  A totem already down when the warning turned on has no known spot until then.
--  Where the game gives no position (instances), a totem is out of range while
--  the buff it gives you is missing. The buff is learned from your own aura the
--  first time it lands, so a totem that gives none never warns there.
-------------------------------------------------------------------------------
local RANGE_TICK = 0.25
local RANGE_BUFF_WAIT = 2   -- seconds a new totem's buff gets to land before its absence counts
local RANGE_LEARN = 5       -- seconds after a drop in which an unknown buff is looked for
local TOTEMIC_CALL = 437009  -- relocates your active totems to your location
local rangeFrame = CreateFrame("Frame")  -- inert until the warning is turned on
local rangeOn, rangeDown, rangeTracked, rangeMoving, rangeShowHooked = false, false, false, false, false
local rangeAura = false  -- a totem is judged by its buff; UNIT_AURA is registered
local rangeYards = 30
local rangeTicker
local rangeDrop = {}  -- slot -> { x, y, inst, start, far }, or with no position { at, spell, name, icon, start, far }
local rangeBuff = {}  -- totem spell ID -> spell ID of the buff it gives you
local _rangeWarn = {}  -- button -> our warning frame

local function PlayerPos()
    if not UnitPosition then return nil end
    local y, x, _, inst = UnitPosition("player")
    if issecretvalue(y) or issecretvalue(x) or issecretvalue(inst) or not (x and y) then return nil end
    return x, y, inst
end

local function SetRangeWarn(btn, out)
    local w = _rangeWarn[btn]
    if not w then
        if not out then return end
        w = CreateFrame("Frame", nil, btn)
        w:SetAllPoints(btn.Icon or btn)
        EllesmereUI.PP.CreateBorder(w, 1, 0.1, 0.1, 1, 2, "OVERLAY", 7)
        local pulse = w:CreateAnimationGroup()
        pulse:SetLooping("BOUNCE")
        local fade = pulse:CreateAnimation("Alpha")
        fade:SetFromAlpha(1)
        fade:SetToAlpha(0.2)
        fade:SetDuration(0.45)
        w._pulse = pulse
        w:Hide()
        _rangeWarn[btn] = w
    end
    if w._out == out then return end
    w._out = out
    local tex = btn.Icon and btn.Icon.Texture
    if out then
        w:SetFrameLevel(btn:GetFrameLevel() + 5)
        w:Show()
        w._pulse:Play()
        if tex then
            -- The icon's own look comes back when the warning clears.
            local desat, r, g, b = tex:IsDesaturated(), tex:GetVertexColor()
            if issecretvalue(desat) or issecretvalue(r) or issecretvalue(g) or issecretvalue(b) then
                desat, r, g, b = false, 1, 1, 1
            end
            w._desat, w._r, w._g, w._b = desat, r, g, b
            tex:SetDesaturated(true)
            tex:SetVertexColor(1, 0.3, 0.3)
        end
    else
        w._pulse:Stop()
        w:Hide()
        if tex and w._r then
            tex:SetDesaturated(w._desat)
            tex:SetVertexColor(w._r, w._g, w._b)
        end
    end
end

local function RangeStopPoll()
    if rangeTicker then rangeTicker:Cancel(); rangeTicker = nil end
end

-- Your own untimed aura that shares the totem's icon, or whose name the totem's
-- name starts with ("Stoneskin" for "Stoneskin Totem IV"), is the totem's buff.
local function LearnBuff(d)
    local icon, name = d.icon, d.name
    for i = 1, 40 do
        local ok, a = pcall(C_UnitAuras.GetAuraDataByIndex, "player", i, "HELPFUL")
        if not ok or not a then return nil end
        local id, src, dur, aIcon, aName = a.spellId, a.sourceUnit, a.duration, a.icon, a.name
        if not (issecretvalue(id) or issecretvalue(src) or issecretvalue(dur)
                or issecretvalue(aIcon) or issecretvalue(aName))
           and id and src == "player" and dur == 0
           and ((icon and aIcon == icon)
                or (name and type(aName) == "string" and aName ~= "" and name:find(aName, 1, true) == 1)) then
            rangeBuff[d.spell] = id
            return id
        end
    end
    return nil
end

-- Dead, or aura data withheld (restricted content): a missing buff proves nothing.
local function BuffUnreadable()
    local dead = UnitIsDeadOrGhost("player")
    if issecretvalue(dead) or dead then return true end
    local AK = EllesmereUI.AuraKit
    return AK and AK.AurasRestricted and AK.AurasRestricted() or false
end

local function RangeMeasure()
    if not ((rangeTracked or rangeAura) and totemBarFrame and totemBarFrame:IsVisible()) then return end
    local buttons = _totemLayoutCache.buttons
    if not buttons then return end
    local x, y, inst = PlayerPos()
    local r2 = rangeYards * rangeYards
    local unreadable  -- asked once, and only when a buff is checked
    for i = 1, #buttons do
        local btn = buttons[i]
        local slot = btn.slot
        local d = not issecretvalue(slot) and rangeDrop[slot]
        if d and d.x then
            local far = false
            if x and inst == d.inst then
                local dx, dy = x - d.x, y - d.y
                far = dx * dx + dy * dy > r2
            end
            d.far = far
            SetRangeWarn(btn, far)
        elseif d and d.spell then
            local age = GetTime() - d.at
            local buff = rangeBuff[d.spell]
            if not buff and age < RANGE_LEARN then buff = LearnBuff(d) end
            local far = false
            if buff and age >= RANGE_BUFF_WAIT then
                if unreadable == nil then unreadable = BuffUnreadable() end
                if not unreadable then
                    -- Presence alone is read: the aura's fields can be secret.
                    local ok, aura = pcall(C_UnitAuras.GetPlayerAuraBySpellID, buff)
                    far = ok and aura == nil
                end
            end
            d.far = far
            SetRangeWarn(btn, far)
        end
    end
end

local function RangeTick()
    if rangeMoving and rangeTracked and totemBarFrame and totemBarFrame:IsVisible() then
        RangeMeasure()
    else
        RangeStopPoll()
    end
end

-- Events follow need: Totemic Call while a totem is down, movement while one
-- has a known spot, your auras while one is judged by its buff, and the poll
-- only while you move with the bar visible.
local function RangeWatch()
    local buttons = _totemLayoutCache.buttons
    local down, tracked, aura = false, false, false
    if rangeOn and buttons then
        for i = 1, #buttons do
            down = true
            local slot = buttons[i].slot
            local d = not issecretvalue(slot) and rangeDrop[slot]
            if d and d.x then tracked = true elseif d and d.spell then aura = true end
        end
    end
    if aura ~= rangeAura then
        rangeAura = aura
        if aura then
            rangeFrame:RegisterUnitEvent("UNIT_AURA", "player")
        else
            rangeFrame:UnregisterEvent("UNIT_AURA")
        end
    end
    if down ~= rangeDown then
        rangeDown = down
        if down then
            rangeFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        else
            rangeFrame:UnregisterEvent("UNIT_SPELLCAST_SUCCEEDED")
        end
    end
    if tracked ~= rangeTracked then
        rangeTracked = tracked
        if tracked then
            rangeFrame:RegisterEvent("PLAYER_STARTED_MOVING")
            rangeFrame:RegisterEvent("PLAYER_STOPPED_MOVING")
            local moving = IsPlayerMoving and IsPlayerMoving()
            rangeMoving = not issecretvalue(moving) and moving == true
        else
            rangeFrame:UnregisterEvent("PLAYER_STARTED_MOVING")
            rangeFrame:UnregisterEvent("PLAYER_STOPPED_MOVING")
            rangeMoving = false
        end
    end
    if rangeMoving and rangeTracked and totemBarFrame and totemBarFrame:IsVisible() then
        if not rangeTicker then rangeTicker = C_Timer.NewTicker(RANGE_TICK, RangeTick) end
    else
        RangeStopPoll()
    end
end

-- Pooled buttons change slots between updates, so every shown one is set.
local function ApplyRange()
    local buttons = _totemLayoutCache.buttons
    if not buttons then return end
    for i = 1, #buttons do
        local btn = buttons[i]
        local slot = btn.slot
        local d = rangeOn and not issecretvalue(slot) and rangeDrop[slot]
        SetRangeWarn(btn, d and d.far or false)
    end
    RangeWatch()
end

local function SetSpot(slot, start)
    local d = rangeDrop[slot]
    if not d then d = {}; rangeDrop[slot] = d end
    d.x, d.y, d.inst = PlayerPos()
    d.start, d.far = start, false
    d.at, d.spell, d.name, d.icon = nil, nil, nil, nil
    if d.x then return end
    -- No position here: the totem is judged by the buff it gives you.
    local _, name, _, _, icon, _, spell = GetTotemInfo(slot)
    d.at = GetTime()
    if issecretvalue(spell) or type(spell) ~= "number" then return end
    d.spell = spell
    d.name = not issecretvalue(name) and type(name) == "string" and name or nil
    d.icon = not issecretvalue(icon) and icon or nil
    C_Timer.After(RANGE_BUFF_WAIT + 0.05, RangeMeasure)
end

-- A slot that emptied forgets its spot; the same totem (same start) keeps it.
-- Unreadable totem data counts as a new drop.
local function RangeOnTotem(slot)
    if issecretvalue(slot) or type(slot) ~= "number" then return end
    local have, _, start = GetTotemInfo(slot)
    if issecretvalue(have) or issecretvalue(start) then have, start = true, nil end
    local d = rangeDrop[slot]
    if not have then
        if d then d.x, d.at, d.spell, d.start, d.far = nil, nil, nil, nil, false end
    elseif not (d and (d.x or d.at) and start and d.start == start) then
        SetSpot(slot, start)
    end
    ApplyRange()
end

local function RangeOnTotemicCall()
    local buttons = _totemLayoutCache.buttons
    if not buttons then return end
    for i = 1, #buttons do
        local slot = buttons[i].slot
        if not issecretvalue(slot) and type(slot) == "number" then
            local _, _, start = GetTotemInfo(slot)
            SetSpot(slot, not issecretvalue(start) and start or nil)
        end
    end
    ApplyRange()
end

rangeFrame:SetScript("OnEvent", function(_, event, arg1, _, spellID)
    if event == "PLAYER_TOTEM_UPDATE" then
        RangeOnTotem(arg1)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if not issecretvalue(spellID) and spellID == TOTEMIC_CALL then RangeOnTotemicCall() end
    elseif event == "UNIT_AURA" then
        RangeMeasure()
    elseif event == "PLAYER_STARTED_MOVING" then
        rangeMoving = true
        RangeMeasure()
        RangeWatch()
    elseif event == "PLAYER_STOPPED_MOVING" then
        rangeMoving = false
        RangeStopPoll()
        RangeMeasure()
    end
end)

local function RangeSetEnabled(on)
    if on == rangeOn then return end
    rangeOn = on
    if on then
        rangeFrame:RegisterEvent("PLAYER_TOTEM_UPDATE")
        if totemBarFrame and not rangeShowHooked then
            rangeShowHooked = true
            totemBarFrame:HookScript("OnShow", function()
                if rangeOn then RangeWatch(); RangeMeasure() end
            end)
        end
        RangeWatch()
    else
        rangeFrame:UnregisterAllEvents()
        RangeStopPoll()
        rangeDown, rangeTracked, rangeMoving, rangeAura = false, false, false, false
        wipe(rangeDrop)
        wipe(rangeBuff)
        for btn in pairs(_rangeWarn) do SetRangeWarn(btn, false) end
    end
end

local function LayoutTotemBar()
    if not totemBarFrame or not TotemFrame then return end
    local tb = GetTotemSettings()
    -- Off for this class: the Update hooks leave TotemFrame alone.
    if not ActiveForClass(tb) then return end
    _totemHeld = true

    local spacing = tb.spacing or 2
    local PP = EllesmereUI and EllesmereUI.PP
    if PP and PP.Snap then spacing = PP.Snap(spacing) end
    local iconSize = tb.iconSize or 30
    local vertical = (tb.orientation == "VERTICAL")

    -- Use SetScale on TotemFrame rather than SetSize on individual buttons.
    -- Buttons keep their native template size; scale controls visual size.
    local nativeSize = 37
    local iconScale = iconSize / nativeSize

    -- Reparent and position TotemFrame every call (Blizzard's Update can reset these)
    TotemFrame:SetParent(totemBarFrame)
    TotemFrame:SetFrameStrata(tb.frameStrata or "MEDIUM")
    -- Effective grow direction, resolved through the shared helper below so the
    -- layout and unlock mode's menu can never disagree about it.
    local _growDir = EllesmereUI.GetTotemGrowDir()
    TotemFrame:ClearAllPoints()
    if vertical then
        TotemFrame:SetPoint(_growDir == "UP" and "BOTTOM" or "TOP", totemBarFrame,
            _growDir == "UP" and "BOTTOM" or "TOP", 0, 0)   -- DOWN/CENTER anchored TOP (CENTER re-anchored below)
    else
        TotemFrame:SetPoint(_growDir == "LEFT" and "RIGHT" or "LEFT", totemBarFrame,
            _growDir == "LEFT" and "RIGHT" or "LEFT", 0, 0)  -- RIGHT/CENTER anchored LEFT (CENTER re-anchored below)
    end
    TotemFrame:Show()

    -- Only re-apply scale when setting changed
    local cache = _totemLayoutCache
    if cache.iconScale ~= iconScale then
        TotemFrame:SetScale(iconScale)
        cache.iconScale = iconScale
    end

    -- Collect active totem buttons (reuse table)
    local buttons = cache.buttons
    if not buttons then buttons = {}; cache.buttons = buttons end
    local count = 0
    for _, child in ipairs({ TotemFrame:GetChildren() }) do
        if child:IsShown() and child.Icon and child:GetObjectType() == "Button" then
            count = count + 1
            buttons[count] = child
        end
    end
    -- Trim stale entries
    for i = count + 1, #buttons do buttons[i] = nil end

    -- CENTER grow: re-anchor TotemFrame so the icon group is centred. `total` is
    -- the group's VISUAL extent (iconSize/spacing are screen units), but SetPoint
    -- offsets land in TotemFrame's own scale space (SetScale(iconScale)), so the
    -- offset must be divided by that scale, like `spacing / iconScale` below.
    -- Without it the group sits at iconScale of the intended shift, off-centre by
    -- an error that grows with every extra totem.
    if _growDir == "CENTER" and count > 0 then
        local total = count * iconSize + math.max(0, count - 1) * spacing
        local half = (iconScale > 0) and (total / (2 * iconScale)) or (total / 2)
        TotemFrame:ClearAllPoints()
        if vertical then
            TotemFrame:SetPoint("TOP", totemBarFrame, "CENTER", 0, half)
        else
            TotemFrame:SetPoint("LEFT", totemBarFrame, "CENTER", -half, 0)
        end
    end

    local scaledSpacing = spacing / iconScale
    local zoom = 0.055
    local timerSize = tb.timerSize or 11
    local scaledTimerSize = math.max(6, math.floor(timerSize / iconScale + 0.5))
    local fontPath = GetRBFont()
    local outlineMode = ns.TotemTimerOutline(tb.timerOutline)

    wipe(_totemActiveSet)
    for i, btn in ipairs(buttons) do
        _totemActiveSet[btn] = true

        btn:ClearAllPoints()
        if i == 1 then
            if vertical then
                local a = (_growDir == "UP") and "BOTTOM" or "TOP"
                btn:SetPoint(a, TotemFrame, a, 0, 0)
            else
                local a = (_growDir == "LEFT") and "RIGHT" or "LEFT"
                btn:SetPoint(a, TotemFrame, a, 0, 0)
            end
        elseif vertical then
            if _growDir == "UP" then
                btn:SetPoint("BOTTOM", buttons[i - 1], "TOP", 0, scaledSpacing)
            else
                btn:SetPoint("TOP", buttons[i - 1], "BOTTOM", 0, -scaledSpacing)
            end
        elseif _growDir == "LEFT" then
            btn:SetPoint("RIGHT", buttons[i - 1], "LEFT", -scaledSpacing, 0)
        else
            btn:SetPoint("LEFT", buttons[i - 1], "RIGHT", scaledSpacing, 0)
        end

        -- Hide Blizzard's circular border
        if btn.Border then btn.Border:Hide() end

        -- Make Icon frame fill the entire button
        if btn.Icon then
            btn.Icon:ClearAllPoints()
            btn.Icon:SetAllPoints(btn)
        end

        -- Square the icon: remove circular mask
        if btn.Icon and btn.Icon.Texture and btn.Icon.TextureMask then
            btn.Icon.Texture:RemoveMaskTexture(btn.Icon.TextureMask)
            btn.Icon.TextureMask:Hide()
        end
        -- Square the cooldown swipe to match the squared icon: drop the
        -- circular mask, reset to the default (square) swipe texture, and use
        -- a non-circular edge so the radial sweep fills the corners. Removing
        -- the mask alone is not enough; the swipe texture must be reset too or
        -- it stays cropped to the old circular shape.
        if btn.Icon and btn.Icon.Cooldown then
            local cd = btn.Icon.Cooldown
            if btn.Icon.TextureMask then
                pcall(cd.RemoveMaskTexture, cd, btn.Icon.TextureMask)
            end
            -- A rounded button keeps the rounded swipe its Corner Radius set (below).
            local rd = _totemRound[btn]
            if not (rd and rd.auraRound and rd.auraRound.on) and cd.SetSwipeTexture then pcall(cd.SetSwipeTexture, cd, "") end
            if cd.SetUseCircularEdge then pcall(cd.SetUseCircularEdge, cd, false) end
            -- Resetting the swipe texture above drops whatever darkness the old
            -- circular swipe had, so pin it explicitly for a defined, consistent
            -- look (matches the standard cooldown swipe darkness used elsewhere).
            if cd.SetSwipeColor then pcall(cd.SetSwipeColor, cd, 0, 0, 0, 0.8) end
        end

        -- Apply icon zoom crop
        if btn.Icon and btn.Icon.Texture then
            btn.Icon.Texture:SetTexCoord(zoom, 1 - zoom, zoom, 1 - zoom)
        end

        -- Timer: show the icon cooldown's native countdown number instead of
        -- Blizzard's "Xs" Duration string. The number is C-rendered from the
        -- cooldown (secret-safe, no "s" suffix); we restyle only its FontString
        -- region, so nothing reads the protected duration value.
        if btn.Duration then
            btn.Duration:SetTextColor(0, 0, 0, 0)  -- hide the "Xs" text
        end
        local cd = btn.Icon and btn.Icon.Cooldown
        if cd and cd.SetHideCountdownNumbers then
            cd:SetHideCountdownNumbers(not tb.showTimer)
            if tb.showTimer then
                local cdText = GetCooldownNumberFS(cd)
                if cdText then
                    EllesmereUI.ApplyModuleFont(cdText, fontPath, scaledTimerSize, "resourceBars", outlineMode)
                    cdText:SetTextColor(1, 1, 1, 1)
                end
            end
        end

        -- Border overlay (our own frame in the button's scale space)
        local overlay = _totemBorderOverlays[btn]
        if not overlay then
            overlay = CreateFrame("Frame", nil, btn)
            _totemBorderOverlays[btn] = overlay
        end
        -- "Show Behind": +3 in front of the icon, level-1 behind it.
        overlay:SetFrameLevel(tb.borderBehind and math.max(0, btn:GetFrameLevel() - 1) or (btn:GetFrameLevel() + 3))
        overlay:ClearAllPoints()
        overlay:SetAllPoints(btn.Icon or btn)
        overlay:Show()
        local bs = tb.borderSize or 0
        local texKey = tb.borderTexture or "solid"
        EllesmereUI.ApplyBorderStyle(overlay, bs,
            tb.borderR or 0, tb.borderG or 0, tb.borderB or 0, tb.borderA or 1,
            texKey, tb.borderTextureOffset, tb.borderTextureOffsetY,
            tb.borderTextureShiftX, tb.borderTextureShiftY, "resourcebars", bs,
            nil, EllesmereUI.BorderPx(tb.borderSizePx, bs, texKey))

        -- Corner Radius (cornerRadius, unset = square): on the styles bars
        -- round, with a border drawn, the icon, its swipe and the border round
        -- inside our overlay (EllesmereUI.RoundAuraCorners, the mask hosted on
        -- the overlay). The state is ours (_totemRound); RestoreTotemButtons
        -- takes every piece back off. The radius is in the bar's units, the
        -- button runs at iconScale.
        local radius = tb.cornerRadius or 0
        if radius > 0 and not (bs > 0 and EllesmereUI.RoundedStyleOK(texKey)) then radius = 0 end
        local rd = _totemRound[btn]
        if radius > 0 and not rd then
            rd = {}
            _totemRound[btn] = rd
        end
        local icon = btn.Icon
        if rd and icon and icon.Texture and (radius > 0 or (rd.auraRound and rd.auraRound.on)) then
            local bw, bh = btn:GetSize()
            EllesmereUI.RoundAuraCorners(overlay, rd, icon.Texture, icon.Cooldown, overlay,
                radius / iconScale, bw, bh, texKey)
        end
    end

    -- Hide overlays for buttons no longer active (O(n) via set lookup)
    for btn, overlay in pairs(_totemBorderOverlays) do
        if not _totemActiveSet[btn] then overlay:Hide() end
    end
    if rangeOn then ApplyRange() end

    local maxButtons = 5
    local maxDim = iconSize * maxButtons + spacing * (maxButtons - 1)
    if vertical then
        totemBarFrame:SetSize(iconSize, maxDim)
    else
        totemBarFrame:SetSize(maxDim, iconSize)
    end
end

-- Expose so unlock-mode's grow-direction menu can re-run the layout after
-- changing totemBar.growDirection (LayoutTotemBar is file-local).
EllesmereUI.LayoutTotemBar = LayoutTotemBar

-- Hands Blizzard's pooled totem buttons back as its template and
-- TotemButtonMixin:OnLoad built them (TotemFrame.xml): nothing of Blizzard's
-- resets what LayoutTotemBar changed, so each change is undone here. Every
-- button LayoutTotemBar dressed is a key of _totemBorderOverlays.
local function RestoreTotemButtons()
    local circle = C_Texture.GetAtlasInfo("CircleMask")
    for btn, overlay in pairs(_totemBorderOverlays) do
        -- Corner Radius first (our mask off the icon, the ring, the rounded
        -- swipe), then the cooldown back on the icon frame as the template
        -- anchors it; the swipe art follows below.
        local rd = _totemRound[btn]
        if rd then
            local ic = btn.Icon
            if rd.auraRound and rd.auraRound.on then
                EllesmereUI.RoundAuraCorners(overlay, rd, ic and ic.Texture, ic and ic.Cooldown, overlay, 0)
            end
            local cd = ic and ic.Cooldown
            if cd then
                cd:ClearAllPoints()
                cd:SetAllPoints(ic)
            end
        end
        overlay:Hide()
        if btn.Border then btn.Border:Show() end
        local icon = btn.Icon
        if icon then
            icon:ClearAllPoints()
            icon:SetPoint("CENTER")
            icon:SetSize(22, 22)
            local tex, mask = icon.Texture, icon.TextureMask
            if tex then
                tex:SetTexCoord(0, 1, 0, 1)
                if mask then
                    pcall(tex.RemoveMaskTexture, tex, mask)
                    tex:AddMaskTexture(mask)
                    mask:Show()
                end
            end
            local cd = icon.Cooldown
            if cd then
                cd:SetHideCountdownNumbers(true)
                cd:SetSwipeColor(0, 0, 0, 0.65)
                if circle then
                    cd:SetSwipeTexture(circle.file or circle.filename)
                    cd:SetTexCoordRange({ x = circle.leftTexCoord, y = circle.topTexCoord },
                        { x = circle.rightTexCoord, y = circle.bottomTexCoord })
                end
            end
        end
        -- The "Xs" text: its font's own color (Blizzard tints it with SetVertexColor).
        local dur = btn.Duration
        local fo = dur and dur:GetFontObject()
        if fo then dur:SetTextColor(fo:GetTextColor()) end
    end
end

local function BuildTotemBar()
    local tb = GetTotemSettings()
    if not tb then return end

    if not ActiveForClass(tb) then
        RangeSetEnabled(false)
        if totemBarFrame then
            EllesmereUI.SetElementVisibility(totemBarFrame, false)
        end
        -- Hand TotemFrame back once (every later apply would pin it again over
        -- Blizzard's own placement); in combat it waits for the next apply.
        if _totemHeld and TotemFrame and _totemOrigParent and not InCombatLockdown() then
            _totemHeld = false
            TotemFrame:SetParent(_totemOrigParent)
            TotemFrame:ClearAllPoints()
            TotemFrame:SetPoint("BOTTOM", UIParent, "BOTTOM", 0, 155)
            if _totemOrigStrata then
                TotemFrame:SetFrameStrata(_totemOrigStrata)
            end
            TotemFrame:SetScale(_totemOrigScale or 1)
            _totemLayoutCache.iconScale = nil
            RestoreTotemButtons()
        end
        return
    end

    if not totemBarFrame then
        SetTotemBarFrame(CreateFrame("Frame", "ERB_TotemBarFrame", UIParent))
        local tb = ERB.db and ERB.db.profile and ERB.db.profile.totemBar
        totemBarFrame:SetFrameStrata(tb and tb.frameStrata or "MEDIUM")
        totemBarFrame:SetFrameLevel(15)
        totemBarFrame:SetSize(120, 30)
        -- Re-register unlock elements so unlock mode picks up the new frame
        if _G._ERB_RegisterUnlock then _G._ERB_RegisterUnlock() end
    end

    -- Save original parent/strata for restore on disable
    if TotemFrame and not _totemOrigParent then
        _totemOrigParent = TotemFrame:GetParent()
        _totemOrigStrata = TotemFrame:GetFrameStrata()
        _totemOrigScale = TotemFrame:GetScale()
    end

    -- Position our container
    if EllesmereUI._TryOverrideAnchor and EllesmereUI._TryOverrideAnchor("ERB_TotemBar", totemBarFrame) then
        -- Override anchor owns position (container already sized above)
    elseif tb.unlockPos and tb.unlockPos.point then
        if not EllesmereUI._unlockActive then
            -- When the unlock anchor system owns this frame's position (totem
            -- anchored to another element), let it own it -- do NOT slam the frame
            -- back to the stored absolute unlockPos (mirrors cast/GCD bar). Without
            -- this guard every ApplyAll fights the anchor, so the unlock mover
            -- snapshots the stale absolute spot and only corrects after a manual
            -- nudge -- most visible right after a profile import, where the
            -- imported absolute pos and anchor resolve to different positions.
            local anchored = EllesmereUI.IsUnlockAnchored("ERB_TotemBar")
            if not (anchored and totemBarFrame:GetLeft()) then
                local PP = EllesmereUI and EllesmereUI.PP
                local px, py = tb.unlockPos.x or 0, tb.unlockPos.y or 0
                if PP and PP.SnapForES then
                    local es = totemBarFrame:GetEffectiveScale()
                    px = PP.SnapForES(px, es)
                    py = PP.SnapForES(py, es)
                end
                totemBarFrame:ClearAllPoints()
                totemBarFrame:SetPoint(tb.unlockPos.point, UIParent,
                    tb.unlockPos.relPoint or tb.unlockPos.point, px, py)
            end
        end
    else
        if not EllesmereUI._unlockActive then
            totemBarFrame:ClearAllPoints()
            -- Default: left-aligned 5px below the player unit frame
            local playerUF = _G["oUF_EllesmerePlayer"]
            if playerUF and playerUF:IsShown() then
                totemBarFrame:SetPoint("TOPLEFT", playerUF, "BOTTOMLEFT", 0, -5)
            else
                totemBarFrame:SetPoint("CENTER", UIParent, "CENTER", 0, -120)
            end
        end
    end

    EllesmereUI.SetElementVisibility(totemBarFrame, true)

    -- Invalidate layout cache so next LayoutTotemBar re-applies scale
    _totemLayoutCache.iconScale = nil
    _totemLayoutCache.spacing = nil

    -- Hook Blizzard updates (once)
    if not _totemHooked and TotemFrame then
        _totemHooked = true
        -- LayoutTotemBar returns at once while the bar is off for this class.
        local function OnTotemUpdate() LayoutTotemBar() end
        hooksecurefunc(TotemFrame, "Update", OnTotemUpdate)
        TotemFrame:HookScript("OnShow", OnTotemUpdate)
        if TotemButtonMixin then
            hooksecurefunc(TotemButtonMixin, "OnLoad", function()
                C_Timer.After(0, OnTotemUpdate)
            end)
        end
    end

    rangeYards = tonumber(tb.rangeYards) or 30
    RangeSetEnabled(EllesmereUI.IS_FOREVER == true and tb.rangeWarning == true)
    LayoutTotemBar()
end

I.BuildTotemBar = BuildTotemBar
I.broken = false
