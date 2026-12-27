-- Physical throwables for The Outer Worlds 2 (2026-12-27), port of the Avowed profile's avowed/physical_throw.lua:
-- hold right grip = the throwable is in the VR right hand, in the game's own hand pose; swing and release = it flies
-- from the hand along the swing. A release without a swing keeps the game's aimed throw, and B still cancels. Works for
-- every throwable (grenades and mines), in Hands and IK Arms mode.
--
-- Game facts (recorded live 2026-12-27):
--   * RB held: the throw anim instance on Pawn.FPVMesh (P1PThrowableAnimInstance) gets bThrowLoopAnimationRequested, and
--     ~0.3 s later bThrowStateMachineInProgress; then a prop component (Prop.PropInfo: static or skeletal mesh) appears on
--     FPVMesh at r_weapon_NSK, a bone right below r_hand_JNT. The gun stays the current weapon.
--   * Release: the throw animation launches the projectile 0.28 s (mine) to 0.5 s (grenades) later and the prop goes away.
--     The projectile is one of a pool of Arkansas.Projectile actors: hidden (at z = -4.4e12 before its first use, later
--     where it last hit something), for about one frame attached to FPVMesh, then flying.
--   * In its first frame the prop is in its right place at that bone. In the next one the skeletal props (plasma, frost,
--     biomass) get a relative location 30-50 cm off it, so the place of the first frame is written again every frame.
--   * B: bThrowCancelRequested, the prop goes away 0.4-0.5 s later, nothing is launched.
--
-- Hand pose: the game keeps animating its hidden first-person arms while the throwable is held, so the parent-space
-- transforms of every bone below r_hand_JNT are copied onto the VR hand. r_weapon_NSK is one of them, so the prop, once on
-- the VR hand's r_weapon_NSK, gets the game's place in the palm too. The bones get their previous transforms back after.
--
-- Launch delay: for a swing the arms animation runs at FAST_RATE from the release until the launch, so the throwable
-- leaves the hand at once.

local uevrUtils   = require('libs/uevr_utils')
local controllers = require('libs/controllers')
local configui    = require('libs/configui')
local hands       = require('libs/hands')
local attachments = require('libs/attachments')
local ik          = require('libs/ik')
local foreground  = require('ow2/foreground')

local HAND_BONE = "r_hand_JNT"
local GRIP_BONE = "r_weapon_NSK"
local PARENT_BONE_SPACE = 3      -- ERelativeTransformSpace RTS_ParentBoneSpace
local KEEP_RELATIVE, KEEP_WORLD = 0, 1

local INPUT_PRIORITY = 12        -- after holsters.lua (25: a grip used at a holster is no throw), before the hand poses (10)
local TICK_PRIORITY = -500       -- after the IK solve (0)
local HIDE_PRIORITY = 1000       -- is_weapon_hidden: over the montage settings
local SAMPLE_WINDOW_S = 0.06     -- hand velocity = motion over this window
local PEAK_WINDOW_S = 0.12       -- the fastest windowed velocity this long before the release counts
local LAUNCH_WAIT_S = 1.5        -- a release waits this long for its projectile
local REAPPLY_S = 0.2            -- put our velocity back this long if the game writes its own again
local POSE_AFTER_LAUNCH_S = 0.35 -- the hand keeps the game's follow-through, then takes the weapon pose again
local FAST_RATE = 10.0           -- arms animation rate between a swing's release and the launch
local MIN_STRENGTH = 0.3         -- slowest swing-scaled throw, as a fraction of the game's speed

-- Along the swing = the hand's motion at its fastest moment, not where the controller points: in a throw the controller
-- points 55-63 deg up at that moment while the hand moves 8-19 deg up (Avowed log 2026-12-22)
local Direction = { SWING = 1, HMD = 2 }

