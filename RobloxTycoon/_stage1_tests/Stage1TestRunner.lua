-- =============================================================================
-- Stage1TestRunner.lua
-- Single-entry automated harness for Stage 1 validation
-- Cash Empire Tycoon — temporary test infrastructure
-- DELETE after execution. Do NOT sync to production data model.
-- This file is in RobloxTycoon/_stage1_tests/ which is NOT in default.project.json.
-- =============================================================================
--
-- WHAT THIS FILE DOES:
--   Executes all three Stage 1 tests in sequence:
--     1. T-stage1-01 — Module initialization (15 assertions)
--     2. RP-T-11     — deepCopy correctness  (18 logic assertions + optional Part 1)
--     3. T-guid-failure-isolated — require() error propagation (4 assertions)
--
--   Each test runs as a local function with its own counters. A failure in one
--   test does not affect the other tests' counts. All three always run to
--   completion (or early abort where the original logic requires it).
--
-- PRESERVED LIMITATIONS:
--   * RP-T-11 Part 2 tests a REPLICATED function, not the production deepCopy.
--     Results are labelled accordingly and do not prove production correctness
--     unless Part 1 source-fragment verification also passes.
--   * T-guid-failure-isolated validates generic ModuleScript require-error
--     propagation, NOT an actual HttpService:GenerateGUID(false) failure.
--   * T-stage1-01 retains its production-consumer isolation check.
--
-- =========================================================================
-- REQUIRED PLACE CONTENTS — blank isolated place only
-- =========================================================================
--
--   ServerStorage
--     └── PlayerDataManager          [ModuleScript]
--           Source: full contents of
--           RobloxTycoon/src/ServerScripts/PlayerDataManager.lua
--     └── _Stage1Test_ErrorModule    [ModuleScript — MUST be created in edit mode]
--           Source: exactly the following two lines:
--
--             error("_Stage1Test_ErrorModule: intentional load failure")
--             return {}
--
--   ServerScriptService
--     └── Stage1TestRunner           [Script — this file]
--
--   Nothing else in ServerStorage or ServerScriptService.
--   No TycoonManager. No LeaderboardServer. No other ModuleScripts or Scripts.
--
-- SETUP STEPS:
--   1. Studio → File → New (blank baseplate place).
--      Keep the live Cash Empire Tycoon tab open and unchanged.
--   2. In the new blank place Explorer:
--      a. Right-click ServerStorage → Insert Object → ModuleScript.
--         Rename: PlayerDataManager
--         Paste: full contents of PlayerDataManager.lua
--      b. Right-click ServerStorage → Insert Object → ModuleScript.
--         Rename: _Stage1Test_ErrorModule
--         Open script editor → replace all contents with:
--           error("_Stage1Test_ErrorModule: intentional load failure")
--           return {}
--      c. Right-click ServerScriptService → Insert Object → Script.
--         Rename: Stage1TestRunner
--         Paste: full contents of this file.
--   3. Click Run (not Play Solo).
--   4. View → Output. Read results.
--   5. Click Stop.
--   6. Do NOT save this place.
--
-- DATASTORE WRITE SAFETY:
--   GetDataStore creates a handle only; no network request at handle creation.
--   RunService.Heartbeat:Connect(function() end) — fires every frame; body is
--     empty (a no-op comment in the production source). No DataStore access.
--   autoSaveLoop waits 60 s before first tick; test completes in < 1 s.
--   PlayerRemoving never fires (no players in Run mode).
--   BindToClose fires on Stop; iterates Players:GetPlayers() = {} → no-op.
--   loadPlayer is never called; loadedData is empty; savePlayer returns
--   immediately at: if not data then return end → no SetAsync.
--   No GetAsync, SetAsync, or UpdateAsync is reachable from this test.
-- =============================================================================

