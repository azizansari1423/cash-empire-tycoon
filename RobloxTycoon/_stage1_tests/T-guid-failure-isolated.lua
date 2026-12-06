-- =============================================================================
-- T-guid-failure-isolated: GenerateGUID module-load failure path
-- Stage 1 Validation — TEMPORARY TEST SCRIPT
-- DELETE after execution. Do NOT sync to production data model.
-- This file is in RobloxTycoon/_stage1_tests/ which is NOT in default.project.json.
-- =============================================================================
--
-- PURPOSE:
--   Verifies that a bare require() propagates a module-load error — confirming
--   the architecture behavior: if GenerateGUID raises at PlayerDataManager.lua
--   line 18 during module load, all three consumers (TycoonManager, LeaderboardServer,
--   ShopHandler) receive that error from their bare require() calls and abort.
--
--   This test does NOT touch PlayerDataManager.lua. It requires a small
--   pre-created test fixture (see SETUP below) and verifies that require()
--   propagates the fixture's load error to its caller.
--
-- =========================================================================
-- SETUP — REQUIRED BEFORE CLICKING RUN
-- =========================================================================
--
-- This test does NOT set .Source at runtime. ModuleScript.Source is
-- [PluginSecurity] in Roblox; a game Script cannot write it. Instead, the
-- error module must be created in Studio EDIT MODE (before clicking Run).
--
-- Step 1: Create the error fixture (edit mode, before Run):
--   a. In Studio Explorer, expand ServerStorage.
--   b. Right-click ServerStorage → Insert Object → ModuleScript.
--   c. Rename it exactly: _Stage1Test_ErrorModule
--   d. Double-click _Stage1Test_ErrorModule to open the script editor.
--   e. Replace all contents with EXACTLY the following two lines:
--
--        error("_Stage1Test_ErrorModule: intentional load failure")
--        return {}
--
--   f. Close the editor. Do NOT click Run yet.
--
-- Step 2: Create the test script:
--   a. Right-click ServerScriptService → Insert Object → Script.
--   b. Rename it: _Stage1Test_GuidFailure
--   c. Paste the full contents of this file into the script editor.
--
-- Step 3: Confirm place contents:
--   The blank isolated place should contain (at minimum):
--     ServerStorage
--       └── _Stage1Test_ErrorModule  [ModuleScript — created in Step 1]
--   ServerScriptService
--       └── _Stage1Test_GuidFailure  [Script — this file]
--   No TycoonManager. No LeaderboardServer. No production consumers.
--   (PlayerDataManager may also be present if running T-stage1-01 in the same
--   place. That is acceptable; this test does not require or touch it.)
--
-- Step 4: Click Run. Read Output. Click Stop.
--
-- Step 5: DELETE both _Stage1Test_GuidFailure AND _Stage1Test_ErrorModule
--   from Explorer. Do NOT save the place file.
--
-- =========================================================================
-- CLEANUP GUARANTEE
-- =========================================================================
--
-- _Stage1Test_ErrorModule is a pre-created instance in ServerStorage.
-- The runtime Script calls errorModule:Destroy() unconditionally after the
-- test body pcall. Destroy() is not PluginSecurity restricted.
--
-- Scenario A — Module not found (Step 1 skipped):
--   WaitForChild times out, returns nil. Script aborts via early return.
--   Nothing to destroy. No cleanup needed.
--
-- Scenario B — Assertion fails:
--   check() calls warn() only; never raises. Body pcall completes normally.
--   errorModule:Destroy() runs. Test D verifies cleanup.
--
-- Scenario C — Unexpected body error:
--   Body pcall catches it. errorModule:Destroy() runs. Test D runs. Error reported.
--
-- Scenario D — Studio force-stop mid-run:
--   All cleanup is bypassed. Delete _Stage1Test_ErrorModule manually from
--   Explorer under ServerStorage if this occurs.
-- =============================================================================

local ServerStorage = game:GetService("ServerStorage")

local passed = 0
local failed = 0

local function check(label, condition)
	if condition then
		print("[PASS] " .. label)
		passed = passed + 1
	else
		warn("[FAIL] " .. label)
		failed = failed + 1
	end
end

print("--- T-guid-failure: GenerateGUID module-load failure path ---")

-- =============================================================================
-- LOCATE PRE-CREATED ERROR MODULE
-- WaitForChild with 5-second timeout. If not found, abort with setup instructions.
-- =============================================================================
local errorModule = ServerStorage:WaitForChild("_Stage1Test_ErrorModule", 5)

if errorModule == nil then
	warn("T-guid-failure ABORT: _Stage1Test_ErrorModule not found in ServerStorage.")
	warn("  The error fixture must be created in Studio edit mode BEFORE clicking Run.")
	warn("  See SETUP instructions in this script's header.")
	warn("T-guid-failure: ABORT — no assertions executed.")
	return
end

print("T-guid INFO: _Stage1Test_ErrorModule found in ServerStorage.")

