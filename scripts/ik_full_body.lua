-- Body and legs in IK Arms mode for The Outer Worlds 2 (2026-12-28).
--
-- The game has no first-person body. The third-person character (Pawn.Mesh = Pawn.TPVMesh, one multi-mesh component:
-- head + suit + helmet) exists in first person too, invisible (bVisible = false) but animated. Simply showing it does
-- not work in VR (first version, same day): its combat stance twists the shoulders, holds the neck ~19 cm behind the
-- feet and leans / bobs while running, while the VR camera stays put.
-- So the game's body stays invisible and untouched, and only serves as the source of the LEG animation:
--   * the suit (and prosthetic legs) is copied into PoseableMeshComponents on the pawn's root
--   * every tick the whole pose is copied over (CopyPoseFromSkeletalComponent), then the upper body is put back to the
--     upright reference pose: pelvis over the feet's centre (only its height + rotation come from the animation), the
--     spine straight from there up to the IK rig's own shoulders.
--   * the copy's upper arms follow the IK rig's (the arm mesh is an open tube at the shoulder, the suit's own upper arm
--     fills it); neck and forearms are scaled away
-- Helper bones: the *_DM_JNT bones lie exactly on the thigh / upper arm bones but are CHILDREN of the lower leg / forearm.
-- The game keeps them in place; a copied pose does not quite (~2.5 cm off while moving = gaps at the knees), and the IK rig
-- not at all (45 cm off with a bent elbow). They are put back on their partners here, on the rig also without the body.
-- Hidden while a montage rule shows the game's own arms or hides the rig (interactions, cinematics, ladders) and in the
-- game's third-person view.
--
-- Which mesh is the suit? ChildrenMeshes is an array of structs, which UEVR's Lua cannot read, but the child materials
-- can be (GetChildMaterials): dynamic instances whose Parent is the material the mesh asset was made with. The loaded
-- body meshes are tried on the copy and the one with the same materials in the same slots is the suit.

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')
local ik = require('libs/ik')

local HANDS_MODE_IK = 2
local PLAYER_PAWN_CLASS = "IndianaPlayerCharacter_BP_C"
local PELVIS, CHEST = "pelvis_JNT", "spine3_JNT"
local SPINE = { "spine1_JNT", "spine2_JNT", "spine3_JNT" } -- parents before children
local CLAVICLES = { "l_shoulder_JNT", "r_shoulder_JNT" }
local HIDDEN_BONES = { "neck1_JNT", "l_lowerArm_JNT", "r_lowerArm_JNT" }
-- { bone, the helper bone that has to lie on it }, parents first
local UPPER_ARMS = {
    { { "l_upperArm_JNT", "l_upperArm_DM_JNT" }, { "l_ArmUpper_TwistTop_JNT", "l_ArmUpper_TwistTop_DM_JNT" },
      { "l_ArmUpper_TwistMid_JNT", "l_upperArm_TwistMid_DM_JNT" }, { "l_ArmUpper_TwistLow_JNT", "l_ArmUpper_TwistLow_DM_JNT" } },
    { { "r_upperArm_JNT", "r_upperArm_DM_JNT" }, { "r_ArmUpper_TwistTop_JNT", "r_ArmUpper_TwistTop_DM_JNT" },
      { "r_ArmUpper_TwistMid_JNT", "r_ArmUpper_TwistMid_DM_JNT" }, { "r_ArmUpper_TwistLow_JNT", "r_ArmUpper_TwistLow_DM_JNT" } },
}
local THIGHS = {
    { "l_UpperLeg_JNT", "l_UpperLeg_DM_JNT" }, { "l_upperLeg_Twist_JNT", "l_upperLeg_Twist_DM_JNT" },
    { "l_upperLeg_Twist02_JNT", "l_upperLeg_Twist02_DM_JNT" },
    { "r_UpperLeg_JNT", "r_UpperLeg_DM_JNT" }, { "r_upperLeg_Twist_JNT", "r_upperLeg_Twist_DM_JNT" },
    { "r_upperLeg_Twist02_JNT", "r_upperLeg_Twist02_DM_JNT" },
}
-- helpers of the lower leg itself: taken over from the game's body, relative to the lower leg
local LOWER_LEGS = {
    { "l_lowerLeg_JNT", "l_knee_JNT", "l_lowerLeg_Twist_JNT" },
    { "r_lowerLeg_JNT", "r_knee_JNT", "r_lowerLeg_Twist_JNT" },
}
local TICK_PRIORITY = -600 -- after the IK solve (0) and physical_throw.lua (-500)
local ALWAYS_TICK_POSE_AND_REFRESH_BONES = 0
local RTS_WORLD, RTS_COMPONENT = 0, 2
local SETTLE_S = 0.3     -- a new PoseableMesh re-initialises its bones on its first ticks
local CHECK_S = 0.5      -- suit change check
local RETRY_S = 3.0      -- no matching mesh found: try again (still streaming in)

