-- =============================================================================
-- RP-T-11: deepCopy correctness
-- Stage 1 Validation — TEMPORARY TEST SCRIPT
-- DELETE after execution. Do NOT sync to production data model.
-- This file is in RobloxTycoon/_stage1_tests/ which is NOT in default.project.json.
-- =============================================================================
--
-- HOW TO RUN:
--   Run in the same blank isolated place as T-stage1-01 (Method A).
--   This test reads PlayerDataManager.Source and runs in-memory assertions.
--   It makes no DataStore calls and has no DataStore exposure risk of its own.
--
--   1. Use the blank isolated place with PlayerDataManager in ServerStorage.
--   2. Right-click ServerScriptService → Insert Object → Script.
--      Rename it "_Stage1Test_RP_T_11".
--      Paste the full contents of this file.
--   3. Click Run. Click View → Output. Read results. Click Stop.
--   4. DELETE "_Stage1Test_RP_T_11" from Explorer. Do NOT save.
--
-- =========================================================================
-- WHAT THIS TEST DOES AND DOES NOT PROVE
-- =========================================================================
--
-- deepCopy is a module-local function (not on the returned module table).
-- require() cannot reach it. This test CANNOT call the production function.
--
-- Part 1 — SUPPLEMENTARY SOURCE EVIDENCE:
--   Attempts to read PlayerDataManager.Source and search for 7 key text
--   fragments. Script.Source is [PluginSecurity] in Roblox; this check is
--   likely unavailable in Studio Play/Run mode. If unavailable, Part 1 is
--   skipped and Part 2 runs independently.
--
--   If Part 1 succeeds, it provides supplementary evidence that the production
--   function's key fragments match the replicated copy. It does not prove
--   semantic equivalence. Fragment checks are file-wide substring searches;
--   they are not scoped to the deepCopy function body.
--
--   Part 1 results are SUPPLEMENTARY ONLY. They do not affect Part 2's
--   classification as a logic test.
--
-- Part 2 — LOGIC TEST ON REPLICATED IMPLEMENTATION:
--   Runs 18 assertions against a local copy of deepCopy transcribed verbatim
--   from PlayerDataManager.lua lines 51–61. The replicated function is NOT
--   the production function.
--
--   These 18 assertions establish that the transcribed copy behaves correctly.
--   They do not prove the production function is correct. They serve as a
--   reference test: if the production function were directly testable, these
--   are the assertions that must pass.
--
--   If Part 1 source fragments matched: results are evidence the production
--   function is likely correct (not proof; not direct testing).
--   If Part 1 was unavailable or skipped: results apply only to the replicated
--   copy. Manually verify PlayerDataManager.lua lines 51–61 match the
--   replicated function below before treating results as production evidence.
--
-- Part 1 divergence gate:
--   If Part 1 is available AND detects that a fragment is absent from the
--   production source, Part 2 is BLOCKED. A passing Part 2 on a stale
--   replicated copy that no longer matches production would be misleading.
--   Divergence must be resolved (update the replicated copy) before Part 2
--   results carry any evidential weight for production.
-- =============================================================================

local ServerStorage = game:GetService("ServerStorage")

local passed  = 0
local failed  = 0
local blocked = false

local function check(label, condition)
	if condition then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		warn("[FAIL] " .. label)
		failed = failed + 1
	end
end

