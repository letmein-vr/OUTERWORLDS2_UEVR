-- Blocking with a melee weapon for The Outer Worlds 2 (2026-12-28): hold the weapon level in front of the face, up at the
-- headset, and the game's block is held for as long as the pose is.
--
-- The game's block with a melee weapon is its secondary action, the left trigger (the same one that aims a gun; the arms
-- play AS_P1P_ME*_Block_Start / _Loop / _End). It protects the side the player looks at: ControlRotation follows the HMD
-- in this profile (data/input_parameters.json), so where the weapon points does not matter for it.
--
-- The pose, checked once per tick on the line from the right hand along the weapon:
--   1. the weapon is level, within wb_angle degrees;
--   2. it lies across the view, not pointing away from or at the player;
--   3. its nearest point to the headset is within wb_distance, in front of it and at about face height;
--   4. it is not swinging: a level swing passes through the same pose, but fast. Swinging out of a block ends the block
--      at once, so physical_melee.lua can attack again. While blocking it does not attack (_G.ow2WeaponBlocking).
-- From physical_melee.lua: _G.ow2MeleeWeaponPoints() (the game's melee capsule, nil without a melee weapon in the hand) and
-- _G.ow2MeleeAttackAt (os.clock() of the last attack it fired).

local uevrUtils   = require('libs/uevr_utils')
local controllers = require('libs/controllers')
local configui    = require('libs/configui')

local vr = uevr.params.vr

local MAX_ACROSS_DOT  = 0.75  -- weapon direction vs. where the head faces: 0 = straight across, 1 = pointing away
local MIN_FRONT_DOT   = 0.3   -- the nearest point has to be in front of the head, not beside or behind it
local MAX_HEIGHT      = 25    -- cm above / below the headset
local TOUCHING        = 10    -- cm: closer than this "in front" means nothing
local ENTER_SPEED     = 150   -- cm/s, middle of the weapon relative to the head
local EXIT_SPEED      = 200
local ATTACK_GRACE    = 0.5   -- s after an attack in which the pose does not block (follow-through)
local TRIGGER_PRESSED = 100   -- right trigger: a power attack is wound up by holding it, that is no block
local STALE_SECONDS   = 0.25  -- no pose update for this long (2D screen, headset off): the trigger is let go
-- once blocking the pose may drift by this much more, so the block does not flutter at the edge
local KEEP_DISTANCE, KEEP_ANGLE, KEEP_HEIGHT, KEEP_ACROSS = 10, 12, 8, 0.12

-- the weapon's line (see weaponLine)
local MIN_WEAPON_LENGTH = 30   -- cm
local MIN_SHAFT_LENGTH  = 15   -- cm from the hand to the capsule's middle; shorter says nothing about the direction
local SAME_LINE_DOT     = 0.82 -- cos 35 degrees

-- Section of the merged "Outer Worlds 2 VR" panel (see scripts/zz_ow2_vr_panel.lua)
_G.OW2_SECTIONS = _G.OW2_SECTIONS or {}
table.insert(_G.OW2_SECTIONS, { order = 3.5, label = "Weapon Block", layout = {
            { widgetType = "checkbox",     id = "wb_enabled",  label = "Block by holding the melee weapon level at your face", initialValue = true },
            { widgetType = "slider_float", id = "wb_distance", label = "Block distance (cm from the headset)", initialValue = 40.0, range = {15.0, 80.0} },
            { widgetType = "slider_float", id = "wb_angle",    label = "Block: how far off level is allowed (degrees)", initialValue = 30.0, range = {10.0, 60.0} },
            { widgetType = "slider_float", id = "wb_hold",     label = "Hold the pose this long before blocking (s)", initialValue = 0.05, range = {0.0, 0.5} },
            { widgetType = "checkbox",     id = "wb_log",      label = "Log blocks to log.txt", initialValue = false },
            { widgetType = "text",         id = "wb_status",   label = "Block: -" },
}})

local function cfgNum(id, default)
    local v = configui.getValue(id)
    return type(v) == "number" and v or default
end

local function log(text)
    if configui.getValue("wb_log") == true then uevr.params.functions.log_info("[weapon_block] " .. text) end
end

-- ---------------------------------------------------------------------------------------------
-- Pose
-- ---------------------------------------------------------------------------------------------
local blocking = false

-- Unit direction and length of the weapon from the hand. The capsule's own axis is exact for a baton or knife, but the
-- capsule of a hammer may sit across the shaft; so it only counts when it agrees with the line from the hand to its middle.
local function weaponLine(hand, pts)
    local first, last = pts[1], pts[#pts]
    local ax, ay, az = last.X - first.X, last.Y - first.Y, last.Z - first.Z
    local al = math.sqrt(ax * ax + ay * ay + az * az)
    local sx, sy, sz = (first.X + last.X) / 2 - hand.X, (first.Y + last.Y) / 2 - hand.Y, (first.Z + last.Z) / 2 - hand.Z
    local sl = math.sqrt(sx * sx + sy * sy + sz * sz)
    local length = math.max(sl, MIN_WEAPON_LENGTH)
    if al > 1 then ax, ay, az = ax / al, ay / al, az / al end
    if sl < MIN_SHAFT_LENGTH then
        if al <= 1 then return nil end
        return ax, ay, az, length
    end
    sx, sy, sz = sx / sl, sy / sl, sz / sl
    local dot = ax * sx + ay * sy + az * sz
    if al > 1 and math.abs(dot) >= SAME_LINE_DOT then
        local sign = dot < 0 and -1 or 1
        return ax * sign, ay * sign, az * sign, length
    end
    return sx, sy, sz, length
end

-- the weapon as seen from the head; nil without a melee weapon in the hand or without poses
local function readPose()
    local pts = _G.ow2MeleeWeaponPoints ~= nil and _G.ow2MeleeWeaponPoints() or nil
    if pts == nil or #pts < 2 then return nil end
    local hand, head = controllers.getControllerLocation(1), controllers.getControllerLocation(2)
    local headRot = controllers.getControllerRotation(2)
    if hand == nil or head == nil or headRot == nil then return nil end
    local dx, dy, dz, length = weaponLine(hand, pts)
    if dx == nil then return nil end

    local yaw = math.rad(headRot.Yaw)
    local fx, fy = math.cos(yaw), math.sin(yaw)
    local t = (head.X - hand.X) * dx + (head.Y - hand.Y) * dy + (head.Z - hand.Z) * dz
    t = math.max(0, math.min(length, t))
    local nx, ny, nz = hand.X + dx * t - head.X, hand.Y + dy * t - head.Y, hand.Z + dz * t - head.Z
    local flat = math.sqrt(nx * nx + ny * ny)
    local half = length / 2
    return {
        distance = math.sqrt(nx * nx + ny * ny + nz * nz),
        height = nz,
        angle = math.deg(math.asin(math.min(1, math.abs(dz)))),
        across = math.abs(dx * fx + dy * fy),
        front = flat < TOUCHING and 1 or (nx * fx + ny * fy) / flat,
        -- middle of the weapon relative to the head, for the speed
        X = hand.X + dx * half - head.X, Y = hand.Y + dy * half - head.Y, Z = hand.Z + dz * half - head.Z,
    }
end

local function isInPose(p)
    local keep = blocking and 1 or 0
    return p.distance <= cfgNum("wb_distance", 40.0) + KEEP_DISTANCE * keep
        and math.abs(p.height) <= MAX_HEIGHT + KEEP_HEIGHT * keep
        and p.angle <= cfgNum("wb_angle", 30.0) + KEEP_ANGLE * keep
        and p.across <= MAX_ACROSS_DOT + KEEP_ACROSS * keep
        and p.front >= MIN_FRONT_DOT
end

-- menus, pause, cutscenes and conversations
local function isGameBusy()
    if _G.ow2IsMenuOpen ~= nil and _G.ow2IsMenuOpen() then return true end
    if uevrUtils.isInCutscene() then return true end
    if uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_input_disabled") == true then return true end
    local world = uevrUtils.get_world()
    return world == nil or (Statics ~= nil and Statics:IsGamePaused(world) == true)
end

-- ---------------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------------
local previous, previousTime, speed = nil, nil, nil
local poseSince = nil
local rightTriggerDown = false
local lastTickAt = 0
local nextStatusAt = 0
local watchMontageUntil = nil -- with the log on: did the game start its block?

local function describe(p)
    if p == nil then return "no melee weapon" end
    return string.format("%.0f cm away, %.0f cm above eyes, %.0f deg off level, across %.2f, front %.2f, %.0f cm/s",
        p.distance, p.height, p.angle, p.across, p.front, speed or 0)
end

local function setBlocking(value, p, why)
    if blocking == value then return end
    blocking = value
    _G.ow2WeaponBlocking = value
    watchMontageUntil = value and os.clock() + 0.6 or nil
    if value then
        pcall(function() vr.trigger_haptic_vibration(0, 0.06, 1.0, 0.5, vr.get_right_joystick_source()) end)
    end
    log((value and "BLOCK: " or "end (" .. tostring(why) .. "): ") .. describe(p))
end

local function reset(why)
    setBlocking(false, nil, why)
    previous, previousTime, speed, poseSince = nil, nil, nil, nil
end

local function updateSpeed(p, now)
    if previous ~= nil then
        local dt = now - previousTime
        if dt < 0.0005 then return end
        if dt < 0.1 then
            local dx, dy, dz = p.X - previous.X, p.Y - previous.Y, p.Z - previous.Z
            local v = math.sqrt(dx * dx + dy * dy + dz * dz) / dt
            speed = speed ~= nil and (speed + v) / 2 or v -- one jittery tick is not a swing
        else
            speed = nil
        end
    end
    previous, previousTime = p, now
end

local function watchMontage(now)
    if watchMontageUntil == nil or configui.getValue("wb_log") ~= true then return end
    local name = nil
    pcall(function()
        local montage = uevr.api:get_local_pawn(0).FPVMesh.AnimScriptInstance:GetCurrentActiveMontage()
        if montage ~= nil then name = uevrUtils.getShortName(montage) end
    end)
    if name ~= nil and string.find(name, "Block", 1, true) then
        log("the game blocks: " .. name)
        watchMontageUntil = nil
    elseif now > watchMontageUntil then
        log("no block montage seen, arms montage: " .. tostring(name))
        watchMontageUntil = nil
    end
end

-- why the pose must not block right now, or nil
local function refusal(p, now)
    if now - (_G.ow2MeleeAttackAt or -1) < ATTACK_GRACE then return "attack" end
    if rightTriggerDown then return "right trigger" end
    if speed == nil or not isInPose(p) then return "pose" end
    if speed > (blocking and EXIT_SPEED or ENTER_SPEED) then return "swing" end
    if isGameBusy() then return "menu, pause or cutscene" end -- asked last: only while the pose is held
    return nil
end

local function tick(now)
    if configui.getValue("wb_enabled") == false then reset("off") return end
    if _G.ow2ThrowBusy == true then reset("throwable") return end
    local p = readPose()
    if p == nil then reset("no melee weapon") return end
    updateSpeed(p, now)

    local why = refusal(p, now)
    if why ~= nil then
        poseSince = nil
        setBlocking(false, p, why)
    else
        poseSince = poseSince or now
        if not blocking and now - poseSince >= cfgNum("wb_hold", 0.05) then setBlocking(true, p) end
    end
    watchMontage(now)

    if now >= nextStatusAt then
        nextStatusAt = now + 0.2
        configui.setLabel("wb_status", (blocking and "BLOCKING: " or "Block: ") .. describe(p))
    end
end

-- Once per tick from the post-stereo callback: the controllers and the weapon have real poses only there (two_handed.lua)
local ranThisTick = false
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta) ranThisTick = false end)

local lastError = nil
uevrUtils.registerPostCalculateStereoViewCallback(function()
    if ranThisTick or not vr.is_hmd_active() then return end
    ranThisTick = true
    lastTickAt = os.clock()
    local ok, err = pcall(tick, lastTickAt)
    if ok then return end
    blocking, _G.ow2WeaponBlocking = false, false -- never leave the trigger held
    if err ~= lastError then
        lastError = err
        uevr.params.functions.log_error("[weapon_block] " .. tostring(err))
    end
end)

uevrUtils.registerOnPreInputGetStateCallback(function(retval, user_index, state)
    if user_index ~= 0 or state == nil then return end
    rightTriggerDown = (state.Gamepad.bRightTrigger or 0) > TRIGGER_PRESSED
    if not blocking or rightTriggerDown then return end
    if os.clock() - lastTickAt > STALE_SECONDS then
        reset("no headset pose")
        return
    end
    state.Gamepad.bLeftTrigger = 255
end, 0.4) -- after controls.lua's left grip / trigger swap (1) and two_handed's aim (0.5), before remap (0) and the game

uevrUtils.registerPreLevelChangeCallback(function(level) reset("level change") end)

print("[weapon_block] loaded")
