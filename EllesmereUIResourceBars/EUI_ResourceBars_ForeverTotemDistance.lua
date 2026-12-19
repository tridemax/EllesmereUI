if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EUI_ResourceBars_ForeverTotemDistance.lua
--
--  WOW FOREVER ONLY, Shamans: the rest of Red When Out of Range on the Active
--  Totem Bar. EUI_ResourceBars_ForeverTotemRange.lua judges the totems that
--  buff you by that buff, in combat too, and paints every icon; this file
--  judges the others by distance and draws the Pulsing Border.
--
--  Distance: a totem the range file does not watch (Tremor, Cleansing,
--  Searing, ...) is out of range once you are farther than the Totem Range
--  (totemBar.rangeYards, unset = 30) from where it landed: at your feet when
--  it went down, or where Totemic Call moved it. A totem already down when the
--  check starts has no known spot until then. Where the game gives no
--  position (instances) such a totem shows no warning.
--
--  Pulsing Border (totemBar.rangeBorder, unset = on): a pulsing red border
--  inside the icon of a red totem, as wide as the bar's own border plus 2
--  pixels so 2 show inside it. A totem judged in combat by the range file's
--  aura display carries it on that display's proxy, under the engine's
--  button: covered while the buff is on you, like the red icon under it.
--
--  The range file calls in (all hooks are nil elsewhere): TRD_Sync with the
--  settings on every apply, TRD_Far and TRD_Mark from its paint for each
--  shown button, TRD_Decorate when it builds a display. Nothing is registered
--  while it is off; movement is watched only while a totem has a known spot,
--  and polled only while you move.
-------------------------------------------------------------------------------
local _, ns = ...
local EllesmereUI = _G.EllesmereUI
if not (EllesmereUI and EllesmereUI.IS_FOREVER == true) then return end
local _, playerClass = UnitClass("player")
if playerClass ~= "SHAMAN" then return end

local GetTotemInfo, UnitPosition = GetTotemInfo, UnitPosition
local issecretvalue = issecretvalue
local PP = EllesmereUI.PP

local TICK = 0.25            -- seconds between distance reads while you move
local TOTEMIC_CALL = 437009  -- relocates your active totems to your location
local DEFAULT_YARDS = 30
local MAX_SLOTS = 4
local BORDER_R, BORDER_G, BORDER_B = 1, 0.1, 0.1
local BORDER_SHOWN = 2       -- pixels of red inside the bar's own border

local on = false             -- the setting and the bar are both on
local yards = DEFAULT_YARDS
local borderOn = true
local borderPx = BORDER_SHOWN
local repaint                -- the range file's RequestPaint (one paint a frame)
local ev
local moveWatched, moving = false, false
local ticker
local drop = {}              -- slot -> { x, y, inst, start, far }
local marks = {}             -- button -> its border frame
local proxyBorders = {}      -- a display's proxy -> its border frame

-------------------------------------------------------------------------------
--  Distance
-------------------------------------------------------------------------------
local function PlayerPos()
    if not UnitPosition then return nil end
    local y, x, _, inst = UnitPosition("player")
    if issecretvalue(y) or issecretvalue(x) or issecretvalue(inst) or not (x and y) then return nil end
    return x, y, inst
end

-- Every known spot against where you stand; a change repaints.
local function Measure()
    local x, y, inst = PlayerPos()
    local r2 = yards * yards
    local changed = false
    for _, d in pairs(drop) do
        if d.x then
            local far = false
            if x and inst == d.inst then
                local dx, dy = x - d.x, y - d.y
                far = dx * dx + dy * dy > r2
            end
            if far ~= d.far then
                d.far = far
                changed = true
            end
        end
    end
    if changed and repaint then repaint() end
end

local function StopPoll()
    if ticker then ticker:Cancel(); ticker = nil end
end

local function Tick()
    if on and moving then Measure() else StopPoll() end
end

-- Movement is watched while a totem has a known spot, and polled while you move.
local function Watch()
    local tracked = false
    if on then
        for _, d in pairs(drop) do
            if d.x then tracked = true; break end
        end
    end
    if tracked ~= moveWatched then
        moveWatched = tracked
        if tracked then
            ev:RegisterEvent("PLAYER_STARTED_MOVING")
            ev:RegisterEvent("PLAYER_STOPPED_MOVING")
            local m = IsPlayerMoving and IsPlayerMoving()
            moving = not issecretvalue(m) and m == true
        else
            ev:UnregisterEvent("PLAYER_STARTED_MOVING")
            ev:UnregisterEvent("PLAYER_STOPPED_MOVING")
            moving = false
        end
    end
    if moving and moveWatched then
        if not ticker then ticker = C_Timer.NewTicker(TICK, Tick) end
    else
        StopPoll()
    end
end

local function SetSpot(slot, start)
    local d = drop[slot]
    if not d then d = {}; drop[slot] = d end
    d.x, d.y, d.inst = PlayerPos()
    d.start, d.far = start, false
end

-- Whether a totem stands in slot, and its start time. Unreadable (secret in
-- combat) counts as standing with no start: a new drop. A plain duration of 0
-- is empty, as Blizzard's totem button treats it.
local function ReadSlot(slot)
    local have, _, start, dur = GetTotemInfo(slot)
    if issecretvalue(have) or issecretvalue(start) then return true, nil end
    if not have then return false end
    if not issecretvalue(dur) and type(dur) == "number" and dur <= 0 then return false end
    return true, start
end