local ServerStorage       = game:GetService("ServerStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local HttpService         = game:GetService("HttpService")

-- =============================================================================
-- GLOBAL ISOLATION CHECK — abort before any test if live project detected.
-- Defense in depth: runT01 also performs this check inside its own function.
-- =============================================================================
local tm = ServerScriptService:FindFirstChild("TycoonManager")
local lb = ServerScriptService:FindFirstChild("LeaderboardServer")

if tm ~= nil or lb ~= nil then
	local found = {}
	if tm ~= nil then table.insert(found, "TycoonManager") end
	if lb ~= nil then table.insert(found, "LeaderboardServer") end
	warn("Stage1TestRunner ABORT: Found in ServerScriptService: "
		.. table.concat(found, ", "))
	warn("  This runner requires a blank isolated place (Method A).")
	warn("  Live Cash Empire Tycoon project detected.")
	warn("  All Stage 1 tests: NOT EXECUTED")
	return
end

print("Stage1TestRunner: Isolation check PASSED — blank place confirmed.")
print("Stage1TestRunner: Starting Stage 1 automated validation.")
print("")

-- =============================================================================
-- ASSERTION HELPERS
-- Each test gets its own counter object; counts cannot bleed between tests.
-- =============================================================================
local function makeCounters()
	local c = { passed = 0, failed = 0 }

	function c:check(label, condition)
		if condition then
			print("[PASS] " .. label)
			self.passed = self.passed + 1
		else
			warn("[FAIL] " .. label)
			self.failed = self.failed + 1
		end
	end

	function c:checkEq(label, actual, expected)
		if actual == expected then
			print("[PASS] " .. label)
			self.passed = self.passed + 1
		else
			warn("[FAIL] " .. label
				.. " — expected: " .. tostring(expected)
				.. " | got: " .. tostring(actual))
			self.failed = self.failed + 1
		end
	end

	function c:checkNeq(label, a, b)
		if a ~= b then
			print("[PASS] " .. label)
			self.passed = self.passed + 1
		else
			warn("[FAIL] " .. label
				.. " — expected distinct table references, got same object")
			self.failed = self.failed + 1
		end
	end

	return c
end

-- =============================================================================
-- TEST 1: T-stage1-01 — Module initialization
-- Original assertions: 15 (A–O)
-- Adapted from: RobloxTycoon/_stage1_tests/T-stage1-01-module-init.lua
-- Changes: script-level globals → function-local counters via makeCounters();
--          script-level `return` → function-level `return {result}`.
--          Isolation check retained as secondary guard.
-- =============================================================================
local function runT01()
	local c = makeCounters()

	print("--- T-stage1-01: Module initialization ---")

	-- Secondary isolation check (global check already fired; this is defense in depth).
	local tm2 = ServerScriptService:FindFirstChild("TycoonManager")
	local lb2 = ServerScriptService:FindFirstChild("LeaderboardServer")
	if tm2 ~= nil or lb2 ~= nil then
		local found2 = {}
		if tm2 ~= nil then table.insert(found2, "TycoonManager") end
		if lb2 ~= nil then table.insert(found2, "LeaderboardServer") end
		warn("T-stage1-01 ABORT: Found in ServerScriptService: "
			.. table.concat(found2, ", "))
		warn("T-stage1-01: ABORT — no automated checks executed.")
		return { passed = 0, failed = 0, status = "ABORT" }
	end

	print("T-stage1-01 ISOLATION: TycoonManager — not found. OK.")
	print("T-stage1-01 ISOLATION: LeaderboardServer — not found. OK.")
	print("T-stage1-01 ISOLATION: Check passed — blank place confirmed.")
	print("")

	-- Sub-check 1: Module loads without error.
	-- Requiring PlayerDataManager registers permanent handlers (no-ops in blank place).
	local ok, result = pcall(function()
		return require(ServerStorage:WaitForChild("PlayerDataManager", 10))
	end)

	c:check("T-stage1-01-A: PlayerDataManager loads without error (pcall ok == true)", ok)

	if not ok then
		warn("T-stage1-01: Module failed to load: " .. tostring(result))
		warn("T-stage1-01: BLOCKED — cannot continue. Check Output for the error.")
		return { passed = c.passed, failed = c.failed, status = "FAIL", blocked = true }
	end

	local PlayerDataManager = result

	-- Sub-check 2: Returns a table.
	c:check("T-stage1-01-B: Module returns a table (not nil)", type(PlayerDataManager) == "table")

	-- Sub-check 3: Stage 1 public API.
	c:check("T-stage1-01-C: loadPlayer is a function",   type(PlayerDataManager.loadPlayer)  == "function")
	c:check("T-stage1-01-D: savePlayer is a function",   type(PlayerDataManager.savePlayer)  == "function")
	c:check("T-stage1-01-E: getData is a function",      type(PlayerDataManager.getData)     == "function")
	c:check("T-stage1-01-F: addCash is a function",      type(PlayerDataManager.addCash)     == "function")
	c:check("T-stage1-01-G: spendCash is a function",    type(PlayerDataManager.spendCash)   == "function")

	-- Sub-check 4: Stage 2 not exposed.
	c:check("T-stage1-01-H: acquireSession not exposed",   PlayerDataManager.acquireSession   == nil)
	c:check("T-stage1-01-I: releaseSession not exposed",   PlayerDataManager.releaseSession   == nil)
	c:check("T-stage1-01-J: refreshSession not exposed",   PlayerDataManager.refreshSession   == nil)
	c:check("T-stage1-01-K: disconnectPlayer not exposed", PlayerDataManager.disconnectPlayer == nil)

	-- Sub-check 5: GenerateGUID works. (JOB_ID uses the same call.)
	local guidOk, guidResult = pcall(function()
		return HttpService:GenerateGUID(false)
	end)

	c:check("T-stage1-01-L: HttpService:GenerateGUID(false) does not raise", guidOk)

	if guidOk then
		c:checkEq("T-stage1-01-M: GenerateGUID returns a string",
			type(guidResult), "string")
		c:checkEq("T-stage1-01-N: GenerateGUID returns a 36-char UUID",
			#guidResult, 36)
		c:check("T-stage1-01-O: UUID format matches xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
			guidResult:match(
				"^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
			) ~= nil)
	else
		warn("[FAIL] T-stage1-01-M/N/O: Skipped — GenerateGUID raised: "
			.. tostring(guidResult))
		c.failed = c.failed + 3
	end

	-- JOB_ID path information (informational).
	local jobId = game.JobId
	print("T-stage1-01 INFO: game.JobId = '" .. jobId .. "'")
	if jobId == "" then
		print("  → Studio: JOB_ID assigned via HttpService:GenerateGUID(false) (C-1 fix)")
	else
		print("  → Non-Studio: JOB_ID = game.JobId")
	end

	print("--------------------------------------")
	print(string.format("T-stage1-01 AUTOMATED: %d passed, %d failed  (expected: 15 passed, 0 failed)",
		c.passed, c.failed))

	-- Manual inspection checklist (not automated; printed for reviewer).
	print("")
	print("=== T-stage1-01 MANUAL INSPECTION (open PlayerDataManager.lua) ===")
	print("[ ] Line 6:  GetDataStore('TycoonPlayerData_v1') — only one call; handle only.")
	print("[ ] No LockStore: search 'LockStore', 'TycoonSessionLocks' — expected: zero.")
	print("[ ] Lines 22–30: exactly 9 state tables:")
	print("     playerState, sessionTokens, activeLocks, lastRefresh, loadedData,")
	print("     inFlightSaves, shuttingDown, invalidated, activePlayers")
	print("[ ] Line 18: JOB_ID — exact text:")
	print("     game.JobId ~= '' and game.JobId or HttpService:GenerateGUID(false)")
	print("[ ] No UpdateAsync calls anywhere — search 'UpdateAsync': expected zero.")
	print("[ ] loadPlayer (line 63) uses GetAsync (pre-Stage-2 implementation).")

	local status = c.failed == 0 and "PASS" or "FAIL"
	if c.failed == 0 then
		print("")
		print("T-stage1-01: AUTOMATED CHECKS PASS")
		print("Final verdict pending manual inspection checklist above.")
	else
		warn(string.format("T-stage1-01: FAIL — %d automated check(s) failed.", c.failed))
	end

	return { passed = c.passed, failed = c.failed, status = status }
end

-- =============================================================================
-- TEST 2: RP-T-11 — deepCopy correctness
-- Part 1: Supplementary source evidence (7 fragment checks; likely unavailable)
-- Part 2: 18 logic assertions against a REPLICATED function — not production
-- Adapted from: RobloxTycoon/_stage1_tests/RP-T-11-deepCopy.lua
-- Changes: script-level globals → function-local counters; `return` → result table.
-- =============================================================================
local function runRP11()
	local c       = makeCounters()
	local blocked = false

	print("--- RP-T-11: deepCopy correctness ---")

	-- ---- Part 1: Supplementary source evidence ----
	print("--- RP-T-11 Part 1: Supplementary source evidence ---")
	print("  Script.Source is [PluginSecurity] in Roblox.")
	print("  This section is LIKELY UNAVAILABLE in Studio Play/Run mode.")
	print("  Its availability does not affect Part 2 classification.")

	-- deepCopy moved from PlayerDataManager to DataManagerCore (Stage 2-6 rewrite).
	-- Fragments now target DataManagerCore.deepCopy() signature and recursive call style.
	local SOURCE_FRAGMENTS = {
		{ id = "signature",  text = "function DataManagerCore.deepCopy(original)" },
		{ id = "new-table",  text = "local copy = {}"                             },
		{ id = "iteration",  text = "for k, v in pairs(original) do"              },
		{ id = "type-check", text = 'type(v) == "table"'                          },
		{ id = "recursive",  text = "copy[k] = DataManagerCore.deepCopy(v)"       }, -- unambiguous
		{ id = "value-copy", text = "copy[k] = v"                                 },
		{ id = "return",     text = "return copy"                                  },
	}

	local sourceChecked = false
	local sourceMatched = false

	local sourceOk, sourceErr = pcall(function()
		-- deepCopy lives in DataManagerCore since the Stage 2-6 rewrite.
		local dmcScript = ServerStorage:WaitForChild("DataManagerCore", 10)
		local source    = dmcScript.Source
		if not source or #source == 0 then
			error("Source returned empty — PluginSecurity restriction")
		end
		sourceChecked = true
		print("  DataManagerCore.Source accessible (" .. #source .. " chars). Running fragment checks.")

		local allPresent = true
		for _, fragment in ipairs(SOURCE_FRAGMENTS) do
			local found = source:find(fragment.text, 1, true) ~= nil
			if found then
				print("  [PASS] fragment-" .. fragment.id)
				c.passed = c.passed + 1
			else
				warn("  [FAIL] fragment-" .. fragment.id
					.. " — not found in production source")
				warn("         Missing: " .. fragment.text)
				c.failed   = c.failed + 1
				allPresent = false
			end
		end

		if allPresent then
			sourceMatched = true
			print("  All 7 fragments matched. SUPPLEMENTARY EVIDENCE: production fragments")
			print("  match the replicated copy. Does not prove semantic equivalence.")
		else
			warn("  DIVERGENCE: One or more fragments absent from DataManagerCore source.")
			warn("  DataManagerCore.deepCopy may have changed. Update the replicated copy in")
			warn("  Part 2 before treating Part 2 results as production evidence.")
			blocked = true
		end
	end)

	if not sourceOk then
		print("  Part 1 unavailable: " .. tostring(sourceErr))
		print("  Likely cause: Script.Source is [PluginSecurity] or DataManagerCore not in ServerStorage.")
		print("  Part 2 runs as LOGIC TEST ON REPLICATED IMPLEMENTATION only.")
	end

	-- ---- Part 2: Logic test on replicated implementation ----
	print("")
	print("--- RP-T-11 Part 2: Logic test — replicated implementation ---")

	if sourceChecked then
		if sourceMatched then
			print("  Source fragments matched.")
			print("  CLASSIFICATION: Supplementary evidence available.")
		end
		-- blocked already set if divergence
	else
		print("  Source unavailable.")
		print("  CLASSIFICATION: LOGIC TEST ON REPLICATED COPY ONLY.")
		print("  Results do not validate the production implementation.")
		print("  Manually verify DataManagerCore.lua DataManagerCore.deepCopy() matches the")
		print("  replicated function below before treating results as production evidence.")
	end

	if blocked then
		warn("RP-T-11 Part 2: SKIPPED — production source divergence detected.")
		warn("  Update the replicated function below to match current production source,")
		warn("  then re-run. Part 2 results on a stale copy are not meaningful.")
	else
		-- =========================================================
		-- REPLICATED COPY — modeled after DataManagerCore.lua DataManagerCore.deepCopy().
		-- Uses local recursion (deepCopy(v)) instead of method recursion
		-- (DataManagerCore.deepCopy(v)); behavior is semantically identical.
		-- NOT THE PRODUCTION FUNCTION.
		-- If the production implementation changes, this copy must be updated
		-- before Part 2 results carry evidential weight.
		-- =========================================================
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
		-- =========================================================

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

		c:checkEq("RP-T-11-A: copy.Cash == 100 (primitive, unaffected by mutation)",
			copy.Cash, 100)
		c:checkEq("RP-T-11-B: copy.UnlockedUpgrades[1] == 1 (not 999 — no aliasing)",
			copy.UnlockedUpgrades[1], 1)
		c:checkEq("RP-T-11-C: copy.RedeemedCodes[CODE_B] == nil (post-copy mutation not visible)",
			copy.RedeemedCodes["CODE_B"], nil)
		c:checkEq("RP-T-11-D: copy.RedeemedCodes[CODE_A] == true (pre-copy key preserved)",
			copy.RedeemedCodes["CODE_A"], true)
		c:checkEq("RP-T-11-E: copy.Gamepasses.PremiumSpeed == true",
			copy.Gamepasses.PremiumSpeed, true)

		c:checkNeq("RP-T-11-F: root tables are distinct",             copy,                  original)
		c:checkNeq("RP-T-11-G: UnlockedUpgrades tables are distinct", copy.UnlockedUpgrades, original.UnlockedUpgrades)
		c:checkNeq("RP-T-11-H: RedeemedCodes tables are distinct",    copy.RedeemedCodes,    original.RedeemedCodes)
		c:checkNeq("RP-T-11-I: Gamepasses tables are distinct",       copy.Gamepasses,       original.Gamepasses)

		-- Reverse mutation: mutating copy does not affect original
		local orig2 = { Cash = 50, Nested = { Value = 42 } }
		local copy2 = deepCopy(orig2)
		copy2.Cash         = 999
		copy2.Nested.Value = 0
		c:checkEq("RP-T-11-J: original.Cash unaffected by copy mutation",
			orig2.Cash, 50)
		c:checkEq("RP-T-11-K: original.Nested.Value unaffected by copy mutation",
			orig2.Nested.Value, 42)

		-- Three levels of nesting
		local deep      = { a = { b = { c = { d = 7 } } } }
		local deepCopy2 = deepCopy(deep)
		deep.a.b.c.d = 99
		c:checkEq("RP-T-11-L: 3-level — innermost value unaffected",
			deepCopy2.a.b.c.d, 7)
		c:checkNeq("RP-T-11-M: 3-level — innermost tables distinct", deepCopy2.a.b.c, deep.a.b.c)
		c:checkNeq("RP-T-11-N: 3-level — mid-level tables distinct",  deepCopy2.a.b,  deep.a.b)
		c:checkNeq("RP-T-11-O: 3-level — top-level tables distinct",  deepCopy2.a,    deep.a)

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
		c:checkEq("RP-T-11-P: DEFAULT_DATA shape — Gamepasses.VIP not aliased",
			shapeCopy.Gamepasses.VIP, false)
		c:checkEq("RP-T-11-Q: DEFAULT_DATA shape — UnlockedUpgrades not aliased",
			shapeCopy.UnlockedUpgrades[1], nil)
		c:checkNeq("RP-T-11-R: DEFAULT_DATA shape — Gamepasses tables distinct",
			shapeCopy.Gamepasses, shape.Gamepasses)
	end -- if not blocked

	print("--------------------------------------")
	print(string.format("RP-T-11 TOTAL: %d passed, %d failed", c.passed, c.failed))

	local status
	if blocked then
		warn("RP-T-11: BLOCKED — production source divergence. Resolve before re-running.")
		status = "BLOCKED"
	elseif c.failed == 0 then
		print("RP-T-11: PASS")
		if not sourceChecked then
			print("  CLASSIFICATION: LOGIC TEST ON REPLICATED COPY.")
			print("  18 assertions confirm the replicated function is correct.")
			print("  Source fragments unavailable; production implementation not directly validated.")
		else
			print("  CLASSIFICATION: Source fragments matched + 18 logic assertions passed.")
			print("  Results are SUPPLEMENTARY EVIDENCE for production correctness, not proof.")
		end
		status = "PASS"
	else
		warn(string.format("RP-T-11: FAIL — %d assertion(s) failed.", c.failed))
		status = "FAIL"
	end

	return {
		passed        = c.passed,
		failed        = c.failed,
		status        = status,
		blocked       = blocked,
		sourceChecked = sourceChecked,
		sourceMatched = sourceMatched,
	}
end

-- =============================================================================
-- TEST 3: T-guid-failure-isolated — require() error propagation
-- Assertions: 4 (A–D)
-- Adapted from: RobloxTycoon/_stage1_tests/T-guid-failure-isolated.lua
-- Changes: script-level globals → function-local counters; `return` → result table.
-- LIMITATION: Tests generic ModuleScript error propagation. NOT an actual
-- HttpService:GenerateGUID(false) failure inside PlayerDataManager.
-- PRECONDITION: _Stage1Test_ErrorModule must be created in ServerStorage during
-- Studio edit mode (before clicking Run). Cannot be created at runtime because
-- ModuleScript.Source is [PluginSecurity].
-- =============================================================================
local function runTGuid()
	local c = makeCounters()

	print("--- T-guid-failure-isolated: require() error propagation ---")

	-- Locate pre-created error module. 5-second timeout.
	local errorModule = ServerStorage:WaitForChild("_Stage1Test_ErrorModule", 5)

	if errorModule == nil then
		warn("T-guid-failure ABORT: _Stage1Test_ErrorModule not found in ServerStorage.")
		warn("  The error fixture must be created in Studio edit mode BEFORE clicking Run.")
		warn("  Right-click ServerStorage → Insert Object → ModuleScript")
		warn("  Rename: _Stage1Test_ErrorModule")
		warn("  Source (two lines exactly):")
		warn('    error("_Stage1Test_ErrorModule: intentional load failure")')
		warn("    return {}")
		warn("T-guid-failure: ABORT — no assertions executed.")
		return { passed = 0, failed = 0, status = "NOT EXECUTED", aborted = true }
	end

	print("T-guid INFO: _Stage1Test_ErrorModule found in ServerStorage.")

	-- Test body in pcall for guaranteed cleanup.
	local bodyOk, bodyErr = pcall(function()

		-- Test A: require() propagates the module-load error.
		-- Matches pattern used by all three production consumers (bare require).
		local ok, err = pcall(function()
			return require(errorModule)
		end)

		c:check("T-guid-A: require() propagates module-load error (pcall receives ok=false)", not ok)
		-- B: Roblox may wrap the original error text in its own message
		-- ("Requested module experienced an error while loading"). Checking for
		-- the fixture's exact text is unreliable across Studio versions.
		-- Requirement: require() must fail AND return a non-empty error string.
		c:check("T-guid-B: require() error is a non-empty string (error was propagated)",
			type(err) == "string" and #err > 0)

		if not ok then
			print("T-guid INFO: Propagated error message:")
			print("  " .. tostring(err))
		end

		-- Test C: re-require raises the cached error (Roblox caches failed requires).
		-- Simulates what happens inside a bare-require consumer like TycoonManager.
		local callerOk = pcall(function()
			local _ = require(errorModule)
		end)

		c:check("T-guid-C: bare require() causes the caller to abort (pcall catches it)", not callerOk)

	end) -- end body pcall

	-- Guaranteed cleanup — unconditional; first statement after body pcall closes.
	-- Destroy() on an Instance is not PluginSecurity restricted.
	errorModule:Destroy()
	print("T-guid INFO: _Stage1Test_ErrorModule destroyed.")

	-- Test D: Verify the module is gone from ServerStorage.
	local stillExists = ServerStorage:FindFirstChild("_Stage1Test_ErrorModule") ~= nil
	c:check("T-guid-D: _Stage1Test_ErrorModule not present in ServerStorage after Destroy()",
		not stillExists)

	if not bodyOk then
		warn("T-guid-failure: Unexpected body error (cleanup was performed): "
			.. tostring(bodyErr))
		warn("  Assertions A, B, C may not have run. See output above.")
		c.failed = c.failed + 1
	end

	print("")
	print("=== T-guid-failure ARCHITECTURE CONSEQUENCE ===")
	print("Static analysis confirms all three consumers use bare require():")
	print("  TycoonManager.server.lua:7      — no pcall")
	print("  LeaderboardServer.server.lua:7  — no pcall")
	print("  ShopHandler.lua:7               — no pcall")
	if bodyOk and c.failed == 0 then
		print("Runtime test (T-guid-A/B/C): EXECUTED.")
		print("  require() propagates module-load errors to bare callers.")
		print("  If GenerateGUID raises at PlayerDataManager.lua:18, all three consumers")
		print("  abort. No PlayerAdded, PlayerRemoving, autoSaveLoop, or BindToClose")
		print("  handlers are registered. The server becomes non-functional.")
	else
		print("Runtime test (T-guid-A/B/C): NOT FULLY EXECUTED.")
		print("  See failures or body error above.")
	end
	print("NOTE: This test validates GENERIC ModuleScript require-error propagation,")
	print("  NOT an actual HttpService:GenerateGUID(false) failure inside PlayerDataManager.")

	print("--------------------------------------")
	print(string.format("T-guid-failure TOTAL: %d passed, %d failed  (expected: 4 passed, 0 failed)",
		c.passed, c.failed))

	local status = c.failed == 0 and "PASS" or "FAIL"
	if c.failed == 0 then
		print("T-guid-failure: PASS")
		print("  Architecture validation: EXECUTED — runtime error propagation confirmed.")
	else
		warn(string.format("T-guid-failure: FAIL (%d check(s) failed or body error)",
			c.failed))
	end

	return { passed = c.passed, failed = c.failed, status = status }
end

-- =============================================================================
-- MAIN EXECUTION
-- Each test is wrapped in an outer pcall to prevent one test's unexpected crash
-- from silently blocking the others. A crash adds 1 to that test's failed count
-- and continues to the next test.
-- =============================================================================
local SEP = string.rep("=", 60)
local totalPassed = 0
local totalFailed = 0
local allResults  = {}

-- ---- Test 1 ----
print(SEP)
local ok1, r1 = pcall(runT01)
if not ok1 then
	warn("Stage1TestRunner: Unexpected crash in runT01: " .. tostring(r1))
	r1 = { passed = 0, failed = 1, status = "ERROR" }
end
allResults[1] = { name = "T-stage1-01", result = r1 }
totalPassed   = totalPassed + r1.passed
totalFailed   = totalFailed + r1.failed

-- ---- Test 2 ----
print(SEP)
local ok2, r2 = pcall(runRP11)
if not ok2 then
	warn("Stage1TestRunner: Unexpected crash in runRP11: " .. tostring(r2))
	r2 = { passed = 0, failed = 1, status = "ERROR" }
end
allResults[2] = { name = "RP-T-11", result = r2 }
totalPassed   = totalPassed + r2.passed
totalFailed   = totalFailed + r2.failed

-- ---- Test 3 ----
print(SEP)
local ok3, r3 = pcall(runTGuid)
if not ok3 then
	warn("Stage1TestRunner: Unexpected crash in runTGuid: " .. tostring(r3))
	r3 = { passed = 0, failed = 1, status = "ERROR" }
end
allResults[3] = { name = "T-guid-failure-isolated", result = r3 }
totalPassed   = totalPassed + r3.passed
totalFailed   = totalFailed + r3.failed

-- =============================================================================
-- FINAL SUMMARY
-- =============================================================================
print(SEP)
print("STAGE 1 TEST RUNNER — FINAL SUMMARY")
print(SEP)
for _, entry in ipairs(allResults) do
	local r    = entry.result
	local line = string.format("  %-30s  %-12s  (%d passed, %d failed)",
		entry.name, r.status, r.passed, r.failed)
	if r.status == "PASS" then
		print(line)
	else
		warn(line)
	end
end
print(string.rep("-", 60))
print(string.format("  TOTAL: %d passed, %d failed", totalPassed, totalFailed))
print("")

-- Overall verdict
local allPass = r1.status == "PASS"
	and r2.status == "PASS"
	and r3.status == "PASS"

if r3.status == "NOT EXECUTED" then
	warn("Stage 1 verdict: INCOMPLETE")
	warn("  T-guid-failure-isolated did not execute.")
	warn("  Create _Stage1Test_ErrorModule in ServerStorage in edit mode and re-run.")
	if r2.status == "BLOCKED" then
		warn("  Additionally: RP-T-11 was BLOCKED due to production source divergence.")
		warn("  Update the replicated deepCopy in runRP11 to match PlayerDataManager.lua lines 51–61.")
	end
elseif r2.status == "BLOCKED" then
	warn("Stage 1 verdict: INCOMPLETE")
	warn("  RP-T-11 was BLOCKED due to production source divergence.")
	warn("  Update the replicated deepCopy in runRP11 to match PlayerDataManager.lua lines 51–61.")
elseif allPass then
	print("Stage 1 verdict: PASS (pending manual inspection checklist from T-stage1-01)")
	print("  Runtime assertion counts:")
	print(string.format("    T-stage1-01:            %d / 15 assertions passed", r1.passed))
	if r2.sourceChecked then
		print(string.format("    RP-T-11 (Part 1 + 2):   %d / 25 assertions passed", r2.passed))
	else
		print(string.format("    RP-T-11 (Part 2 only):  %d / 18 assertions passed", r2.passed))
		print("    RP-T-11 Part 1: Source unavailable (PluginSecurity — expected)")
	end
	print(string.format("    T-guid-failure-isolated: %d / 4  assertions passed", r3.passed))
else
	warn("Stage 1 verdict: INCOMPLETE — see failures above")
end

print(SEP)

-- =============================================================================
-- EXPECTED ASSERTION COUNTS (blank place, all setup correct):
--
--   T-stage1-01:             15 passed, 0 failed
--   RP-T-11 (Part 1 likely unavailable):
--     Source check skipped — 0 fragment assertions
--     Part 2 logic:          18 passed, 0 failed
--   T-guid-failure-isolated:  4 passed, 0 failed
--   TOTAL (Part 1 unavailable): 37 passed, 0 failed
--   TOTAL (Part 1 available):   44 passed, 0 failed
--
-- EXPECTED STAGE 1 VERDICT ON PASS:
--   "Stage 1 verdict: PASS (pending manual inspection checklist from T-stage1-01)"
-- =============================================================================
