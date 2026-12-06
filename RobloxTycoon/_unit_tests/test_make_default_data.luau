-- test_make_default_data.luau — 19 assertions covering DataManagerCore.makeDefaultData
-- MD-01 through MD-19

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

print("--- makeDefaultData ---")

local d = DataManagerCore.makeDefaultData()

-- MD-01 through MD-10: correct default values
checkEq("MD-01: Cash == 0",               d.Cash,               0)
checkEq("MD-02: TotalEarned == 0",        d.TotalEarned,        0)
checkEq("MD-03: PrestigeLevel == 0",      d.PrestigeLevel,      0)
checkEq("MD-04: PrestigeMultiplier == 1", d.PrestigeMultiplier, 1)
checkEq("MD-05: StarterPackClaimed == false", d.StarterPackClaimed, false)
checkEq("MD-06: GroupBonusClaimed == false",  d.GroupBonusClaimed,  false)
checkEq("MD-07: Gamepasses.VIP == false",           d.Gamepasses.VIP,            false)
checkEq("MD-08: Gamepasses.AutoCollect == false",   d.Gamepasses.AutoCollect,    false)
checkEq("MD-09: Gamepasses.StarterPack == false",   d.Gamepasses.StarterPack,    false)
checkEq("MD-10: Gamepasses.DoublePrestige == false", d.Gamepasses.DoublePrestige, false)

-- MD-11 through MD-13: collection fields are present and empty
check("MD-11: UnlockedUpgrades is a table",   type(d.UnlockedUpgrades)   == "table")
check("MD-12: RedeemedCodes is a table",      type(d.RedeemedCodes)      == "table")
check("MD-13: Gamepasses is a table",         type(d.Gamepasses)         == "table")
checkEq("MD-13a: PendingCash == 0",           d.PendingCash,             0)
check("MD-13b: ProcessedReceipts is a table", type(d.ProcessedReceipts)  == "table")

-- MD-14: UnlockedUpgrades starts empty (#0)
checkEq("MD-14: UnlockedUpgrades is empty", #d.UnlockedUpgrades, 0)

-- MD-15: each call returns an independent table
local d2 = DataManagerCore.makeDefaultData()
checkNeq("MD-15: successive calls return distinct tables", d, d2)

-- MD-16: mutating one result does not affect another
local d3 = DataManagerCore.makeDefaultData()
local d4 = DataManagerCore.makeDefaultData()
d3.Cash = 9999
d3.Gamepasses.VIP = true
checkEq("MD-16a: d4.Cash unaffected by d3 mutation", d4.Cash, 0)
checkEq("MD-16b: d4.Gamepasses.VIP unaffected by d3 mutation", d4.Gamepasses.VIP, false)

-- MD-17: Gamepasses table is a distinct object per call
local d5 = DataManagerCore.makeDefaultData()
local d6 = DataManagerCore.makeDefaultData()
checkNeq("MD-17: Gamepasses tables are distinct across calls", d5.Gamepasses, d6.Gamepasses)

-- MD-18: no _session key present
checkEq("MD-18: _session is not present in default data", d["_session"], nil)

-- MD-19: no extra top-level keys beyond the 11 expected
local expected_keys = {
	Cash=true, TotalEarned=true, PrestigeLevel=true, PrestigeMultiplier=true,
	UnlockedUpgrades=true, StarterPackClaimed=true, RedeemedCodes=true,
	GroupBonusClaimed=true, Gamepasses=true, PendingCash=true, ProcessedReceipts=true,
}
local d7 = DataManagerCore.makeDefaultData()
local extra = {}
for k in pairs(d7) do
	if not expected_keys[k] then
		table.insert(extra, tostring(k))
	end
end
check("MD-19: no unexpected top-level keys in default data (got: "
	.. (#extra == 0 and "none" or table.concat(extra, ", ")) .. ")",
	#extra == 0)

local function run()
	return passed, failed
end

return { run = run }