_G.OW2_SECTIONS = _G.OW2_SECTIONS or {}
table.insert(_G.OW2_SECTIONS, { order = 1.5, label = "IK Arms: Body and Legs", layout = {
    { widgetType = "checkbox", id = "ikb_enabled", label = "Show my body and legs (IK Arms only)", initialValue = false },
    { widgetType = "slider_float", id = "ikb_body_forward", label = "Body forward / back (cm)", initialValue = -8.0, range = {-30.0, 30.0} },
    { widgetType = "slider_float", id = "ikb_body_up", label = "Chest height (cm)", initialValue = 0.0, range = {-20.0, 20.0} },
    { widgetType = "text", id = "ikb_status", label = "Body: -" },
}})

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

local function num(id, default)
    local v = configui.getValue(id)
    return type(v) == "number" and v or default
end

local function addressOf(object)
    local ok, address = pcall(function() return object:get_address() end)
    return ok and address or nil
end

local function isAlive(object)
    if object == nil then return false end
    local ok, name = pcall(function() return object:get_full_name() end)
    return ok and name ~= nil
end

local lastStatus = nil
local function setStatus(text)
    if lastStatus == text then return end
    lastStatus = text
    configui.setLabel("ikb_status", "Body: " .. text)
    print("[ik body] " .. text)
end

-- parts = { { comp, asset, ref = { bone -> { t = transform, x, y, z } } } }
local body = { parts = nil, source = nil, signature = nil, builtAt = 0, visible = false, tickOption = nil }
local nextCheck, nextBuild = 0, 0

-- pawn + its third-person mesh, always read off the live pawn; nil for the menu / character creator pawns
local function getSource()
    local pawn = uevr.api:get_local_pawn(0)
    if pawn == nil then return nil, nil end
    local ok, mesh = pcall(function()
        if pawn:get_class():get_fname():to_string() ~= PLAYER_PAWN_CLASS then return nil end
        return pawn.Mesh
    end)
    if not ok then return nil, nil end
    return pawn, mesh
end

local function isWanted(pawn)
    if configui.getValue("ikb_enabled") ~= true or _G.getHandsMode == nil or _G.getHandsMode() ~= HANDS_MODE_IK then return false end
    local ok, firstPerson = pcall(function() return pawn.FPVCamera.bIsActive end)
    return not ok or firstPerson ~= false
end

-- a montage rule shows the game's own arms (same test as weaponhook.lua) or hides the IK rig
local function rigIsAway()
    local call = uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult
    return call("is_pawn_arms_hidden") == false or call("is_pawn_body_hidden") == false or call("is_hands_hidden") == true
end

-- ---------------------------------------------------------------------------------------------
-- Building the copy
-- ---------------------------------------------------------------------------------------------