-- =============================================================================
-- TEST BODY — wrapped in pcall for guaranteed cleanup
-- If anything unexpected raises, Destroy() still runs after the pcall.
-- =============================================================================
local bodyOk, bodyErr = pcall(function()

	-- Test A: require() propagates the module-load error
	-- This matches the pattern used by all three production consumers:
	--   TycoonManager.server.lua:7      require(ServerStorage:WaitForChild("PlayerDataManager"))
	--   LeaderboardServer.server.lua:7  require(ServerStorage:WaitForChild("PlayerDataManager"))
	--   ShopHandler.lua:7               require(ServerStorage:WaitForChild("PlayerDataManager"))
	-- None wraps require in pcall.
	local ok, err = pcall(function()
		return require(errorModule)
	end)

	check("T-guid-A: require() propagates module-load error (pcall receives ok=false)", not ok)
	check("T-guid-B: error message contains the fixture's error text",
		type(err) == "string"
		and err:find("intentional load failure", 1, true) ~= nil)

	if not ok then
		print("T-guid INFO: Propagated error message:")
		print("  " .. tostring(err))
	end

	-- Test C: a bare require() inside a caller (no pcall) causes the caller to abort.
	-- This simulates what happens inside TycoonManager line 7: the bare require
	-- raises, the caller function exits, and execution stops for that script.
	-- Roblox caches failed require results; re-require raises the cached error.
	local callerOk = pcall(function()
		local _ = require(errorModule)  -- re-raises the cached load error
	end)

	check("T-guid-C: bare require() causes the caller to abort (pcall catches it)",
		not callerOk)

end) -- end body pcall

-- =============================================================================
-- GUARANTEED CLEANUP — unconditional; first statement after body pcall closes.
-- Destroy() on an Instance is not PluginSecurity restricted.
-- errorModule exists regardless of whether the body succeeded or failed.
-- =============================================================================
errorModule:Destroy()
print("T-guid INFO: _Stage1Test_ErrorModule destroyed.")

-- =============================================================================
-- Test D: Verify the module is gone from ServerStorage.
-- =============================================================================
local stillExists = ServerStorage:FindFirstChild("_Stage1Test_ErrorModule") ~= nil
check("T-guid-D: _Stage1Test_ErrorModule not present in ServerStorage after Destroy()",
	not stillExists)

-- =============================================================================
-- Report any unexpected body error (after cleanup is confirmed).
-- =============================================================================
if not bodyOk then
	warn("T-guid-failure: Unexpected body error (cleanup was performed): "
		.. tostring(bodyErr))
	warn("  Assertions A, B, C may not have run. See output above.")
	failed = failed + 1
end

-- =============================================================================
-- Architecture consequence summary
-- =============================================================================
print("")
print("=== T-guid-failure ARCHITECTURE CONSEQUENCE ===")
print("")
print("Static analysis confirms all three consumers use bare require():")
print("  TycoonManager.server.lua:7      — no pcall")
print("  LeaderboardServer.server.lua:7  — no pcall")
print("  ShopHandler.lua:7               — no pcall")
print("")
if bodyOk and passed >= 3 then
	print("Runtime test (T-guid-A/B/C): EXECUTED.")
	print("  require() propagates module-load errors to bare callers.")
	print("  If GenerateGUID raises at PlayerDataManager.lua:18, all three consumers")
	print("  abort. No PlayerAdded, PlayerRemoving, autoSaveLoop, or BindToClose")
	print("  handlers are registered. The server becomes non-functional.")
else
	print("Runtime test (T-guid-A/B/C): NOT FULLY EXECUTED.")
	print("  See failures or body error above.")
end
print("")
print("NOTE: 'correct failure mode' (replacement-implementation-plan.md) means")
print("data-ownership correctness is preserved — not that the server degrades safely.")

-- =============================================================================
-- SUMMARY
-- =============================================================================
print("--------------------------------------")
print(string.format("T-guid-failure TOTAL: %d passed, %d failed  (expected: 4 passed, 0 failed)",
	passed, failed))
if failed == 0 then
	print("T-guid-failure: PASS")
	print("  Architecture validation: EXECUTED — runtime error propagation confirmed.")
else
	warn(string.format("T-guid-failure: FAIL (%d check(s) failed or body error)", failed))
end
print("--------------------------------------")

-- =============================================================================
-- EXPECTED ASSERTION COUNT: 4 (A, B, C, D)
--
-- EXPECTED PASS OUTPUT:
--
--   T-guid INFO: _Stage1Test_ErrorModule found in ServerStorage.
--   [PASS] T-guid-A: require() propagates module-load error (pcall receives ok=false)
--   [PASS] T-guid-B: error message contains the fixture's error text
--   T-guid INFO: Propagated error message:
--     ServerStorage._Stage1Test_ErrorModule:1: _Stage1Test_ErrorModule: intentional load failure
--   [PASS] T-guid-C: bare require() causes the caller to abort (pcall catches it)
--   T-guid INFO: _Stage1Test_ErrorModule destroyed.
--   [PASS] T-guid-D: _Stage1Test_ErrorModule not present in ServerStorage after Destroy()
--   Runtime test (T-guid-A/B/C): EXECUTED.
--   T-guid-failure TOTAL: 4 passed, 0 failed  (expected: 4 passed, 0 failed)
--   T-guid-failure: PASS
--
-- EXPECTED OUTPUT IF FIXTURE NOT CREATED (Step 1 skipped):
--
--   T-guid-failure ABORT: _Stage1Test_ErrorModule not found in ServerStorage.
--   T-guid-failure: ABORT — no assertions executed.
--
-- EXPECTED OUTPUT IF FIXTURE ERROR TEXT IS WRONG (B fails):
--
--   [FAIL] T-guid-B: error message contains the fixture's error text
--   The fixture source must contain exactly:
--     error("_Stage1Test_ErrorModule: intentional load failure")
-- =============================================================================
