-- DataManagerCore — pure Luau. Zero Roblox global dependencies.
-- Required by: PlayerDataManager.lua (production runtime, via WaitForChild)
--              RobloxTycoon/_unit_tests/ (Lune local test runner)
--
-- CONSTRAINT: Do not add game:GetService(), Instance, BrickColor, task,
-- or any other Roblox global to this file. Doing so breaks the local test runner.
--
-- C-3 RESOLVED (2026-11-26): Alternative 2 adopted — Token + JOB_ID compound check.
-- Session-state guards belong in PlayerDataManager.lua (the UpdateAsync callback),
-- not here. This module handles data shape only.

local DataManagerCore = {}

-- Single source of truth for default player data.
-- PlayerDataManager.lua must not define its own DEFAULT_DATA.
-- Shape excludes _session — that field belongs in the DataStore record format
-- (architecture.md §2) but is never part of game-visible player data.
local DEFAULT_DATA = {
	Cash               = 0,
	TotalEarned        = 0,
	PrestigeLevel      = 0,
	PrestigeMultiplier = 1,
	UnlockedUpgrades   = {},
	StarterPackClaimed = false,
	RedeemedCodes      = {},
	GroupBonusClaimed  = false,
	PendingCash        = 0,
	ProcessedReceipts  = {},
	Gamepasses         = {
		VIP            = false,
		AutoCollect    = false,
		StarterPack    = false,
		DoublePrestige = false,
	},
}

-- Recursively copies a table, producing an independent clone.
-- Primitives are copied by value. Tables are recursively cloned.
-- Does not handle metatables, userdata, or cyclic references.
function DataManagerCore.deepCopy(original)
	local copy = {}
	for k, v in pairs(original) do
		if type(v) == "table" then
			copy[k] = DataManagerCore.deepCopy(v)
		else
			copy[k] = v
		end
	end
	return copy
end

-- Returns a fresh deep copy of DEFAULT_DATA.
-- Every call returns an independent table; no aliasing between callers.
function DataManagerCore.makeDefaultData()
	return DataManagerCore.deepCopy(DEFAULT_DATA)
end

-- Reconciles savedData (from DataStore GetAsync) against DEFAULT_DATA.
-- Returns a new merged table where:
--   • All DEFAULT_DATA keys are present (new keys appear for existing players)
--   • savedData values override defaults for matching keys
--   • For nested tables in both: key-by-key merge (savedData wins per key)
--   • _session stripped unconditionally (BC-01: architecture.md §2 requirement)
--
-- BC-01: _session is never exposed to game logic. Stage 2 UpdateAsync callbacks
-- read _session from the `current` DataStore record parameter, not from loadedData.
function DataManagerCore.mergeWithDefaults(savedData)
	local merged = DataManagerCore.deepCopy(DEFAULT_DATA)
	for k, v in pairs(savedData) do
		if k == "_session" then
			-- BC-01: strip session metadata; never expose to game logic
		elseif type(v) == "table" and type(merged[k]) == "table" then
			for k2, v2 in pairs(v) do
				merged[k][k2] = v2
			end
		else
			merged[k] = v
		end
	end
	return merged
end

return DataManagerCore