-- materials of each child mesh: { { materials = {...}, parents = { address, ... } }, ... }, and one string for all
local function readChildren(source)
    local children, signature = {}, tostring(addressOf(source))
    local offset = source:get_class():find_property("ChildrenMeshes"):get_offset()
    local count = source:read_dword(offset + 8) -- TArray { data, num, max }
    for index = 0, count - 1 do
        local materials = source:GetChildMaterials(index) or {}
        local parents = {}
        for i = 1, #materials do
            local m = materials[i]
            local parent = nil
            pcall(function() parent = m.Parent end)
            parents[i] = addressOf(parent or m) or 0
            signature = signature .. "|" .. tostring(addressOf(m))
        end
        children[#children + 1] = { materials = materials, parents = parents }
        signature = signature .. ";"
    end
    return children, signature
end

local function bodyAssets()
    local list = {}
    local class = uevrUtils.get_class("Class /Script/Engine.SkeletalMesh")
    if class == nil then return list end
    for _, asset in ipairs(UEVR_UObjectHook.get_objects_by_class(class, false) or {}) do
        local ok, name = pcall(function() return asset:get_full_name() end)
        if ok and name ~= nil then
            local short = name:match("([^%.]+)$") or name
            if short:find("Body", 1, true) or (name:find("/Prosthetics/", 1, true) and short:find("Leg", 1, true)) then
                list[#list + 1] = { asset = asset, name = short }
            end
        end
    end
    return list
end

local function destroyParts()
    for _, part in ipairs(body.parts or {}) do
        if isAlive(part.comp) then pcall(function() uevrUtils.destroyComponent(part.comp, true, false) end) end
    end
    body.parts, body.visible = nil, false
end

local function newComponent()
    return uevrUtils.create_component_of_class("Class /Script/Engine.PoseableMeshComponent")
end

-- how many material slots of `asset` are the child's; nil if the slot count differs
local function matchAsset(comp, asset, child)
    comp:SetSkinnedAssetAndUpdate(asset, true)
    local materials = comp:GetMaterials() or {}
    if #materials ~= #child.parents then return nil end
    local score = 0
    for i = 1, #materials do
        if addressOf(materials[i]) == child.parents[i] then score = score + 1 end
    end
    return score
end

local function build(pawn, source, children, signature)
    destroyParts()
    body.signature, body.source = signature, addressOf(source)
    local assets = bodyAssets()
    -- male and female suits can share their materials: prefer the one ending like the head asset (_M / _F)
    local gender = nil
    pcall(function() gender = source.SkinnedAsset:get_full_name():match("(_[MF])$") end)
    local parts = {}
    for index, child in ipairs(children) do
        if #child.parents > 0 then
            local comp = newComponent()
            if comp == nil then break end
            comp:SetVisibility(false, false)
            local best, bestScore = nil, 0
            for _, candidate in ipairs(assets) do
                local ok, score = pcall(matchAsset, comp, candidate.asset, child)
                if ok and score ~= nil and score > 0 then
                    if gender ~= nil and candidate.name:sub(-2) == gender then score = score + 0.5 end
                    if score > bestScore then best, bestScore = candidate, score end
                end
            end
            if best ~= nil and bestScore >= #child.parents / 2 then
                comp:SetSkinnedAssetAndUpdate(best.asset, true)
                for i = 1, #child.materials do comp:SetMaterial(i - 1, child.materials[i]) end
                comp:K2_AttachTo(pawn.RootComponent, fname(""), 0, false)
                comp.RelativeRotation = uevrUtils.rotator(0, 0, 0)
                comp.VisibilityBasedAnimTickOption = ALWAYS_TICK_POSE_AND_REFRESH_BONES -- bones settle while still hidden
                comp.BoundsScale = 4.0
                comp:SetForeground(false)   -- the foreground pass breaks AFW (see ow2/foreground.lua)
                comp:SetCastShadow(false)   -- it would be a shadow without head and arms
                parts[#parts + 1] = { comp = comp, name = best.name }
                print(string.format("[ik body] child %d = %s (%.1f of %d materials)", index - 1, best.name, bestScore, #child.parents))
            else
                pcall(function() uevrUtils.destroyComponent(comp, true, false) end) -- head parts, helmet
            end
        end
    end
    body.builtAt = os.clock()
    if #parts > 0 then
        body.parts = parts
        setStatus("copy made (" .. parts[1].name .. ")")
    else
        nextBuild = os.clock() + RETRY_S
        body.signature = nil
        setStatus("no matching suit mesh among " .. #assets .. " loaded ones, trying again")
    end
end

-- ---------------------------------------------------------------------------------------------
-- Posing
-- ---------------------------------------------------------------------------------------------

-- the copy's own reference pose, read once it has settled and before anything is written to it
local function readReference(part)
    local ref = {}
    local function read(bone)
        local t = part.comp:GetSocketTransform(fname(bone), RTS_COMPONENT)
        ref[bone] = { t = t, x = t.Translation.X, y = t.Translation.Y, z = t.Translation.Z }
    end
    read(PELVIS)
    for _, bone in ipairs(SPINE) do read(bone) end
    for _, bone in ipairs(CLAVICLES) do read(bone) end
    for _, arm in ipairs(UPPER_ARMS) do read(arm[1][1]) end
    if ref[CHEST].z - ref[PELVIS].z < 5 then return false end -- not settled yet
    part.ref = ref
    print(string.format("[ik body] %s reference: pelvis %.1f %.1f %.1f, chest %.1f %.1f %.1f, shoulders %.1f %.1f %.1f / %.1f %.1f %.1f", part.name,
        ref[PELVIS].x, ref[PELVIS].y, ref[PELVIS].z, ref[CHEST].x, ref[CHEST].y, ref[CHEST].z,
        ref[CLAVICLES[1]].x, ref[CLAVICLES[1]].y, ref[CLAVICLES[1]].z, ref[CLAVICLES[2]].x, ref[CLAVICLES[2]].y, ref[CLAVICLES[2]].z))
    return true
end

local function place(comp, bone, entry, x, y, z)
    entry.t.Translation = uevrUtils.vector(x, y, z)
    comp:SetBoneTransformByName(fname(bone), entry.t, EBoneSpaces.ComponentSpace)
end

-- the IK rig's two clavicles relative to the pawn root (yaw only), kept while the rig is being rebuilt
local rigShoulders = nil
local function readRigShoulders(root)
    local rig = ik.getCurrentMesh(1)
    if not isAlive(rig) then return end
    local loc, yaw = root:K2_GetComponentLocation(), math.rad(root:K2_GetComponentRotation().Yaw)
    local c, s = math.cos(yaw), math.sin(yaw)
    local result = {}
    for i, bone in ipairs(CLAVICLES) do
        local p = rig:GetSocketLocation(fname(bone))
        local dx, dy = p.X - loc.X, p.Y - loc.Y
        result[i] = { x = dx * c + dy * s, y = -dx * s + dy * c, z = p.Z - loc.Z }
    end
    if math.abs(result[1].x) < 100 and math.abs(result[1].z) < 200 then rigShoulders = result end
end

local function hasBone(comp, bone)
    local ok, index = pcall(function() return comp:GetBoneIndex(fname(bone)) end)
    return ok and type(index) == "number" and index >= 0
end

-- the rig's upper arm helper bones back on the upper arm; returns the arm bones' world transforms
local rigHelpers = { address = nil, present = false }
local function fixRigArms()
    local rig = ik.getCurrentMesh(1)
    if not isAlive(rig) then return nil end
    local address = addressOf(rig)
    if rigHelpers.address ~= address then
        rigHelpers = { address = address, present = hasBone(rig, UPPER_ARMS[1][1][2]) and hasBone(rig, UPPER_ARMS[2][1][2]) }
    end
    local arms = {}
    for i, arm in ipairs(UPPER_ARMS) do
        arms[i] = {}
        for j, pair in ipairs(arm) do
            local t = rig:GetBoneTransformByName(fname(pair[1]), EBoneSpaces.WorldSpace)
            arms[i][j] = t
            if rigHelpers.present then rig:SetBoneTransformByName(fname(pair[2]), t, EBoneSpaces.WorldSpace) end
        end
    end
    return arms
end

-- clavicle at x, y, z, turned so that it points at the upper arm joint (a shoulder pushed forward / raised)
local function placeClavicle(part, i, x, y, z, target)
    local bone = CLAVICLES[i]
    local c, a = part.ref[bone], part.ref[UPPER_ARMS[i][1][1]]
    local ux, uy, uz = a.x - c.x, a.y - c.y, a.z - c.z
    local vx, vy, vz = target.X - x, target.Y - y, target.Z - z
    local lu, lv = math.sqrt(ux * ux + uy * uy + uz * uz), math.sqrt(vx * vx + vy * vy + vz * vz)
    if lu < 1 or lv < 1 then place(part.comp, bone, c, x, y, z) return end
    local nx, ny, nz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
    local sine = math.sqrt(nx * nx + ny * ny + nz * nz)
    if sine < 0.0001 * lu * lv then place(part.comp, bone, c, x, y, z) return end
    local angle = math.deg(math.atan(sine, ux * vx + uy * vy + uz * vz))
    local turn = kismet_math_library:RotatorFromAxisAndAngle(uevrUtils.vector(nx / sine, ny / sine, nz / sine), angle)
    c.t.Translation = uevrUtils.vector(0, 0, 0)
    local t = kismet_math_library:ComposeTransforms(c.t, kismet_math_library:MakeTransform(uevrUtils.vector(x, y, z), turn, uevrUtils.vector(1, 1, 1)))
    part.comp:SetBoneTransformByName(fname(bone), t, EBoneSpaces.ComponentSpace)
end

local function fixLegHelpers(comp, source)
    for _, leg in ipairs(LOWER_LEGS) do
        local mine = comp:GetBoneTransformByName(fname(leg[1]), EBoneSpaces.ComponentSpace).Translation
        local theirs = source:GetSocketTransform(fname(leg[1]), RTS_COMPONENT).Translation
        local dx, dy, dz = mine.X - theirs.X, mine.Y - theirs.Y, mine.Z - theirs.Z
        for i = 2, #leg do
            local t = source:GetSocketTransform(fname(leg[i]), RTS_COMPONENT)
            local p = t.Translation
            t.Translation = uevrUtils.vector(p.X + dx, p.Y + dy, p.Z + dz)
            comp:SetBoneTransformByName(fname(leg[i]), t, EBoneSpaces.ComponentSpace)
        end
    end
    for _, pair in ipairs(THIGHS) do
        comp:SetBoneTransformByName(fname(pair[2]), comp:GetBoneTransformByName(fname(pair[1]), EBoneSpaces.ComponentSpace), EBoneSpaces.ComponentSpace)
    end
end

local tinyScale = nil
local function posePart(part, source, floorZ, forward, up, arms, root)
    local comp, ref = part.comp, part.ref
    local l, r = rigShoulders[1], rigShoulders[2]
    local refL, refR = ref[CLAVICLES[1]], ref[CLAVICLES[2]]
    -- component origin: on the floor, with the reference shoulders under the rig's
    local ox = (l.x + r.x) / 2 - (refL.x + refR.x) / 2 + forward
    local oy = (l.y + r.y) / 2 - (refL.y + refR.y) / 2
    if part.ox == nil or math.abs(part.ox - ox) + math.abs(part.oy - oy) + math.abs(part.oz - floorZ) > 0.02 then
        comp:K2_SetRelativeLocation(uevrUtils.vector(ox, oy, floorZ), false, reusable_hit_result, false)
        part.ox, part.oy, part.oz = ox, oy, floorZ
    end

    comp:CopyPoseFromSkeletalComponent(source)

    -- pelvis: height + rotation of the animation (crouch, steps), but always over the same spot
    local pelvis = source:GetSocketTransform(fname(PELVIS), RTS_COMPONENT)
    local pelvisZ = pelvis.Translation.Z
    pelvis.Translation = uevrUtils.vector(ref[PELVIS].x, ref[PELVIS].y, pelvisZ)
    comp:SetBoneTransformByName(fname(PELVIS), pelvis, EBoneSpaces.ComponentSpace)

    -- spine: upright, spread between the pelvis and the rig's shoulder height
    local chestZ = (l.z + r.z) / 2 - floorZ - ((refL.z + refR.z) / 2 - ref[CHEST].z) + up
    local refLength = ref[CHEST].z - ref[PELVIS].z
    for _, bone in ipairs(SPINE) do
        local b = ref[bone]
        place(comp, bone, b, b.x, b.y, pelvisZ + (b.z - ref[PELVIS].z) / refLength * (chestZ - pelvisZ))
    end
    local loc, yaw = root:K2_GetComponentLocation(), math.rad(root:K2_GetComponentRotation().Yaw)
    local c, s = math.cos(yaw), math.sin(yaw)
    for i, bone in ipairs(CLAVICLES) do
        local p = arms[i][1].Translation
        local dx, dy = p.X - loc.X, p.Y - loc.Y
        placeClavicle(part, i, ref[bone].x, rigShoulders[i].y - oy, rigShoulders[i].z - floorZ + up,
            { X = dx * c + dy * s - ox, Y = -dx * s + dy * c - oy, Z = p.Z - loc.Z - floorZ })
        for j, pair in ipairs(UPPER_ARMS[i]) do comp:SetBoneTransformByName(fname(pair[1]), arms[i][j], EBoneSpaces.WorldSpace) end
    end

    if tinyScale == nil then tinyScale = uevrUtils.vector(0.001, 0.001, 0.001) end
    for _, bone in ipairs(HIDDEN_BONES) do comp:SetBoneScaleByName(fname(bone), tinyScale, EBoneSpaces.ComponentSpace) end
    -- after the forearms: these are their children
    for i, arm in ipairs(UPPER_ARMS) do
        for j, pair in ipairs(arm) do comp:SetBoneTransformByName(fname(pair[2]), arms[i][j], EBoneSpaces.WorldSpace) end
    end
    fixLegHelpers(comp, source)
end

local function setVisible(visible)
    if body.visible == visible then return end
    body.visible = visible
    for _, part in ipairs(body.parts or {}) do
        pcall(function() part.comp:SetVisibility(visible, false) end)
    end
end

local function release(source)
    destroyParts()
    if source ~= nil and body.tickOption ~= nil and addressOf(source) == body.source then
        pcall(function() source.VisibilityBasedAnimTickOption = body.tickOption end)
    end
    body.source, body.signature, body.tickOption = nil, nil, nil
    rigShoulders = nil
end

local errorShown = nil
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    local ok, err = pcall(function()
        local pawn, source = getSource()
        local arms = nil
        if source ~= nil and _G.getHandsMode ~= nil and _G.getHandsMode() == HANDS_MODE_IK then arms = fixRigArms() end
        if source == nil or not isWanted(pawn) then
            if body.source ~= nil then release(source) end
            setStatus("off")
            return
        end

        local now = os.clock()
        if body.source ~= nil and body.source ~= addressOf(source) then release(nil) end -- new pawn
        if now >= nextCheck and now >= nextBuild then
            nextCheck = now + CHECK_S
            local children, signature = readChildren(source)
            if signature ~= body.signature then
                if body.tickOption == nil then
                    body.tickOption = source.VisibilityBasedAnimTickOption
                    source.VisibilityBasedAnimTickOption = ALWAYS_TICK_POSE_AND_REFRESH_BONES -- it is never rendered itself
                end
                build(pawn, source, children, signature)
            end
        end
        if body.parts == nil or now < body.builtAt + SETTLE_S then return end

        for _, part in ipairs(body.parts) do
            if not isAlive(part.comp) then body.parts, body.signature, body.visible = nil, nil, false return end
            if part.ref == nil and not readReference(part) then return end
        end

        if rigIsAway() then setVisible(false) setStatus("hidden (interaction / cutscene / menu)") return end
        local root = pawn.RootComponent
        readRigShoulders(root)
        if rigShoulders == nil or arms == nil then return end
        local floorZ = source:K2_GetComponentLocation().Z - root:K2_GetComponentLocation().Z
        local forward, up = num("ikb_body_forward", 0), num("ikb_body_up", 0)
        for _, part in ipairs(body.parts) do posePart(part, source, floorZ, forward, up, arms, root) end
        setVisible(true)
        setStatus("shown (" .. body.parts[1].name .. ")")
    end)
    if not ok and errorShown ~= tostring(err) then
        errorShown = tostring(err)
        print("[ik body] ERROR " .. errorShown)
        configui.setLabel("ikb_status", "Body: ERROR " .. errorShown)
    end
end, TICK_PRIORITY)

uevrUtils.registerPreLevelChangeCallback(function()
    -- the level takes the pawn, its mesh and the copies' owner actors with it
    body = { parts = nil, source = nil, signature = nil, builtAt = 0, visible = false, tickOption = nil }
    rigShoulders = nil
end)

uevr.sdk.callbacks.on_script_reset(function()
    local _, source = getSource()
    release(source)
end)
