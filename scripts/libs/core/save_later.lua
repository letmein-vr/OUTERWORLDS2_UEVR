--[[ save_later.lua - writes settings files at a moment nobody can notice (2026-12-27).
	Writing a JSON file stops the game thread (OW2, measured: 267 KB = 10 ms, 68 KB = 3.5 ms; one weapon swap wrote
	several = a 100+ ms hitch). Callers ask for a save; it runs while the game is paused, the UEVR menu is open or there
	is no pawn (loading), before a level change, at a script reset, and at the latest after maxWait seconds.
	One file per check, so several waiting files never add up in one frame.

		local saveLater = require("libs/core/save_later")
		saveLater.request("two_handed", function() json.dump_file(...) end)      -- same key again = still one save
		saveLater.request("big_file", saveFunction, 600)                         -- wait up to 600 s (default 120)
]]
local M = {}

local DEFAULT_MAX_WAIT_S = 120
local CHECK_S = 0.1
local MIN_GAP_S = 1.0 -- same file: at most once a second (a slider being dragged with the menu open)

local pending = {}    -- key -> { fn, since, maxWait }
local lastSave = {}   -- key -> os.clock()
local nextCheck = 0
local levelHooked = false

function M.request(key, fn, maxWait)
	local p = pending[key]
	if p == nil then
		pending[key] = { fn = fn, since = os.clock(), maxWait = maxWait or DEFAULT_MAX_WAIT_S }
	else
		p.fn = fn
	end
end

local function run(key)
	local p = pending[key]
	pending[key] = nil
	lastSave[key] = os.clock()
	local ok, err = pcall(p.fn)
	if not ok then pcall(function() uevr.params.functions.log_error("[save_later] " .. tostring(key) .. ": " .. tostring(err)) end) end
end

-- writes one waiting file now (before something reads that file again)
function M.flushKey(key)
	if pending[key] ~= nil then run(key) end
end

function M.flush()
	local keys = {}
	for key in pairs(pending) do keys[#keys + 1] = key end
	for _, key in ipairs(keys) do run(key) end
end

local function isQuietMoment()
	if uevr.params.functions.is_drawing_ui() then return true end
	if uevr.api:get_local_pawn(0) == nil then return true end
	return require("libs/uevr_utils").isGamePaused() == true
end

uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
	if next(pending) == nil then return end
	local now = os.clock()
	if now < nextCheck then return end
	nextCheck = now + CHECK_S
	if not levelHooked then
		levelHooked = true
		require("libs/uevr_utils").registerPreLevelChangeCallback(function() M.flush() end)
	end
	local ok, quiet = pcall(isQuietMoment)
	quiet = ok and quiet
	for key, p in pairs(pending) do
		if (quiet and now - (lastSave[key] or -100) >= MIN_GAP_S) or now - p.since > p.maxWait then
			run(key)
			return
		end
	end
end)

uevr.sdk.callbacks.on_script_reset(function() M.flush() end)

return M
