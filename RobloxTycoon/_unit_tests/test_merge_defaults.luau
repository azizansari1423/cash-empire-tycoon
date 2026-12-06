-- test_merge_defaults.luau — 26 assertions covering DataManagerCore.mergeWithDefaults
-- MW-01 through MW-14b

local DataManagerCore = require("../src/ServerScripts/DataManagerCore")

local passed = 0
local failed = 0

local function checkEq(label, actual, expected)
	if actual == expected then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		print("[FAIL] " .. label
			.. " — expected: " .. tostring(expected)
			.. " | got: " .. tostring(actual))
		failed = failed + 1
	end
end

local function checkNeq(label, a, b)
	if a ~= b then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		print("[FAIL] " .. label .. " — expected distinct references, got same object")
		failed = failed + 1
	end
end

local function check(label, condition)
	if condition then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		print("[FAIL] " .. label)
		failed = failed + 1
	end
end

print("--- mergeWithDefaults ---")

-- MW-01: saved value overrides default for a top-level key
local result01 = DataManagerCore.mergeWithDefaults({ Cash = 500 })
checkEq("MW-01: saved Cash overrides default of 0", result01.Cash, 500)

-- MW-02: key absent from savedData gets default value
local result02 = DataManagerCore.mergeWithDefaults({ Cash = 100 })
checkEq("MW-02: TotalEarned absent from saved — filled from defaults", result02.TotalEarned, 0)

-- MW-03: empty savedData — all defaults present
local result03 = DataManagerCore.mergeWithDefaults({})
local defaults03 = DataManagerCore.makeDefaultData()
checkEq("MW-03a: Cash defaulted (empty saved)",               result03.Cash,               defaults03.Cash)
checkEq("MW-03b: PrestigeMultiplier defaulted (empty saved)", result03.PrestigeMultiplier, defaults03.PrestigeMultiplier)
checkEq("MW-03c: Gamepasses.VIP defaulted (empty saved)",     result03.Gamepasses.VIP,     defaults03.Gamepasses.VIP)

-- MW-04: nested saved table key overrides nested default key
local result04 = DataManagerCore.mergeWithDefaults({ Gamepasses = { VIP = true } })
checkEq("MW-04: Gamepasses.VIP saved true overrides false default", result04.Gamepasses.VIP, true)

-- MW-05: nested saved table missing key — sibling keeps default
local result05 = DataManagerCore.mergeWithDefaults({ Gamepasses = { VIP = true } })
checkEq("MW-05: Gamepasses.AutoCollect keeps false default when only VIP saved", result05.Gamepasses.AutoCollect, false)

-- MW-06: nested table key missing from savedData entirely — all defaults preserved
local result06 = DataManagerCore.mergeWithDefaults({ Cash = 200 })
checkEq("MW-06a: Gamepasses.VIP default preserved when Gamepasses absent from saved",          result06.Gamepasses.VIP,            false)
checkEq("MW-06b: Gamepasses.DoublePrestige default preserved when Gamepasses absent from saved", result06.Gamepasses.DoublePrestige, false)

-- MW-07: unknown key in savedData is preserved (no silent data loss)
local result07 = DataManagerCore.mergeWithDefaults({ FutureKey = "new_feature" })
checkEq("MW-07: unknown key from savedData is preserved", result07.FutureKey, "new_feature")

-- MW-08: result is a new table (not an alias of savedData or DEFAULT_DATA)
local saved08 = { Cash = 100 }
local result08 = DataManagerCore.mergeWithDefaults(saved08)
checkNeq("MW-08a: result is not same object as savedData",    result08, saved08)
-- Verify independence: mutating savedData does not affect result08
saved08.Cash = 9999
checkEq("MW-08b: post-merge mutation of savedData does not affect result", result08.Cash, 100)

-- MW-09: result Gamepasses is a new table (not aliased from savedData or defaults)
local saved09 = { Gamepasses = { VIP = true } }
local result09 = DataManagerCore.mergeWithDefaults(saved09)
checkNeq("MW-09: result.Gamepasses is not same object as savedData.Gamepasses", result09.Gamepasses, saved09.Gamepasses)

-- MW-10: _session is stripped (BC-01)
local saved10 = { Cash = 100, _session = { jobId = "srv1", token = "tok1", since = 12345, released = false } }
local result10 = DataManagerCore.mergeWithDefaults(saved10)
checkEq("MW-10a: _session stripped from merged result",          result10["_session"], nil)
checkEq("MW-10b: Cash still present after _session stripping",   result10.Cash,        100)

-- MW-11: _session stripped even when value is nil-equivalent (empty table)
local result11 = DataManagerCore.mergeWithDefaults({ _session = {} })
checkEq("MW-11: _session empty table still stripped", result11["_session"], nil)

-- MW-12: full saved record (all keys present) — savedData wins for every key
local fullSaved = {
	Cash = 500, TotalEarned = 1000, PrestigeLevel = 2, PrestigeMultiplier = 3,
	StarterPackClaimed = true, GroupBonusClaimed = true,
	UnlockedUpgrades = {1, 2, 3},
	RedeemedCodes = { TESTCODE = true },
	Gamepasses = { VIP = true, AutoCollect = true, StarterPack = false, DoublePrestige = true },
}
local result12 = DataManagerCore.mergeWithDefaults(fullSaved)
checkEq("MW-12a: Cash from saved",               result12.Cash,               500)
checkEq("MW-12b: TotalEarned from saved",         result12.TotalEarned,        1000)
checkEq("MW-12c: PrestigeMultiplier from saved",  result12.PrestigeMultiplier, 3)
checkEq("MW-12d: Gamepasses.VIP from saved",      result12.Gamepasses.VIP,     true)
checkEq("MW-12e: Gamepasses.AutoCollect from saved", result12.Gamepasses.AutoCollect, true)

-- MW-13: reconciliation — missing keys from savedData filled from defaults.
-- Uses makeDefaultData() as oracle; test does not duplicate DEFAULT_DATA constants.
-- Demonstrates the generic mechanism: any key absent from savedData but present
-- in DEFAULT_DATA appears in the result. The same code path handles future
-- DEFAULT_DATA additions without changes to mergeWithDefaults.
local sparse13   = { Cash = 200, Gamepasses = { VIP = true } }
local result13   = DataManagerCore.mergeWithDefaults(sparse13)
local defaults13 = DataManagerCore.makeDefaultData()

checkEq("MW-13a: TotalEarned filled from defaults (generic mechanism)",
	result13.TotalEarned, defaults13.TotalEarned)
checkEq("MW-13b: Gamepasses.AutoCollect filled from defaults (generic mechanism)",
	result13.Gamepasses.AutoCollect, defaults13.Gamepasses.AutoCollect)
checkEq("MW-13c: PrestigeMultiplier filled from defaults (generic mechanism)",
	result13.PrestigeMultiplier, defaults13.PrestigeMultiplier)

-- MW-14: boolean false in savedData is preserved (not elided as "absent")
local result14a = DataManagerCore.mergeWithDefaults({ StarterPackClaimed = false })
checkEq("MW-14a: boolean false in savedData not treated as nil",
	result14a.StarterPackClaimed, false)
local result14b = DataManagerCore.mergeWithDefaults({ Gamepasses = { VIP = false } })
checkEq("MW-14b: Gamepasses.VIP = false in savedData preserved",
	result14b.Gamepasses.VIP, false)

local function run()
	return passed, failed
end

return { run = run }
