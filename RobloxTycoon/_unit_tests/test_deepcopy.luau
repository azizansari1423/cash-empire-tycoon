-- test_deepcopy.luau — 13 assertions covering DataManagerCore.deepCopy
-- DC-01 through DC-13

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

print("--- deepCopy ---")

-- DC-01: primitives are copied by value
local orig1 = { Cash = 100, Name = "test", Flag = true }
local copy1 = DataManagerCore.deepCopy(orig1)
orig1.Cash = 999
checkEq("DC-01: primitive mutated original does not affect copy", copy1.Cash, 100)

-- DC-02: root tables are distinct objects
local orig2 = { x = 1 }
local copy2 = DataManagerCore.deepCopy(orig2)
checkNeq("DC-02: root tables are distinct", copy2, orig2)

-- DC-03: nested table is deep-copied (not aliased)
local orig3 = { Nested = { Value = 42 } }
local copy3 = DataManagerCore.deepCopy(orig3)
orig3.Nested.Value = 999
checkEq("DC-03: nested table value unaffected by original mutation", copy3.Nested.Value, 42)

-- DC-04: nested table references are distinct
local orig4 = { Nested = { Value = 1 } }
local copy4 = DataManagerCore.deepCopy(orig4)
checkNeq("DC-04: nested table references are distinct", copy4.Nested, orig4.Nested)

-- DC-05: reverse mutation — copy mutation does not affect original
local orig5 = { Cash = 50, Sub = { Val = 10 } }
local copy5 = DataManagerCore.deepCopy(orig5)
copy5.Cash = 999
copy5.Sub.Val = 999
checkEq("DC-05a: original.Cash unaffected by copy mutation", orig5.Cash, 50)
checkEq("DC-05b: original.Sub.Val unaffected by copy mutation", orig5.Sub.Val, 10)

-- DC-06: 3-level deep nesting
local orig6 = { a = { b = { c = { d = 7 } } } }
local copy6 = DataManagerCore.deepCopy(orig6)
orig6.a.b.c.d = 99
checkEq("DC-06: 3-level — innermost value unaffected", copy6.a.b.c.d, 7)
checkNeq("DC-07: 3-level — innermost tables distinct", copy6.a.b.c, orig6.a.b.c)
checkNeq("DC-08: 3-level — mid-level tables distinct",  copy6.a.b,  orig6.a.b)
checkNeq("DC-09: 3-level — top-level tables distinct",  copy6.a,    orig6.a)

-- DC-10: empty table produces empty table (not nil)
local orig10 = {}
local copy10 = DataManagerCore.deepCopy(orig10)
check("DC-10: empty table copies to table (not nil)", type(copy10) == "table")

-- DC-11: array-style table values copied correctly
local orig11 = { Items = {10, 20, 30} }
local copy11 = DataManagerCore.deepCopy(orig11)
orig11.Items[1] = 999
checkEq("DC-11: array element unaffected by original mutation", copy11.Items[1], 10)

-- DC-12: boolean false is copied correctly (not elided)
local orig12 = { Active = false }
local copy12 = DataManagerCore.deepCopy(orig12)
checkEq("DC-12: boolean false value preserved", copy12.Active, false)

-- DC-13: DEFAULT_DATA shape fully copied
local shape = {
	Cash = 0, TotalEarned = 0, PrestigeLevel = 0, PrestigeMultiplier = 1,
	UnlockedUpgrades = {}, StarterPackClaimed = false,
	RedeemedCodes = {}, GroupBonusClaimed = false,
	Gamepasses = { VIP=false, AutoCollect=false, StarterPack=false, DoublePrestige=false },
}
local shapeCopy = DataManagerCore.deepCopy(shape)
shape.Gamepasses.VIP = true
shape.UnlockedUpgrades[1] = 99
checkEq("DC-13a: DEFAULT_DATA shape — Gamepasses.VIP not aliased", shapeCopy.Gamepasses.VIP, false)
checkEq("DC-13b: DEFAULT_DATA shape — UnlockedUpgrades not aliased", shapeCopy.UnlockedUpgrades[1], nil)

local function run()
	return passed, failed
end

return { run = run }