local function checkEq(label, actual, expected)
	if actual == expected then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		warn("[FAIL] " .. label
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
		warn("[FAIL] " .. label .. " — expected distinct table references, got same object")
		failed = failed + 1
	end
end

-- =============================================================================
-- PART 1: SUPPLEMENTARY SOURCE EVIDENCE
-- Expected outcome: UNAVAILABLE in Studio Play/Run mode (PluginSecurity).
-- If available: 7 file-wide substring fragment checks. Supplementary only.
-- If unavailable: Part 2 runs independently as a pure logic test.
-- =============================================================================
print("--- RP-T-11 Part 1: Supplementary source evidence ---")
print("  Script.Source is [PluginSecurity] in Roblox.")
print("  This section is LIKELY UNAVAILABLE in Studio Play/Run mode.")
print("  Its availability does not affect Part 2 classification.")

-- Fragments: 7 key substrings. The critical one is 'copy[k] = deepCopy(v)' —
-- the only location of this exact string in the production file. The others
-- are corroborating. All are file-wide matches; none are function-scoped.
local SOURCE_FRAGMENTS = {
	{ id = "signature",  text = 'local function deepCopy(original)' },
	{ id = "new-table",  text = 'local copy = {}'                   },
	{ id = "iteration",  text = 'for k, v in pairs(original) do'    },
	{ id = "type-check", text = 'type(v) == "table"'                },
	{ id = "recursive",  text = 'copy[k] = deepCopy(v)'             }, -- unambiguous
	{ id = "value-copy", text = 'copy[k] = v'                       },
	{ id = "return",     text = 'return copy'                        },
}

local sourceChecked  = false  -- true if Source was readable
local sourceMatched  = false  -- true if all 7 fragments found

local sourceOk, sourceErr = pcall(function()
	local pdmScript = ServerStorage:WaitForChild("PlayerDataManager", 10)
	local source    = pdmScript.Source
	if not source or #source == 0 then
		error("Source returned empty — PluginSecurity restriction")
	end
	sourceChecked = true
	print("  Source accessible (" .. #source .. " chars). Running fragment checks.")

	local allPresent = true
	for _, fragment in ipairs(SOURCE_FRAGMENTS) do
		local found = source:find(fragment.text, 1, true) ~= nil
		if found then
			print("  [PASS] fragment-" .. fragment.id)
			passed = passed + 1
		else
			warn("  [FAIL] fragment-" .. fragment.id .. " — not found in production source")
			warn("         Missing: " .. fragment.text)
			failed     = failed + 1
			allPresent = false
		end
	end

	if allPresent then
		sourceMatched = true
		print("  All 7 fragments matched. SUPPLEMENTARY EVIDENCE: production fragments")
		print("  match the replicated copy. Does not prove semantic equivalence.")
	else
		warn("  DIVERGENCE: One or more fragments absent from production source.")
		warn("  Production deepCopy may have changed. Update the replicated copy in")
		warn("  Part 2 before treating Part 2 results as production evidence.")
		blocked = true
	end
end)

if not sourceOk then
	print("  Part 1 unavailable: " .. tostring(sourceErr))
	print("  Likely cause: Script.Source is [PluginSecurity].")
	print("  Part 2 runs as a LOGIC TEST ON REPLICATED IMPLEMENTATION only.")
end

-- =============================================================================
-- PART 2: LOGIC TEST — REPLICATED IMPLEMENTATION (18 assertions)
-- =============================================================================
-- *** THIS TESTS A LOCAL REPLICATED COPY. NOT THE PRODUCTION FUNCTION. ***
--
-- Transcribed verbatim from PlayerDataManager.lua lines 51–61.
-- A passing result proves this copy is correct.
-- It does not prove the production function is correct.
--
-- Relationship to Part 1:
--   Source available + fragments matched → results are EVIDENCE for production.
--   Source unavailable                  → results are LOGIC TEST ONLY.
--   Divergence detected                 → Part 2 SKIPPED (results would mislead).
-- =============================================================================
print("")
print("--- RP-T-11 Part 2: Logic test — replicated implementation ---")
if sourceChecked then
	if sourceMatched then
		print("  Source fragments matched. Part 2 results are EVIDENCE for production.")
		print("  CLASSIFICATION: Supplementary evidence available.")
	else
		-- blocked = true already set
	end
else
	print("  Source unavailable. CLASSIFICATION: LOGIC TEST ON REPLICATED COPY ONLY.")
	print("  Results do not validate the production implementation.")
end

if blocked then
	warn("RP-T-11 Part 2: SKIPPED — production source divergence detected.")
	warn("  Update the replicated function below to match the current production source,")
	warn("  then re-run. Part 2 results on a stale copy are not meaningful.")
else

-- =====================================================================
-- REPLICATED COPY — verbatim from PlayerDataManager.lua lines 51–61
-- NOT THE PRODUCTION FUNCTION.
-- If the production implementation changes, this copy must be updated
-- before Part 2 results carry evidential weight.
-- =====================================================================
local function deepCopy(original)
	local copy = {}
	for k, v in pairs(original) do
		if type(v) == "table" then
			copy[k] = deepCopy(v)
		else
			copy[k] = v
		end
	end
	return copy
end
-- =====================================================================

-- Precondition (from acceptance criteria)
local original = {
	Cash             = 100,
	UnlockedUpgrades = {1, 2, 3},
	RedeemedCodes    = {["CODE_A"] = true},
	Gamepasses       = {PremiumSpeed = true},
}
local copy = deepCopy(original)

-- Mutation per acceptance criteria
original.UnlockedUpgrades[1]     = 999
original.RedeemedCodes["CODE_B"] = true

-- Primitive value unaffected by later mutation
checkEq("RP-T-11-A: copy.Cash == 100 (primitive, unaffected by mutation)",
	copy.Cash, 100)

-- Nested-table independence after original mutation
checkEq("RP-T-11-B: copy.UnlockedUpgrades[1] == 1 (not 999 — no aliasing)",
	copy.UnlockedUpgrades[1], 1)
checkEq("RP-T-11-C: copy.RedeemedCodes[CODE_B] == nil (post-copy mutation not visible)",
	copy.RedeemedCodes["CODE_B"], nil)
checkEq("RP-T-11-D: copy.RedeemedCodes[CODE_A] == true (pre-copy key preserved)",
	copy.RedeemedCodes["CODE_A"], true)
checkEq("RP-T-11-E: copy.Gamepasses.PremiumSpeed == true",
	copy.Gamepasses.PremiumSpeed, true)

-- Distinct table references
checkNeq("RP-T-11-F: root tables are distinct",             copy,                   original)
checkNeq("RP-T-11-G: UnlockedUpgrades tables are distinct", copy.UnlockedUpgrades,  original.UnlockedUpgrades)
checkNeq("RP-T-11-H: RedeemedCodes tables are distinct",    copy.RedeemedCodes,     original.RedeemedCodes)
checkNeq("RP-T-11-I: Gamepasses tables are distinct",       copy.Gamepasses,        original.Gamepasses)

-- Reverse mutation: mutating copy does not affect original
local orig2 = { Cash = 50, Nested = { Value = 42 } }
local copy2 = deepCopy(orig2)
copy2.Cash         = 999
copy2.Nested.Value = 0
checkEq("RP-T-11-J: original.Cash unaffected by copy mutation",         orig2.Cash,         50)
checkEq("RP-T-11-K: original.Nested.Value unaffected by copy mutation", orig2.Nested.Value, 42)

-- Three levels of nesting
local deep      = { a = { b = { c = { d = 7 } } } }
local deepCopy2 = deepCopy(deep)
deep.a.b.c.d = 99
checkEq("RP-T-11-L: 3-level — innermost value unaffected",    deepCopy2.a.b.c.d, 7)
checkNeq("RP-T-11-M: 3-level — innermost tables distinct",    deepCopy2.a.b.c, deep.a.b.c)
checkNeq("RP-T-11-N: 3-level — mid-level tables distinct",    deepCopy2.a.b,   deep.a.b)
checkNeq("RP-T-11-O: 3-level — top-level tables distinct",    deepCopy2.a,     deep.a)

-- Full DEFAULT_DATA shape
local shape = {
	Cash = 0, TotalEarned = 0, PrestigeLevel = 0, PrestigeMultiplier = 1,
	UnlockedUpgrades = {}, StarterPackClaimed = false,
	RedeemedCodes = {}, GroupBonusClaimed = false,
	Gamepasses = { VIP=false, AutoCollect=false, StarterPack=false, DoublePrestige=false },
}
local shapeCopy = deepCopy(shape)
shape.Gamepasses.VIP      = true
shape.UnlockedUpgrades[1] = 99
checkEq("RP-T-11-P: DEFAULT_DATA shape — Gamepasses.VIP not aliased",
	shapeCopy.Gamepasses.VIP, false)
checkEq("RP-T-11-Q: DEFAULT_DATA shape — UnlockedUpgrades not aliased",
	shapeCopy.UnlockedUpgrades[1], nil)
checkNeq("RP-T-11-R: DEFAULT_DATA shape — Gamepasses tables distinct",
	shapeCopy.Gamepasses, shape.Gamepasses)

end -- if not blocked

-- =============================================================================
-- SUMMARY
-- =============================================================================
print("--------------------------------------")
local part2Count = blocked and 0 or 18
local fragCount  = sourceChecked and 7 or 0
print(string.format("RP-T-11 TOTAL: %d passed, %d failed", passed, failed))
if sourceChecked then
	print(string.format("  Fragment checks (Part 1): %d of 7", fragCount - failed))
end
print(string.format("  Logic assertions (Part 2): %d of %d", part2Count - math.max(0, failed - fragCount), part2Count))

if blocked then
	warn("RP-T-11: BLOCKED — production source divergence. Resolve before re-running.")
elseif failed == 0 then
	print("RP-T-11: PASS")
	if not sourceChecked then
		print("  CLASSIFICATION: LOGIC TEST ON REPLICATED COPY.")
		print("  18 assertions confirm the replicated function is correct.")
		print("  Source fragments unavailable; production implementation not directly validated.")
		print("  Manually verify PlayerDataManager.lua lines 51–61 match the replicated")
		print("  function in this file before treating these results as production evidence.")
	else
		print("  CLASSIFICATION: Source fragments matched + 18 logic assertions passed.")
		print("  Results are SUPPLEMENTARY EVIDENCE for production correctness, not proof.")
	end
else
	warn(string.format("RP-T-11: FAIL — %d assertion(s) failed.", failed))
end
print("--------------------------------------")

-- =============================================================================
-- EXPECTED ASSERTION COUNTS:
--
--   Source unavailable (likely):
--     Part 1: 0 (skipped)
--     Part 2: 18 assertions
--     Total on pass: 18 passed, 0 failed
--
--   Source available:
--     Part 1: 7 fragment checks
--     Part 2: 18 assertions
--     Total on pass: 25 passed, 0 failed
--
--   Divergence detected (Part 1 available, fragment missing):
--     Part 1: N passed, 1+ failed
--     Part 2: SKIPPED (blocked)
--     Total: N passed, 1+ failed; RP-T-11: BLOCKED
-- =============================================================================
