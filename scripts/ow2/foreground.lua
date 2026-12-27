-- Shared by weaponhook.lua (gun, VR hands) and left_gadget.lua (left-hand props).
local M = {}

-- The Outer Worlds 2 renders its first-person meshes (FPVMesh arms, FPV weapon mesh) through a
-- dedicated "foreground" pass (PrimitiveComponent.bForeground, SetForeground()). That pass breaks
-- the AFW render method in UEVR, so BOTH the VR hand copies and the attached weapon mesh (plus its
-- child mod meshes) must be kept OUT of it: bForeground = false, at all times. The game re-flags its
-- weapon mesh on equip/visual changes, so this is enforced from the post-tick loop below, not only
-- at creation. Only the setter is called when the flag is actually true, so the steady-state cost
-- is a handful of property reads per frame.
function M.clear(component, includeChildren)
    if component == nil then return end
    pcall(function() -- includes the check: reading a missing member can throw, which must not stop the caller's loop
        if component.SetForeground == nil then return end
        if component.bForeground == true then
            component:SetForeground(false)
        end
        -- The game draws the weapon mods (magazine etc.) only in its foreground pass, so once that is
        -- cleared they must be put into the main pass, or only their depth-pass silhouette remains
        -- (solid black block, seen on the pistol magazine 2026-09-26).
        if component.bRenderInMainPass == false and component.SetRenderInMainPass ~= nil then
            component:SetRenderInMainPass(true)
        end
        -- and the depth pass (a hide path that was switched off - e.g. the gun caught by the arms hide while
        -- parented to FPVMesh - would otherwise leave it drawing without depth)
        if component.bRenderInDepthPass == false and component.SetRenderInDepthPass ~= nil then
            component:SetRenderInDepthPass(true)
        end
        if includeChildren then
            local children = component.AttachChildren
            if children ~= nil then
                for i = 1, #children do
                    M.clear(children[i], true)
                end
            end
        end
    end)
end

return M