_G.OW2_SECTIONS = _G.OW2_SECTIONS or {}
table.insert(_G.OW2_SECTIONS, { order = 3.2, label = "Throwables", layout = {
    { widgetType = "checkbox", id = "pt_hold", label = "Hold throwables in the right hand (hold right grip)", initialValue = true },
    { widgetType = "checkbox", id = "pt_swing", label = "Throw with a hand swing (slow release = the game's aimed throw)", initialValue = true },
    { widgetType = "combo", id = "pt_direction", label = "Throw direction", selections = {"Along the swing", "Where you look"}, initialValue = Direction.SWING },
    { widgetType = "checkbox", id = "pt_hide_arc", label = "Hide the game's throw arc", initialValue = true },
    { widgetType = "slider_float", id = "pt_pitch_trim", label = "Throw aim down / up (deg)", speed = 0.5, range = {-45, 45}, initialValue = 0.0 },
    { widgetType = "slider_float", id = "pt_min_swing", label = "Slowest swing that throws (cm/s)", speed = 5, range = {50, 600}, initialValue = 200.0 },
    { widgetType = "checkbox", id = "pt_use_strength", label = "Harder swing throws further", initialValue = true },
    { widgetType = "slider_float", id = "pt_full_swing", label = "Swing for a full strength throw (cm/s)", speed = 5, range = {200, 1200}, initialValue = 850.0 },
    { widgetType = "slider_float", id = "pt_speed", label = "Throw speed (x game speed)", speed = 0.01, range = {0.3, 2.0}, initialValue = 1.0 },
    { widgetType = "slider_float", id = "pt_start_distance", label = "Start ahead of the hand (cm)", speed = 0.5, range = {0, 80}, initialValue = 10.0 },
    { widgetType = "drag_float3", id = "pt_grip_loc", label = "Throwable position trim (cm)", speed = 0.1, range = {-30, 30}, initialValue = {0, 0, 0} },
    { widgetType = "drag_float3", id = "pt_grip_rot", label = "Throwable rotation trim (deg)", speed = 0.5, range = {-180, 180}, initialValue = {0, 0, 0} },
    { widgetType = "text", id = "pt_last", label = "Last throw: -" },
}})

local function on(id) return configui.getValue(id) ~= false end
local function num(id, default)
    local v = configui.getValue(id)
    return type(v) == "number" and v or default
end
local function vec(id) -- a vector from the widget, or an array from the saved file
    local v = configui.getValue(id)
    if type(v) == "table" then return v[1] or v.X or v.x or 0, v[2] or v.Y or v.y or 0, v[3] or v.Z or v.z or 0 end
    if v == nil then return 0, 0, 0 end
    local ok, x, y, z = pcall(function() return v.X or v.x, v.Y or v.y, v.Z or v.z end)
    if ok and x ~= nil then return x, y, z end
    return 0, 0, 0
end

-- a few lines per throw, always on
local function log(text) uevr.params.functions.log_info("[physical_throw] " .. text) end

local shownErrors = {}
local function guard(name, func, ...)
    local ok, result = pcall(func, ...)
    if ok then return result, true end
    local message = name .. ": " .. tostring(result)
    if not shownErrors[message] then
        shownErrors[message] = true
        uevr.params.functions.log_error("[physical_throw] " .. message)
    end
    return nil, false
end

local function vlen(v) return math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z) end
local function copyVec(v) return { X = v.X, Y = v.Y, Z = v.Z } end
local function valid(object) return object ~= nil and uevrUtils.getValid(object) ~= nil end
local function sameObject(a, b) return a ~= nil and b ~= nil and a:get_address() == b:get_address() end
local function nameOf(object) return object ~= nil and object:get_fname():to_string() or "nil" end
local function classOf(object) return object:get_class():get_fname():to_string() end

local fnames = {}
local function fname(name)
    if fnames[name] == nil then fnames[name] = uevrUtils.fname_from_string(name) end
    return fnames[name]
end

-- ---------------------------------------------------------------------------------------------
-- The player: pawn, its arms mesh and the throw anim instances on it
-- ---------------------------------------------------------------------------------------------
local player = nil      -- { pawn, arms, anims }
local playerRetryAt = 0

local function updatePlayer()
    local pawn = uevr.api:get_local_pawn(0)
    if player ~= nil then
        if pawn ~= nil and sameObject(player.pawn, pawn) and valid(player.arms) then return end
        player = nil
    end
    local now = os.clock()
    if pawn == nil or now < playerRetryAt then return end
    playerRetryAt = now + 1.0
    -- menu pawns have no such members, and reading a missing one throws
    local ok, arms = pcall(function() return pawn.PlayerEquipment ~= nil and pawn.FPVMesh or nil end)
    if ok and valid(arms) then player = { pawn = pawn, arms = arms, anims = {} } end