-- A slot that emptied forgets its spot; the same totem (same start) keeps it.
local function OnTotem(slot)
    if issecretvalue(slot) or type(slot) ~= "number" then return end
    local have, start = ReadSlot(slot)
    local d = drop[slot]
    if not have then
        drop[slot] = nil
    elseif not (d and d.x and start and d.start == start) then
        SetSpot(slot, start)
    end
    Watch()
    if repaint then repaint() end
end

local function OnTotemicCall()
    for slot = 1, MAX_SLOTS do
        local have, start = ReadSlot(slot)
        if have then SetSpot(slot, start) end
    end
    Watch()
    if repaint then repaint() end
end

local function OnEvent(_, event, arg1, _, spellID)
    if event == "PLAYER_TOTEM_UPDATE" then
        OnTotem(arg1)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if not issecretvalue(spellID) and spellID == TOTEMIC_CALL then OnTotemicCall() end
    elseif event == "PLAYER_STARTED_MOVING" then
        moving = true
        Measure()
        Watch()
    elseif event == "PLAYER_STOPPED_MOVING" then
        moving = false
        StopPoll()
        Measure()
    end
end

-------------------------------------------------------------------------------
--  Pulsing Border
-------------------------------------------------------------------------------
-- A border frame over host (a button's icon, or a display's proxy), drawn
-- inside its edges by its own child one level up.
local function MakeBorder(host)
    local w = CreateFrame("Frame", nil, host)
    w:SetAllPoints(host)
    w._edge = PP.CreateBorder(w, BORDER_R, BORDER_G, BORDER_B, 1, borderPx, "OVERLAY", 7)
    w._px = borderPx
    local pulse = w:CreateAnimationGroup()
    pulse:SetLooping("BOUNCE")
    local fade = pulse:CreateAnimation("Alpha")
    fade:SetFromAlpha(1)
    fade:SetToAlpha(0.2)
    fade:SetDuration(0.45)
    w._pulse = pulse
    w:Hide()
    return w
end

local function SetBorderShown(w, shown)
    if w._on == shown then return end
    w._on = shown
    if shown then
        w:Show()
        w._pulse:Play()
    else
        w._pulse:Stop()
        w:Hide()
    end
end

-- At base, its edge one level up: base is the icon's level + 1 on a button
-- and the proxy's own on a display, under the display's container (at least
-- one over the proxy) and the engine's button (at least one over that).
-- Levels do not follow a parent down, so both are set every time.
local function Seat(w, base)
    if w._px ~= borderPx then
        PP.SetBorderSize(w, borderPx)
        w._px = borderPx
    end
    w:SetFrameLevel(base)
    if w._edge then w._edge:SetFrameLevel(base + 1) end
end

-- The pixels the bar's own border (drawn inside the icon, over this one)
-- covers: none while it shows behind the icon.
local function BarBorderPx(tb)
    if not tb or tb.borderBehind then return 0 end
    local bs = tb.borderSize or 0
    if bs <= 0 then return 0 end
    return EllesmereUI.BorderPx(tb.borderSizePx, bs, tb.borderTexture) or bs
end

-------------------------------------------------------------------------------
--  Hooks (EUI_ResourceBars_ForeverTotemRange.lua)
-------------------------------------------------------------------------------
-- Out of range by distance: btn shows a totem the range file does not watch.
function ns.TRD_Far(btn)
    local slot = btn.slot
    if issecretvalue(slot) or type(slot) ~= "number" then return false end
    local d = drop[slot]
    return d ~= nil and d.far == true
end

-- After each button's paint: known = red and judged here or by a readable
-- buff (the border on the button); layered = red under a display (its
-- border is the display's, seated under the engine's button).
function ns.TRD_Mark(btn, known, layered)
    local icon = btn.Icon
    if not icon then return end
    local w = marks[btn]
    if known and borderOn then
        if not w then
            w = MakeBorder(icon)
            marks[btn] = w
        end
        Seat(w, icon:GetFrameLevel() + 1)
        SetBorderShown(w, true)
    elseif w then
        SetBorderShown(w, false)
    end
    if layered then
        for proxy, pw in pairs(proxyBorders) do
            if proxy:GetParent() == icon then Seat(pw, proxy:GetFrameLevel()) end
        end
    end
end

-- A new display's proxy: its border shows whenever the proxy does.
function ns.TRD_Decorate(proxy)
    if proxyBorders[proxy] then return end
    local w = MakeBorder(proxy)
    proxyBorders[proxy] = w
    Seat(w, proxy:GetFrameLevel())
    SetBorderShown(w, on and borderOn)
end

-- Every apply: want = the setting and the bar are both on. requestPaint is the
-- range file's one-paint-a-frame request.
function ns.TRD_Sync(tb, want, requestPaint)
    repaint = requestPaint
    yards = tonumber(tb and tb.rangeYards) or DEFAULT_YARDS
    borderOn = not (tb and tb.rangeBorder == false)
    borderPx = BORDER_SHOWN + BarBorderPx(tb)
    if want ~= on then
        on = want
        if want then
            if not ev then
                ev = CreateFrame("Frame")
                ev:SetScript("OnEvent", OnEvent)
            end
            ev:RegisterEvent("PLAYER_TOTEM_UPDATE")
            ev:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
        else
            if ev then ev:UnregisterAllEvents() end
            moveWatched, moving = false, false
            StopPoll()
            wipe(drop)
            for _, w in pairs(marks) do SetBorderShown(w, false) end
        end
    end
    for proxy, w in pairs(proxyBorders) do
        Seat(w, proxy:GetFrameLevel())
        SetBorderShown(w, on and borderOn)
    end
    Watch()
    if on then
        -- A new Totem Range or border look applies at once.
        Measure()
        if repaint then repaint() end
    end
end
