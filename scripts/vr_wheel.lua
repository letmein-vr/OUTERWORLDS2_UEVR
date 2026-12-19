-- VR weapon wheel at the left hand for The Outer Worlds 2 (2026-12-19, the Stalker 2 VR wheel idea with the game's OWN wheel).
--
-- Hold left Y: the game opens its own wheel (weapons / abilities / throwables). This script
--   * shows that wheel - the game's pixels, layout, icons and counts - as a panel at the left hand, held in place where
--     the hand was when it opened (UEVR backend "UI_Panels": the wheel's rectangle is cut out of the flat UI image and
--     drawn as an OpenXR quad layer, so the colours are exact);
--   * turns left-hand movement into the left stick, which the game's wheel selects with (its highlight, pointer and
--     sounds stay the game's own); the real left stick still works and wins while it is pushed;
--   * on releasing Y equips the highlighted item (an A press, as the game's own confirm) - or closes the wheel without
--     a change if neither the hand nor the stick picked anything (the game opens with an item already highlighted).
--
-- Game facts (MCP 2026-12-19):
--   * wheel = HUD_BP_C.WeaponSelect (WeaponSelect_BP_C : Arkansas.WeaponSelectWidget), part of the HUD and always there:
--     Visibility 1 (Collapsed) while shut, 3 while open. Child Radial (RadialWidget): SelectedSectionIndex (-1 shut).
--   * in VR the wheel stays open after Y is released; left stick selects, A equips, B closes. 0.1x slow-mo while open.
--   * the widget fills the screen; the wheel art (Background / BackgroundShadow) is 920 x 920 slate units centred
--     8 units below the screen centre. Viewport scale 1.333 at 2560 x 1600 -> 1227 px, but a UI_Panels rectangle must
--     fit the backend's 1024 px high atlas: the whole widget gets a render scale (about 0.75) while it is open.
--   * full screen while open: BackgroundBlur_76 and BlackBackground (+ DarkenedBackground) - hidden while open, or they
--     would cross the panel's edge and the backend would leave the wheel on the flat UI.
-- The B button is never injected: buttonswitch.lua (which runs after this) swaps X and B. "Close without a change" is the
-- widget's own OnInputBack.
-- With the Immersive HUD on, the HUD tool draws the HUD through its own copy: the hand panel needs the plain flat HUD, so
-- only the hand selection and release-to-equip apply then.
-- Needs the UEVR backend with UI_Panels (29c49cc4, 2026-12-10+); an older backend ignores it (the wheel stays flat).

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')

local vr = uevr.params.vr

local BTN_Y = 0x8000
local BTN_A = 0x1000
local A_POLLS = 3            -- polls the injected A is held (as the holster d-pad tap)
local A_MAX_S = 0.25
local CONFIRM_TIMEOUT_S = 0.5 -- still open this long after the A press -> close it (A on a gap between the groups)
local BACK_RETRY_S = 0.5

local ART_SIZE = 920         -- slate units, the wheel's background art
local ART_OFFSET_Y = 8       -- slate units below the screen centre
local ATLAS_MAX_PX = 1000    -- backend atlas is 1024 px high; keep a little room
local HIDE_IN_WHEEL = { "BackgroundBlur_76", "BlackBackground", "DarkenedBackground" }
local KEEP_TOP_LEVEL = { HUD_BP_C = true }
local LOG_FILE = "vr_wheel_log.txt"
local LOG_LINES = 300

local layout = {
    { widgetType = "checkbox", id = "vw_enabled", label = "VR weapon wheel at the left hand (hold Y, move the hand to pick, release Y to equip)", initialValue = false },
    { widgetType = "checkbox", id = "vw_release_confirm", label = "Releasing Y equips the highlighted item (off = the game's A to equip / B to close)", initialValue = true },
    { widgetType = "slider_float", id = "vw_size", label = "Wheel size (cm)", initialValue = 34.687, range = {10.0, 70.0}, speed = 0.5 },
    { widgetType = "slider_float", id = "vw_move", label = "Hand movement to pick an item (cm)", initialValue = 2.0, range = {0.3, 10.0}, speed = 0.05 },
    { widgetType = "slider_float", id = "vw_forward", label = "Wheel position: forward of the hand (cm)", initialValue = 4.0, range = {-30.0, 40.0}, speed = 0.5 },
    { widgetType = "slider_float", id = "vw_right", label = "Wheel position: right of the hand (cm)", initialValue = 0.0, range = {-30.0, 30.0}, speed = 0.5 },
    { widgetType = "slider_float", id = "vw_up", label = "Wheel position: above the hand (cm)", initialValue = 6.0, range = {-30.0, 40.0}, speed = 0.5 },
    { widgetType = "slider_float", id = "vw_margin", label = "Panel area (x the wheel art; larger if the edge glow is cut)", initialValue = 1.06, range = {1.0, 1.3}, speed = 0.005 },
    { widgetType = "checkbox", id = "vw_haptic", label = "Haptic tick when the highlight changes", initialValue = true },
    { widgetType = "checkbox", id = "vw_log", label = "Log to data/" .. LOG_FILE, initialValue = false },
    { widgetType = "text", id = "vw_status", label = "Wheel: -" },
}
_G.OW2_SECTIONS = _G.OW2_SECTIONS or {}
table.insert(_G.OW2_SECTIONS, { order = 2.75, label = "VR Weapon Wheel", layout = layout })

-- configui.getValue is nil until the panel exists: nil = the initial value
local function cfgNum(id, default)
    local v = configui.getValue(id)
    return type(v) == "number" and v or default
end
local function cfgBool(id, default)
    local v = configui.getValue(id)
    if v == nil then return default end
    return v == true
end

-- buffered: fs.write rewrites the whole file (~5 ms a call), so it is written at most twice a second from the tick
local logLines = {}
local logDirty = false
local nextLogFlush = 0
local function log(text)
    if not cfgBool("vw_log", false) then return end
    table.insert(logLines, string.format("%.3f %s", os.clock(), text))
    while #logLines > LOG_LINES do table.remove(logLines, 1) end
    logDirty = true
end
local function flushLog(now)
    if not logDirty or now < nextLogFlush then return end
    logDirty, nextLogFlush = false, now + 0.5
    pcall(function() fs.write(LOG_FILE, table.concat(logLines, "\n") .. "\n") end)
end

local function alive(obj)
    if obj == nil then return false end
    local ok, r = pcall(UEVR_UObjectHook.exists, obj)
    return ok and r == true
end

local function haptic(duration, amplitude)
    if not cfgBool("vw_haptic", true) then return end
    pcall(function() vr.trigger_haptic_vibration(0, duration, 1.0, amplitude, vr.get_left_joystick_source()) end)
end

local function setPanels(value)
    pcall(function() vr.set_mod_value("UI_Panels", value) end)
end

-- ---------------------------------------------------------------------------------------------------------------
-- The game's wheel
-- ---------------------------------------------------------------------------------------------------------------
local hudClass = nil
local hudWidget, wheel, radial = nil, nil, nil
local nextFind = 0

-- UObjectHook's per-class registry (a map lookup, no object-array walk)
local function findWheel()
    if alive(wheel) and alive(hudWidget) then return wheel end
    hudWidget, wheel, radial = nil, nil, nil
    local now = os.clock()
    if now < nextFind then return nil end
    nextFind = now + 2
    pcall(function()
        hudClass = hudClass or uevr.api:find_uobject("Class /Script/Arkansas.HUDWidget")
        if hudClass == nil then return end
        for _, w in ipairs(UEVR_UObjectHook.get_objects_by_class(hudClass, false) or {}) do
            local inViewport = false
            pcall(function() inViewport = w:IsInViewport() == true end)
            if inViewport then hudWidget = w break end
        end
        if hudWidget ~= nil then
            wheel = hudWidget.WeaponSelect
            radial = wheel ~= nil and wheel.Radial or nil
        end
    end)
    if wheel ~= nil then log("wheel found") end
    return wheel
end

local function wheelVisible()
    local vis = nil
    pcall(function() vis = wheel:GetVisibility() end)
    if type(vis) ~= "number" then return false end
    return vis ~= 1 and vis ~= 2 -- 1 Collapsed, 2 Hidden
end

local function selectedIndex()
    local i = nil
    pcall(function() i = radial.SelectedSectionIndex end)
    return i
end

-- ---------------------------------------------------------------------------------------------------------------
-- Opacity changes while open (restored on close)
-- ---------------------------------------------------------------------------------------------------------------
local hidden = {} -- [key] = { w = widget, op = opacity before }

local function hideWidget(w, tag)
    if w == nil then return end
    local key = nil
    pcall(function() key = w:get_address() end)
    if key == nil or hidden[key] ~= nil then return end
    local vis, op = nil, nil
    pcall(function() vis = w:GetVisibility() end)
    pcall(function() op = w:GetRenderOpacity() end)
    if vis == 1 or vis == 2 or op == nil or op <= 0.001 then return end
    if pcall(function() w:SetRenderOpacity(0.0) end) then
        hidden[key] = { w = w, op = op }
        log("hid " .. tag)
    end
end

local function widgetName(w)
    local n = "?"
    pcall(function() n = w:get_fname():to_string() end)
    return n
end

local function className(w)
    local n = "?"
    pcall(function() n = w:get_class():get_fname():to_string() end)
    return n
end

-- The wheel's full-screen backgrounds fade in with the game's open animation (opacity 0 at the open tick, log
-- 2026-12-19): hidden only once, they faded in afterwards across the panel's edge and kept the wheel on the flat UI for
-- 0.5 s. So they are found once per wheel and forced hidden on every tick while it is open (see forceBackgrounds).
local backgrounds = nil -- list of widgets, nil = not looked up for this wheel yet
local function findBackgrounds()
    backgrounds = {}
    local wanted, names = {}, {}
    for _, n in ipairs(HIDE_IN_WHEEL) do
        -- a widget the designer ticked "Is Variable" on is a property of the widget; the rest come from AllWidgets
        local direct = nil
        pcall(function() direct = wheel[n] end)
        if direct ~= nil then
            table.insert(backgrounds, direct)
            table.insert(names, n)
        else
            wanted[n] = true
        end
    end
    if next(wanted) ~= nil then
        pcall(function()
            for _, w in ipairs(wheel.WidgetTree.AllWidgets or {}) do
                local n = widgetName(w)
                if wanted[n] then
                    table.insert(backgrounds, w)
                    table.insert(names, n)
                end
            end
        end)
    end
    log("backgrounds: " .. (#names > 0 and table.concat(names, ", ") or "none found"))
end

-- Opacity alone lost (test 2, 2026-12-19): the wheel's IntroOutro animation (1.5 s) sets their opacity every frame
-- AFTER this tick, so they were drawn for the whole intro. Their Visibility is not animated: Hidden (2) while open,
-- the game's value back on close.
local bgVisibility = {} -- [index in backgrounds] = visibility before we hid it, this opening
local function forceBackgrounds()
    if backgrounds == nil then findBackgrounds() end
    for i, w in ipairs(backgrounds) do
        pcall(function()
            local vis = w:GetVisibility()
            if vis ~= 2 then
                if bgVisibility[i] == nil then bgVisibility[i] = vis end
                w:SetVisibility(2)
            end
        end)
    end
end

local function restoreBackgrounds()
    for i, vis in pairs(bgVisibility) do
        local w = backgrounds ~= nil and backgrounds[i] or nil
        if alive(w) then pcall(function() w:SetVisibility(vis) end) end
    end
    bgVisibility = {}
end

-- everything else in the HUD, and every other top-level widget: anything crossing the panel's edge would keep the
-- wheel on the flat UI (backend edge test); the flat wheel covers the screen anyway
local userWidgetClass = nil
local function hideOthers()
    pcall(function()
        local children = hudWidget.HudContents:GetAllChildren()
        for _, c in ipairs(children or {}) do
            if widgetName(c) ~= "WeaponSelect" then hideWidget(c, "HUD " .. widgetName(c)) end
        end
    end)
    if WidgetBlueprintLibrary == nil then return end
    pcall(function()
        userWidgetClass = userWidgetClass or uevrUtils.get_class("Class /Script/UMG.UserWidget")
        local world = uevrUtils.get_world()
        if userWidgetClass == nil or world == nil then return end
        local found = {}
        WidgetBlueprintLibrary:GetAllWidgetsOfClass(world, found, userWidgetClass, true)
        for _, w in ipairs(found) do
            local cn = className(w)
            if not KEEP_TOP_LEVEL[cn] then hideWidget(w, "top-level " .. cn) end
        end
    end)
end

local function restoreHidden()
    for _, e in pairs(hidden) do
        if alive(e.w) then pcall(function() e.w:SetRenderOpacity(e.op) end) end
    end
    hidden = {}
end

-- ---------------------------------------------------------------------------------------------------------------
-- Hand panel + selection frame
-- ---------------------------------------------------------------------------------------------------------------
local isOpen = false
local rect = nil        -- {x, y, w, h} fractions of the UI texture
local renderScale = 1.0
local latchId = 0
local anchor = nil      -- stage space (m): hand position at open + the HMD's horizontal right vector
local moved = false     -- the hand or the stick picked something this opening
local lastDir = nil     -- {x, y} unit direction fed to the left stick (sticky)
local lastIndex = nil
local openedThisHold = false
local aPolls, aUntil = 0, 0
local confirmAt = nil
local backAt = nil
local backTries = 0
local nextHideAt = 0
local nextStatusAt = 0
local vec3, quat = nil, nil

-- UEVR pose in stage space, metres (OpenXR: x right, y up, -z forward)
local function pose(index)
    vec3 = vec3 or Vector3f.new(0, 0, 0)
    quat = quat or Quaternionf.new(0, 0, 0, 0)
    vr.get_pose(index, vec3, quat)
    return vec3.X, vec3.Y, vec3.Z, quat
end

local function takeAnchor()
    anchor = nil
    pcall(function()
        local hx, hy, hz = pose(vr.get_left_controller_index())
        local _, _, _, q = pose(vr.get_hmd_index())
        local x, y, z, w = q.X, q.Y, q.Z, q.W
        -- forward = q * (0, 0, -1), flattened
        local fx, fz = -2 * (x * z + w * y), -(1 - 2 * (x * x + y * y))
        local len = math.sqrt(fx * fx + fz * fz)
        if len < 1e-4 then fx, fz, len = 0, -1, 1 end
        fx, fz = fx / len, fz / len
        anchor = { x = hx, y = hy, z = hz, rx = -fz, rz = fx } -- right = forward x up
    end)
end

-- hand movement since the open, cm: right, up
local function handOffset()
    if anchor == nil then return nil end
    local ok, dx, dy = pcall(function()
        local hx, hy, hz = pose(vr.get_left_controller_index())
        local ddx, ddy, ddz = hx - anchor.x, hy - anchor.y, hz - anchor.z
        return (ddx * anchor.rx + ddz * anchor.rz) * 100, ddy * 100
    end)
    if not ok then return nil end
    return dx, dy
end

local function computeLayout()
    rect, renderScale = nil, 1.0
    pcall(function()
        local world = uevrUtils.get_world()
        local viewport = WidgetLayoutLibrary:GetViewportSize(world)
        local scale = WidgetLayoutLibrary:GetViewportScale(world)
        if viewport == nil or scale == nil or scale <= 0 or viewport.X <= 0 or viewport.Y <= 0 then return end
        local w, h = viewport.X, viewport.Y
        pcall(function()
            local uw, uh = vr.get_ui_width(), vr.get_ui_height()
            if uw ~= nil and uh ~= nil and uw > 0 and uh > 0 then w, h = uw, uh end
        end)
        local pxPerUnit = scale * h / viewport.Y
        local artPx = ART_SIZE * pxPerUnit * cfgNum("vw_margin", 1.06)
        renderScale = math.min(1.0, ATLAS_MAX_PX / artPx, h * 0.98 / artPx)
        local size = artPx * renderScale
        local cx, cy = w * 0.5, h * 0.5 + ART_OFFSET_Y * pxPerUnit * renderScale
        rect = { x = (cx - size * 0.5) / w, y = (cy - size * 0.5) / h, w = size / w, h = size / h }
    end)
end

local function placePanel()
    if rect == nil then return end
    setPanels(string.format("1;%.5f,%.5f,%.5f,%.5f,3,0,%.1f,%.1f,%.1f,0,0,0,%.1f,1,%d",
        rect.x, rect.y, rect.w, rect.h,
        cfgNum("vw_forward", 4.0), cfgNum("vw_right", 0.0), cfgNum("vw_up", 6.0),
        cfgNum("vw_size", 34.687), latchId))
end

local function setWheelScale(s)
    pcall(function() wheel:SetRenderScale(uevrUtils.vector2D(s, s)) end)
end

local function setWheelOpacity(o)
    pcall(function()
        if math.abs(wheel:GetRenderOpacity() - o) > 0.001 then wheel:SetRenderOpacity(o) end
    end)
end

-- The hand panel needs the plain flat HUD: with the Immersive HUD on, the HUD tool draws the HUD through its own copy.
local function panelMode()
    return configui.getValue("ow2_immersive_hud") ~= true
end

-- While shut (panel mode) the game's wheel is kept invisible and already at its panel scale: the game draws it in the
-- frame it opens it, before this tick can see it (the flat wheel flashed up at every open, 2026-12-19). It is made
-- visible one tick after the panel is set, so it is never drawn flat.
local prepared = false
local showOnTick = false

local function prepare()
    if rect == nil then computeLayout() end
    if rect == nil then return end
    if not prepared then
        setWheelScale(renderScale)
        prepared = true
        log(string.format("prepared: render scale %.3f", renderScale))
    end
    setWheelOpacity(0.0)
end

local function unprepare()
    if not prepared then return end
    prepared = false
    if alive(wheel) then
        setWheelScale(1.0)
        setWheelOpacity(1.0)
    end
    log("unprepared")
end

local function onOpen()
    isOpen = true
    moved, lastDir, confirmAt, backAt, backTries = false, nil, nil, nil, 0
    lastIndex = selectedIndex()
    latchId = latchId % 1000000 + 1
    takeAnchor()
    if panelMode() then
        computeLayout() -- fresh: the resolution may have changed
        if rect ~= nil then
            setWheelScale(renderScale)
            prepared = true
            forceBackgrounds()
            hideOthers()
            nextHideAt = os.clock() + 0.5
            placePanel()
            showOnTick = true -- visible from the next tick on, once the backend has the panel
        end
    end
    log(string.format("OPEN index %s, render scale %.3f, rect %s, anchor %s", tostring(lastIndex), renderScale,
        rect and string.format("%.3f,%.3f %.3fx%.3f", rect.x, rect.y, rect.w, rect.h) or "none",
        anchor and "ok" or "none"))
end

local function onClose(why)
    if isOpen then log("CLOSE (" .. why .. ") index " .. tostring(lastIndex) .. (moved and ", picked" or "")) end
    isOpen = false
    showOnTick = false
    setPanels("0")
    restoreHidden()
    restoreBackgrounds()
    anchor, lastDir, confirmAt, backAt = nil, nil, nil, nil
    aPolls = 0
    -- stays prepared (invisible, panel scale) for the next open; the tick undoes it when the panel mode ends
    if alive(wheel) and prepared then setWheelOpacity(0.0) end
end

local function blocked()
    return uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_input_disabled") == true
end

-- ---------------------------------------------------------------------------------------------------------------
-- Input: hand -> left stick, Y release -> equip
-- ---------------------------------------------------------------------------------------------------------------
local yWasDown = false
uevrUtils.registerOnPreInputGetStateCallback(function(retval, user_index, state)
    if user_index ~= 0 or state == nil then return end
    local y = uevrUtils.isButtonPressed(state, BTN_Y)
    if y and not yWasDown then openedThisHold = false end
    if y and isOpen then openedThisHold = true end

    if isOpen and cfgBool("vw_enabled", false) then
        local sx, sy = state.Gamepad.sThumbLX / 32767, state.Gamepad.sThumbLY / 32767
        if sx * sx + sy * sy >= 0.35 * 0.35 then
            moved, lastDir = true, nil -- the real stick picks
        else
            local dx, dy = handOffset()
            if dx ~= nil then
                local dist = math.sqrt(dx * dx + dy * dy)
                if dist >= cfgNum("vw_move", 2.0) then
                    lastDir = { x = dx / dist, y = dy / dist }
                    moved = true
                end
            end
            if lastDir ~= nil then
                state.Gamepad.sThumbLX = math.floor(lastDir.x * 32767 + 0.5)
                state.Gamepad.sThumbLY = math.floor(lastDir.y * 32767 + 0.5)
            end
        end

        if yWasDown and not y and openedThisHold and cfgBool("vw_release_confirm", true) then
            if moved then
                aPolls, aUntil, confirmAt = A_POLLS, os.clock() + A_MAX_S, os.clock()
                log("Y released: A (equip index " .. tostring(lastIndex) .. ")")
            else
                backAt = os.clock()
                log("Y released, nothing picked: close")
            end
        end
    end

    if aPolls > 0 then
        if os.clock() > aUntil or not isOpen then
            aPolls = 0
        else
            state.Gamepad.wButtons = state.Gamepad.wButtons | BTN_A
            aPolls = aPolls - 1
        end
    end
    yWasDown = y
end, 30) -- before the holsters (25) and everything after them

-- ---------------------------------------------------------------------------------------------------------------
-- Tick: open / close, panel, highlight haptics, fallbacks
-- ---------------------------------------------------------------------------------------------------------------
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    local now = os.clock()
    local ok, err = pcall(function()
        if not cfgBool("vw_enabled", false) then
            if isOpen then onClose("disabled") end
            unprepare()
            return
        end
        if findWheel() == nil then
            if isOpen then onClose("wheel gone") end
            prepared, rect, backgrounds = false, nil, nil
            return
        end
        local open = wheelVisible()
        local justOpened = false
        if open and not isOpen then
            onOpen()
            justOpened = true
        elseif not open and isOpen then
            onClose("game")
        end
        if not isOpen then
            if panelMode() then prepare() else unprepare() end
            return
        end
        if not panelMode() then
            -- Immersive HUD switched on while open: flat wheel, hand selection only
            if rect ~= nil then
                setPanels("0")
                restoreHidden()
                restoreBackgrounds()
                rect = nil
            end
            unprepare()
        end

        if rect ~= nil then
            placePanel()
            forceBackgrounds()
            if showOnTick and not justOpened then
                showOnTick = false
                setWheelOpacity(1.0)
            end
            if now >= nextHideAt then
                nextHideAt = now + 0.5
                hideOthers()
            end
        end

        local index = selectedIndex()
        if index ~= lastIndex then
            if lastIndex ~= nil and index ~= nil and index >= 0 then haptic(0.02, 0.35) end
            lastIndex = index
        end

        -- A on a gap between the groups equips nothing and leaves the wheel open
        if confirmAt ~= nil and now - confirmAt > CONFIRM_TIMEOUT_S then
            confirmAt = nil
            backAt = now
            log("still open after A: close")
        end
        if backAt ~= nil and now >= backAt then
            backTries = backTries + 1
            local called = pcall(function() wheel:OnInputBack() end)
            log("OnInputBack " .. (called and "called" or "FAILED") .. " (try " .. backTries .. ")")
            backAt = backTries < 3 and now + BACK_RETRY_S or nil
        end

        if now >= nextStatusAt then
            nextStatusAt = now + 0.2
            local dx, dy = handOffset()
            configui.setLabel("vw_status", string.format("Wheel: open, index %s, hand %s%s", tostring(index),
                dx and string.format("%.1f / %.1f cm", dx, dy) or "-", moved and ", picked" or ""))
        end
    end)
    if not ok then log("tick error: " .. tostring(err)) end
    flushLog(now)
end)

uevrUtils.registerPreLevelChangeCallback(function(level)
    -- the old level's widgets may be gone: forget them without touching them
    isOpen, prepared, showOnTick = false, false, false
    setPanels("0")
    hidden, backgrounds, bgVisibility = {}, nil, {}
    hudWidget, wheel, radial, anchor, rect, lastDir = nil, nil, nil, nil, nil, nil
    aPolls, confirmAt, backAt = 0, nil, nil
    nextFind = 0
end)

uevr.params.sdk.callbacks.on_script_reset(function()
    onClose("script reset")
    unprepare()
    flushLog(math.huge)
end)