end

-- looked up at every press: the game may rebuild the anim instances
local function findAnims()
    player.anims = {}
    local class = uevrUtils.get_class("Class /Script/Arkansas.P1PThrowableAnimInstance")
    if class == nil then return end
    local owner = nameOf(player.pawn) .. "."
    for _, anim in ipairs(UEVR_UObjectHook.get_objects_by_class(class, false) or {}) do
        if string.find(anim:get_full_name(), owner, 1, true) then table.insert(player.anims, anim) end
    end
end

-- requested (button down), in progress, cancelled
local function throwState()
    local requested, inProgress, cancelled = false, false, false
    for _, anim in ipairs(player.anims) do
        if valid(anim) then
            requested = requested or anim.bThrowLoopAnimationRequested == true
            inProgress = inProgress or anim.bThrowStateMachineInProgress == true
            cancelled = cancelled or anim.bThrowCancelRequested == true
        end
    end
    return requested, inProgress, cancelled
end

-- the mesh that draws the VR right hand (IK mode first: a hidden glove can still exist there)
local function rightHandMesh()
    local mesh = nil
    if _G.getHandsMode ~= nil and _G.getHandsMode() == 2 then
        mesh = ik.getCurrentMesh(1)
    else
        mesh = hands.getHandComponent(Handed.Right)
    end
    return valid(mesh) and mesh or nil
end

-- ---------------------------------------------------------------------------------------------
-- Hand pose: parent-space bone transforms below the hand bone, read from the arms and written to the VR hand
-- ---------------------------------------------------------------------------------------------
local boneLists = {} -- mesh address -> { { name, parent, fname }, ... } in skeleton order (parents first)

local function handBones(source)
    local key = source:get_address()
    if boneLists[key] == nil then
        local started = os.clock()
        local list = {}
        local root = fname(HAND_BONE)
        local rootIndex = source:GetBoneIndex(root)
        local below = {}
        for index = rootIndex + 1, source:GetNumBones() - 1 do
            local bone = source:GetBoneName(index)
            local parent = source:GetParentBone(bone):to_string()
            if parent == HAND_BONE or below[parent] then
                local name = bone:to_string()
                below[name] = true
                table.insert(list, { name = name, parent = parent, fname = bone })
            end
        end
        boneLists[key] = list
        log(string.format("%d bones below %s (index %d), listed in %.1f ms", #list, HAND_BONE, rootIndex, (os.clock() - started) * 1000))
    end
    return boneLists[key]
end

local function readLocals(mesh, bones)
    local locals = {}
    for _, bone in ipairs(bones) do
        if mesh:GetBoneIndex(bone.fname) ~= -1 then
            locals[bone.name] = mesh:GetSocketTransform(bone.fname, PARENT_BONE_SPACE)
        end
    end
    return locals
end

local function writeLocals(mesh, bones, locals, present)
    local component = { [HAND_BONE] = mesh:GetBoneTransformByName(fname(HAND_BONE), EBoneSpaces.ComponentSpace) }
    for _, bone in ipairs(bones) do
        local parent, localTransform = component[bone.parent], locals[bone.name]
        if parent ~= nil and localTransform ~= nil then
            local transform = kismet_math_library:ComposeTransforms(localTransform, parent)
            component[bone.name] = transform
            if present[bone.name] ~= nil then mesh:SetBoneTransformByName(bone.fname, transform, EBoneSpaces.ComponentSpace) end
        end
    end
end

local pose = nil -- { source, mesh, bones, saved, untilTime, ticks, cost }

local function startPose(source, mesh)
    if mesh:GetBoneIndex(fname(HAND_BONE)) == -1 then log("the VR hand has no " .. HAND_BONE) return end
    local bones = handBones(source)
    pose = { source = source, mesh = mesh, bones = bones, saved = readLocals(mesh, bones), ticks = 0, cost = 0 }
end

local function stopPose()
    local p = pose
    if p == nil then return end
    pose = nil
    if valid(p.mesh) then writeLocals(p.mesh, p.bones, p.saved, p.saved) end
    hands.updateAnimationState(Handed.Right) -- the grip / trigger state may have changed since the snapshot
    log(string.format("hand pose restored (%d ticks, %.2f ms per tick)", p.ticks, p.ticks > 0 and p.cost / p.ticks * 1000 or 0))
end

local function updatePose()
    local p = pose
    if p == nil then return end
    if p.untilTime ~= nil and os.clock() >= p.untilTime or not valid(p.source) or not valid(p.mesh) then
        stopPose()
        return
    end
    local started = os.clock()
    writeLocals(p.mesh, p.bones, readLocals(p.source, p.bones), p.saved)
    p.ticks = p.ticks + 1
    p.cost = p.cost + (os.clock() - started)
end

-- ---------------------------------------------------------------------------------------------
-- Right hand velocity relative to the head (walking and turning do not count), once per frame
-- ---------------------------------------------------------------------------------------------
local samples = {}  -- { t, X, Y, Z } of hand - head, newest last
local best = nil    -- { t, X, Y, Z }: fastest windowed velocity within PEAK_WINDOW_S

local function clearSamples()
    samples, best = {}, nil
end

local function sampleHand()
    local hand = controllers.getControllerLocation(Handed.Right)
    local head = controllers.getControllerLocation(2)
    if hand == nil or head == nil then clearSamples() return end
    local now = os.clock()
    if #samples > 0 and now - samples[#samples].t > 0.1 then clearSamples() end
    table.insert(samples, { t = now, X = hand.X - head.X, Y = hand.Y - head.Y, Z = hand.Z - head.Z })
    while #samples > 1 and now - samples[1].t > 0.3 do table.remove(samples, 1) end

    local current, old = samples[#samples], nil
    for i = #samples - 1, 1, -1 do
        old = samples[i]
        if now - old.t >= SAMPLE_WINDOW_S then break end
    end
    if old == nil or now - old.t < 0.005 then return end
    local dt = now - old.t
    local v = { t = now, X = (current.X - old.X) / dt, Y = (current.Y - old.Y) / dt, Z = (current.Z - old.Z) / dt }
    if best == nil or now - best.t > PEAK_WINDOW_S or vlen(v) >= vlen(best) then best = v end
end

-- ---------------------------------------------------------------------------------------------
-- State of one throw
-- ---------------------------------------------------------------------------------------------
local buttonDown = false
local pressed = false       -- press edge not handled by the tick yet
local pressChildren = {}    -- addresses of the arms' children at the press
local cancelled = false     -- B during this press
local held = nil            -- { prop, target, socket, loc, rot, at }: the prop in the VR hand
local watch = nil           -- after a release: { at, swing = { dir, speed } or nil, flying = set of addresses, target }
local flight = nil          -- { actor, movement, velocity, gameDir, start, at, shifted }
local fast = nil            -- { arms, rate }: the arms animation while it is sped up
local busyUntil = 0

local function speedUp()
    if fast ~= nil or player == nil then return end
    fast = { arms = player.arms, rate = player.arms.GlobalAnimRateScale }
    player.arms.GlobalAnimRateScale = FAST_RATE
end
local function restoreRate()
    local f = fast
    fast = nil
    if f ~= nil and valid(f.arms) then f.arms.GlobalAnimRateScale = f.rate end
end

-- the gun is out of the way while a throwable is in that hand (weaponhook.lua hides and restores it)
uevrUtils.registerUEVRCallback("is_weapon_hidden", function()
    if held ~= nil or pose ~= nil then return true, HIDE_PRIORITY end
    return nil
end)

-- ---------------------------------------------------------------------------------------------
-- The prop in the hand
-- ---------------------------------------------------------------------------------------------
local function childrenOf(component)
    local result = {}
    for _, child in ipairs(component.AttachChildren or {}) do
        if child ~= nil then table.insert(result, child) end
    end
    return result
end

local function findProp()
    local weapon = attachments.getCurrentGrippedAttachment(Handed.Right)
    for _, child in ipairs(childrenOf(player.arms)) do
        if not pressChildren[child:get_address()] and not sameObject(child, weapon) then
            local class = classOf(child)
            if (class == "StaticMeshComponent" or class == "SkeletalMeshComponent") and sameObject(child:GetOwner(), player.pawn) then
                return child
            end
        end
    end
    return nil
end

local function attachToHand(h)
    h.prop:K2_AttachToComponent(h.target, h.socket, KEEP_RELATIVE, KEEP_RELATIVE, KEEP_WORLD, false)
end

-- the prop's own place at the bone (see the top) plus the player's trim
local function placeProp(h)
    local x, y, z = vec("pt_grip_loc")
    local pitch, yaw, roll = vec("pt_grip_rot")
    h.prop:K2_SetRelativeLocationAndRotation(uevrUtils.vector(h.loc.X + x, h.loc.Y + y, h.loc.Z + z),
        kismet_math_library:ComposeRotators(uevrUtils.rotator(pitch, yaw, roll), uevrUtils.rotator(h.rot.Pitch, h.rot.Yaw, h.rot.Roll)),
        false, reusable_hit_result, false)
end

local function beginHold(prop)
    if pose ~= nil then stopPose() end -- a second throw during the last one's follow-through
    local target = rightHandMesh()
    if target == nil then return end
    local socket = prop:GetAttachSocketName()
    local loc, rot = prop.RelativeLocation, prop.RelativeRotation
    held = { prop = prop, target = target, socket = socket, at = os.clock(), loc = copyVec(loc), rot = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll } }
    startPose(player.arms, target)
    attachToHand(held)
    foreground.clear(prop, true)
    local asset = nil
    pcall(function() asset = classOf(prop) == "StaticMeshComponent" and prop.StaticMesh or prop.SkinnedAsset end)
    log(string.format("%s (%s, %s) in hand at %s, %s mode", nameOf(prop), nameOf(asset), nameOf(player.pawn.PlayerEquipment.CurrentThrowable),
        socket:to_string(), _G.getHandsMode ~= nil and _G.getHandsMode() == 2 and "IK" or "Hands"))
end

local function propGone(h)
    return not valid(h.prop) or h.prop.AttachParent == nil or h.prop.bVisible == false or h.prop.bHiddenInGame == true
end

local function endHold(thrown)
    local h = held
    if h == nil then return end
    held = nil
    if not propGone(h) then -- the game removes it a few frames after a sped-up launch: until then hidden, where it came from
        h.prop:SetVisibility(false, true)
        if player ~= nil then h.prop:K2_AttachToComponent(player.arms, h.socket, KEEP_RELATIVE, KEEP_RELATIVE, KEEP_WORLD, false) end
    end
    if thrown then
        busyUntil = os.clock() + POSE_AFTER_LAUNCH_S
        if pose ~= nil then pose.untilTime = busyUntil end
    else
        log("throwable put away")
        stopPose()
    end
end

local function updateHeld()
    local h = held
    if h == nil then return end
    if propGone(h) then endHold(watch ~= nil) return end
    if not valid(h.target) then -- the hands were rebuilt: go on with the new one
        h.target = rightHandMesh()
        if h.target == nil then return end
        pose = nil
        startPose(player.arms, h.target)
    end
    if not sameObject(h.prop.AttachParent, h.target) then attachToHand(h) end
    foreground.clear(h.prop, true)
    placeProp(h)
end

-- ---------------------------------------------------------------------------------------------
-- The game's aiming arc: a Niagara beam, plus a camera modifier that draws the damage radius on the ground
-- ---------------------------------------------------------------------------------------------
local arc = { nextScan = 0, scans = 0, beams = {}, modifiers = {} }

local function scanArc()
    local item = player.pawn.PlayerEquipment.CurrentThrowable
    local visuals = item ~= nil and item.ArcVisuals or nil
    if visuals == nil then return end
    local system = visuals.NiagaraBeamSystem
    local class = uevrUtils.get_class("Class /Script/Niagara.NiagaraComponent")
    if system ~= nil and class ~= nil then
        arc.beams = {}
        for _, component in ipairs(UEVR_UObjectHook.get_objects_by_class(class, false) or {}) do
            if sameObject(component.Asset, system) then table.insert(arc.beams, component) end
        end
    end
    arc.modifiers = {}
    for _, modifier in ipairs(player.pawn.Controller.PlayerCameraManager.ModifierList or {}) do
        if modifier ~= nil and string.find(classOf(modifier), "Throwable", 1, true) then table.insert(arc.modifiers, modifier) end
    end
end

local function hideArc()
    local now = os.clock()
    if arc.scans < 6 and now >= arc.nextScan then -- the beam appears some time into the hold
        arc.scans, arc.nextScan = arc.scans + 1, now + 0.15
        scanArc()
        if arc.scans == 6 then log(string.format("arc: %d beams, %d camera modifiers hidden", #arc.beams, #arc.modifiers)) end
    end
    for _, beam in ipairs(arc.beams) do
        if valid(beam) and beam.bHiddenInGame ~= true then beam:SetHiddenInGame(true, false) end
    end
    for _, modifier in ipairs(arc.modifiers) do
        if valid(modifier) and modifier:IsDisabled() == false then modifier:DisableModifier(true) end
    end
end

-- option switched off: beams the game reuses must draw again (it enables its modifier itself)
configui.onUpdate("pt_hide_arc", function(value)
    if value ~= false then return end
    for _, beam in ipairs(arc.beams) do
        if valid(beam) then guard("showArc", function() beam:SetHiddenInGame(false, false) end) end
    end
end)

-- ---------------------------------------------------------------------------------------------
-- Release and launch
-- ---------------------------------------------------------------------------------------------
-- the player's own projectiles that are out of the pool and off the arms (a used one waits hidden where it last hit)
local function flyingProjectiles()
    local result = {}
    local class = uevrUtils.get_class("Class /Script/Arkansas.Projectile")
    if class == nil then return result end
    for _, actor in ipairs(UEVR_UObjectHook.get_objects_by_class(class, false) or {}) do
        local root = actor.RootComponent
        if actor.bHidden ~= true and root ~= nil and root.AttachParent == nil and actor.bActorIsBeingDestroyed ~= true
            and (sameObject(actor.Instigator, player.pawn) or sameObject(actor:GetOwner(), player.pawn)) then
            result[actor:get_address()] = actor
        end
    end
    return result
end

-- on the button's release: the launch comes later, when the swing is already over
local function readSwing()
    local v = best
    local speed = v ~= nil and vlen(v) or 0
    if not on("pt_swing") or speed < num("pt_min_swing", 200) then
        configui.setLabel("pt_last", string.format("Last throw: game aim (swing %.0f cm/s)", speed))
        log(string.format("release: swing %.0f cm/s, the game's throw", speed))
        return nil
    end
    local dir = { X = v.X / speed, Y = v.Y / speed, Z = v.Z / speed }
    local look = controllers.getControllerDirection(2)
    if num("pt_direction", Direction.SWING) == Direction.HMD and look ~= nil then dir = copyVec(look) end
    local trim = num("pt_pitch_trim", 0)
    local horizontal = math.sqrt(dir.X * dir.X + dir.Y * dir.Y)
    if trim ~= 0 and horizontal > 0.001 then
        local pitch = math.max(-1.5, math.min(1.5, math.atan(dir.Z, horizontal) + math.rad(trim)))
        local scale = math.cos(pitch) / horizontal
        dir = { X = dir.X * scale, Y = dir.Y * scale, Z = math.sin(pitch) }
    end
    log(string.format("release: swing %.0f cm/s, dir (%.2f %.2f %.2f), looking (%.2f %.2f %.2f)", speed, dir.X, dir.Y, dir.Z,
        look ~= nil and look.X or 0, look ~= nil and look.Y or 0, look ~= nil and look.Z or 0))
    return { dir = dir, speed = speed }
end

local function onRelease()
    if player == nil or cancelled then return end
    local requested, inProgress = throwState()
    if held == nil and not requested and not inProgress then return end -- the grip did something else
    watch = { at = os.clock(), swing = readSwing(), flying = flyingProjectiles(), target = held ~= nil and held.target or nil }
    if watch.swing ~= nil then speedUp() end
end

local function launch(actor)
    local w = watch
    watch = nil
    restoreRate()
    local movement = actor.ProjectileMovement
    local gameVelocity = copyVec(movement.Velocity)
    local gameSpeed = vlen(gameVelocity)
    local at = copyVec(actor:K2_GetActorLocation())
    local hand = controllers.getControllerLocation(Handed.Right)
    log(string.format("%s launched %.0f ms after the release: %.0f cm/s (%.2f %.2f %.2f), hidden %s, %.0f cm from the hand", nameOf(actor), (os.clock() - w.at) * 1000,
        gameSpeed, gameVelocity.X / math.max(1, gameSpeed), gameVelocity.Y / math.max(1, gameSpeed), gameVelocity.Z / math.max(1, gameSpeed), tostring(actor.bHidden),
        hand ~= nil and vlen({ X = at.X - hand.X, Y = at.Y - hand.Y, Z = at.Z - hand.Z }) or -1))
    local swing = w.swing
    if swing ~= nil and hand ~= nil then
        local strength = on("pt_use_strength") and math.max(MIN_STRENGTH, math.min(1.0, swing.speed / num("pt_full_swing", 850))) or 1.0
        local speed = gameSpeed * strength * num("pt_speed", 1.0)
        local d, ahead = swing.dir, num("pt_start_distance", 10)
        -- from the throwable's place in the hand when it was held there, else from the controller
        local from = valid(w.target) and w.target:GetSocketLocation(fname(GRIP_BONE)) or hand
        local start = uevrUtils.vector(from.X + d.X * ahead, from.Y + d.Y * ahead, from.Z + d.Z * ahead)
        local velocity = uevrUtils.vector(d.X * speed, d.Y * speed, d.Z * speed)
        if movement.MaxSpeed > 0 and movement.MaxSpeed < speed then movement.MaxSpeed = speed end
        actor:K2_SetActorLocationAndRotation(start, kismet_math_library:Conv_VectorToRotator(velocity), false, reusable_hit_result, true)
        movement.Velocity = velocity
        -- the visual is drawn offset from the root by where the hand was at the game's own launch point, and glides back
        local shifted = actor.ShiftedVisualsInterpSpeed
        actor.ShiftedVisualsInterpSpeed = 1000.0
        if valid(actor.VisualRoot) then actor.VisualRoot:K2_SetRelativeLocation(uevrUtils.vector(0, 0, 0), false, reusable_hit_result, false) end
        flight = { actor = actor, movement = movement, at = os.clock(), start = copyVec(start), velocity = copyVec(velocity), shifted = shifted,
            gameDir = { X = gameVelocity.X / gameSpeed, Y = gameVelocity.Y / gameSpeed, Z = gameVelocity.Z / gameSpeed } }
        configui.setLabel("pt_last", string.format("Last throw: swing %.0f cm/s -> %.0f cm/s", swing.speed, speed))
        log(string.format("   from the hand at %.0f cm/s (%.2f %.2f %.2f)", speed, d.X, d.Y, d.Z))
    end
    busyUntil = os.clock() + POSE_AFTER_LAUNCH_S
    endHold(true)
end

local function checkLaunch()
    if watch == nil or player == nil then return end
    for address, actor in pairs(flyingProjectiles()) do
        if watch.flying[address] == nil and vlen(actor.ProjectileMovement.Velocity) > 1 then launch(actor) return end
    end
end

-- the game writing its own velocity again right after the launch: ours goes back; any other change is a hit
local function updateFlight()
    local f = flight
    if f == nil then return end
    if not valid(f.actor) or not valid(f.movement) then flight = nil return end
    local v = f.movement.Velocity
    local speed = vlen(v)
    if speed < 1 or os.clock() - f.at > REAPPLY_S then
        flight = nil
        f.actor.ShiftedVisualsInterpSpeed = f.shifted -- the actor goes back to the pool
        local at, offset = f.actor:K2_GetActorLocation(), valid(f.actor.VisualRoot) and f.actor.VisualRoot.RelativeLocation or nil
        log(string.format("   %.0f ms later: %.0f cm from the hand, speed %.0f, visual offset %.1f, hidden %s", (os.clock() - f.at) * 1000,
            vlen({ X = at.X - f.start.X, Y = at.Y - f.start.Y, Z = at.Z - f.start.Z }), speed, offset ~= nil and vlen(offset) or -1, tostring(f.actor.bHidden)))
        return
    end
    local gameDot = (v.X * f.gameDir.X + v.Y * f.gameDir.Y + v.Z * f.gameDir.Z) / speed
    local ourDot = (v.X * f.velocity.X + v.Y * f.velocity.Y + v.Z * f.velocity.Z) / (speed * vlen(f.velocity))
    if gameDot > 0.9986 and ourDot < 0.99 then
        f.movement.Velocity = uevrUtils.vector(f.velocity.X, f.velocity.Y, f.velocity.Z)
        log("   the game wrote its own velocity again, ours put back")
    end
end

-- ---------------------------------------------------------------------------------------------
-- Per frame
-- ---------------------------------------------------------------------------------------------
local function tick()
    updatePlayer()
    if player == nil then return end
    if boneLists[player.arms:get_address()] == nil then handBones(player.arms) end -- once per level, ahead of the first throw

    if pressed then
        pressed, cancelled = false, false
        arc.nextScan, arc.scans = 0, 0
        findAnims()
        pressChildren = {}
        for _, child in ipairs(childrenOf(player.arms)) do pressChildren[child:get_address()] = true end
    end
    if buttonDown or watch ~= nil or held ~= nil then
        local requested, inProgress, cancelRequested = throwState()
        if cancelRequested and buttonDown then cancelled = true end
        if inProgress and held == nil and on("pt_hold") and not cancelled and (buttonDown or watch ~= nil) then
            local prop = findProp()
            if prop ~= nil then
                beginHold(prop)
                if watch ~= nil and held ~= nil then watch.target = held.target end
            end
        end
        if (requested or inProgress) and on("pt_hide_arc") and on("pt_swing") then guard("hideArc", hideArc) end
    end
    checkLaunch()
    updateHeld()
    if watch ~= nil and os.clock() - watch.at > LAUNCH_WAIT_S then
        log("no launch seen after the release")
        watch = nil
        endHold(false)
    end
    if watch == nil then restoreRate() end
    updateFlight()
    updatePose()
end

local framePending = false
uevrUtils.registerPreEngineTickCallback(function()
    framePending = true
    local _, ok = guard("tick", tick)
    if not ok then -- never leave the hand or the animation rate in a half state
        guard("restoreRate", restoreRate)
        guard("stopPose", stopPose)
        held, watch, pose, flight = nil, nil, nil, nil
    end
    -- read by physical_melee.lua (a throw is no melee swing) and two_handed.lua (both hands off the gun)
    _G.ow2ThrowBusy = held ~= nil or os.clock() < busyUntil
end, TICK_PRIORITY)

-- valid controller poses, and the launch is caught in the frame it happens, before it is drawn at the game's position
uevrUtils.registerPostCalculateStereoViewCallback(function()
    if not framePending then return end
    framePending = false
    if buttonDown or held ~= nil then guard("sampleHand", sampleHand) elseif #samples > 0 then clearSamples() end
    if watch ~= nil then guard("checkLaunch", checkLaunch) end
end)

uevrUtils.registerOnPreInputGetStateCallback(function(retval, user_index, state)
    if user_index ~= 0 or state == nil then return end
    local down = uevrUtils.isButtonPressed(state, XINPUT_GAMEPAD_RIGHT_SHOULDER)
    if down and not buttonDown then
        pressed = true
    elseif buttonDown and not down then
        guard("onRelease", onRelease)
    end
    buttonDown = down
end, INPUT_PRIORITY)

uevrUtils.registerPreLevelChangeCallback(function()
    -- everything belongs to the old world
    held, watch, flight, pose, player, fast = nil, nil, nil, nil, nil, nil
    boneLists, pressChildren = {}, {}
    arc = { nextScan = 0, scans = 0, beams = {}, modifiers = {} }
    busyUntil, cancelled, pressed = 0, false, false
    _G.ow2ThrowBusy = false
    clearSamples()
end)

uevr.sdk.callbacks.on_script_reset(function()
    guard("restoreRate", restoreRate)
end)

print("[physical_throw] loaded")
