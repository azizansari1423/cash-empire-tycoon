-- =============================================================================
-- T-stage1-01: Module initialization
-- Stage 1 Validation — TEMPORARY TEST SCRIPT
-- DELETE after execution. Do NOT sync to production data model.
-- This file is in RobloxTycoon/_stage1_tests/ which is NOT in default.project.json.
-- =============================================================================
--
-- =========================================================================
-- APPROVED EXECUTION METHOD: BLANK ISOLATED PLACE ONLY (Method A)
-- =========================================================================
--
-- This test must not be run in the live CashEmpireTycoon project.
-- Method B (disabling consumers in the live project) is not approved until
-- every PDM consumer has been identified and verified. Use Method A only.
--
-- WHY THE LIVE PROJECT IS UNSAFE:
--   TycoonManager and LeaderboardServer are in ServerScriptService and start
--   automatically in parallel with this Script. By the time this Script's
--   first line executes, they may have already required PlayerDataManager and
--   registered permanent server-session handlers:
--     - task.spawn(autoSaveLoop)        fires every 60 s; calls savePlayer → SetAsync
--     - Players.PlayerRemoving:Connect  calls savePlayer → SetAsync on disconnect
--     - game:BindToClose                calls savePlayer → SetAsync for all players on Stop
--   In Play Solo, TycoonManager's PlayerAdded also calls loadPlayer → GetAsync.
--   No runtime guard can reverse handler registrations that have already occurred.
--
-- =========================================================================
-- METHOD A — BLANK ISOLATED PLACE (required)
-- =========================================================================
--
-- Required place contents — exactly the following, nothing else:
--
--   ServerStorage
--     └── PlayerDataManager  [ModuleScript]
--           Source: full contents of
--           RobloxTycoon/src/ServerScripts/PlayerDataManager.lua
--
--   ServerScriptService
--     └── _Stage1Test_T_stage1_01  [Script]
--           Source: full contents of this file
--
-- Nothing else. No TycoonManager. No LeaderboardServer. No MapBuilder.
-- No VehicleSystem. No StarterPlayerScripts. No other ModuleScripts.
--
-- Setup steps:
--   1. Studio → File → New (blank baseplate place).
--   2. Explorer → right-click ServerStorage → Insert Object → ModuleScript.
--      Rename it exactly: PlayerDataManager
--      Open RobloxTycoon/src/ServerScripts/PlayerDataManager.lua in a text
--      editor. Copy the entire file contents into the ModuleScript's Source
--      property (click the Source field in Properties, or use the script editor).
--   3. Explorer → right-click ServerScriptService → Insert Object → Script.
--      Rename it: _Stage1Test_T_stage1_01
--      Paste the full contents of this file into the Script's Source.
--   4. Verify: no other scripts exist in ServerScriptService.
--      Verify: no other ModuleScripts or Scripts exist in ServerStorage
--              except PlayerDataManager.
--   5. Click Run (not Play Solo).
--   6. Click View → Output. Read results.
--   7. Click Stop.
--   8. Discard this place. Do NOT save it.
--
-- =========================================================================
-- DATASTORE WRITE SAFETY CONFIRMATION
-- =========================================================================
--
-- In a blank place with Run mode (no players) and no production lifecycle
-- consumers, production DataStore writes cannot occur. Here is why:
--
--   GetDataStore("TycoonPlayerData_v1")     — creates a handle only; no network
--                                             request at handle creation time
--
--   task.spawn(autoSaveLoop)               — waits 60 seconds before first tick;
--                                             iterates Players:GetPlayers() = {} → no-op;
--                                             test completes in < 1 second
--
--   Players.PlayerRemoving:Connect         — no players → event never fires
--
--   game:BindToClose                       — fires on Stop; iterates
--                                             Players:GetPlayers() = {} → no-op
--
--   loadPlayer (line 63)                   — never called by this test;
--                                             loadedData[userId] remains nil for all users
--
--   savePlayer (line 89)                   — never called directly by this test;
--                                             if called by BindToClose, it immediately
--                                             returns at: if not data then return end
--                                             because loadedData is empty → no SetAsync
--
-- No GetAsync, SetAsync, or UpdateAsync calls are reachable from this test.
--
-- =========================================================================
-- ISOLATION VERIFICATION (automated)
-- =========================================================================
-- The script checks that TycoonManager and LeaderboardServer are absent from
-- ServerScriptService. In a correct blank place they will not exist. If either
-- is found (present for any reason, enabled or disabled), the script aborts
-- before requiring PlayerDataManager.
-- =============================================================================

local ServerStorage       = game:GetService("ServerStorage")
local HttpService         = game:GetService("HttpService")
local ServerScriptService = game:GetService("ServerScriptService")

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

-- =============================================================================
-- ISOLATION CHECK
-- In a correct blank place, TycoonManager and LeaderboardServer are absent.
-- FindFirstChild returns nil for both → check passes.
-- If either is found (live project, or partial setup), abort immediately.
-- A script being Disabled is not considered sufficient isolation; Method B is
-- not approved. Any presence of these scripts triggers abort.
-- =============================================================================
print("--- T-stage1-01 isolation check ---")

local tm = ServerScriptService:FindFirstChild("TycoonManager")
local lb = ServerScriptService:FindFirstChild("LeaderboardServer")

if tm ~= nil or lb ~= nil then
	local found = {}
	if tm ~= nil then table.insert(found, "TycoonManager") end
	if lb ~= nil then table.insert(found, "LeaderboardServer") end
	warn("T-stage1-01 ABORT: Found in ServerScriptService: " .. table.concat(found, ", "))
	warn("  This test requires a blank isolated place (Method A).")
	warn("  The blank place must contain only PlayerDataManager in ServerStorage")
	warn("  and this test Script in ServerScriptService. Nothing else.")
	warn("  See setup steps in the script header.")
	warn("T-stage1-01: ABORT — no automated checks executed.")
	return
end

print("T-stage1-01 ISOLATION: TycoonManager — not found. OK.")
print("T-stage1-01 ISOLATION: LeaderboardServer — not found. OK.")
print("T-stage1-01 ISOLATION: Check passed — blank place confirmed.")
print("")
print("--- T-stage1-01: Module initialization ---")

-- =============================================================================
-- SUB-CHECK 1: Module loads without error
-- =============================================================================
-- Requiring PlayerDataManager registers these permanent handlers:
--   task.spawn(autoSaveLoop)       — first tick after 60 s; iterates empty Players → no-op
--   Players.PlayerRemoving:Connect — no players → never fires
--   game:BindToClose               — fires on Stop; iterates empty Players → no-op
-- GetDataStore("TycoonPlayerData_v1") creates a reference handle only; no network.
-- =============================================================================
local ok, result = pcall(function()
	return require(ServerStorage:WaitForChild("PlayerDataManager", 10))
end)

check("T-stage1-01-A: PlayerDataManager loads without error (pcall ok == true)", ok)

if not ok then
	warn("T-stage1-01: Module failed to load: " .. tostring(result))
	warn("T-stage1-01: BLOCKED — cannot continue. Check Output for the error.")
	warn("T-stage1-01: FAIL")
	return
end

local PlayerDataManager = result

-- =============================================================================
-- SUB-CHECK 2: Module returns a table
-- =============================================================================
check("T-stage1-01-B: Module returns a table (not nil)", type(PlayerDataManager) == "table")

-- =============================================================================
-- SUB-CHECK 3: Expected public API present (Stage 1 functions)
-- =============================================================================
check("T-stage1-01-C: loadPlayer is a function",  type(PlayerDataManager.loadPlayer)  == "function")
check("T-stage1-01-D: savePlayer is a function",  type(PlayerDataManager.savePlayer)  == "function")
check("T-stage1-01-E: getData is a function",     type(PlayerDataManager.getData)     == "function")
check("T-stage1-01-F: addCash is a function",     type(PlayerDataManager.addCash)     == "function")
check("T-stage1-01-G: spendCash is a function",   type(PlayerDataManager.spendCash)   == "function")

-- =============================================================================
-- SUB-CHECK 4: Stage 2 methods not exposed
-- =============================================================================
check("T-stage1-01-H: acquireSession not exposed", PlayerDataManager.acquireSession  == nil)
check("T-stage1-01-I: releaseSession not exposed", PlayerDataManager.releaseSession  == nil)
check("T-stage1-01-J: refreshSession not exposed", PlayerDataManager.refreshSession  == nil)
check("T-stage1-01-K: disconnectPlayer not exposed", PlayerDataManager.disconnectPlayer == nil)

-- =============================================================================
-- SUB-CHECK 5: HttpService:GenerateGUID(false) works
-- GenerateGUID is a local CPU operation; no HTTP Requests setting required.
-- JOB_ID is private to PlayerDataManager; we test the same call directly.
-- =============================================================================
local guidOk, guidResult = pcall(function()
	return HttpService:GenerateGUID(false)
end)

check("T-stage1-01-L: HttpService:GenerateGUID(false) does not raise", guidOk)

if guidOk then
	checkEq("T-stage1-01-M: GenerateGUID returns a string",        type(guidResult), "string")
	checkEq("T-stage1-01-N: GenerateGUID returns a 36-char UUID",  #guidResult, 36)
	check("T-stage1-01-O: UUID format matches xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
		guidResult:match(
			"^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
		) ~= nil)
else
	warn("[FAIL] T-stage1-01-M/N/O: Skipped — GenerateGUID raised: " .. tostring(guidResult))
	failed = failed + 3
end

-- JOB_ID path information
local jobId = game.JobId
print("T-stage1-01 INFO: game.JobId = '" .. jobId .. "'")
if jobId == "" then
	print("  → Studio: JOB_ID assigned via HttpService:GenerateGUID(false) (C-1 fix)")
else
	print("  → Non-Studio: JOB_ID = game.JobId")
end

-- =============================================================================
-- AUTOMATED SUMMARY
-- =============================================================================
print("--------------------------------------")
print(string.format("T-stage1-01 AUTOMATED: %d passed, %d failed  (expected: 15 passed, 0 failed)",
	passed, failed))

-- =============================================================================
-- MANUAL INSPECTION CHECKLIST
-- =============================================================================
print("")
print("=== T-stage1-01 MANUAL INSPECTION (open PlayerDataManager.lua) ===")
print("")
print("[ ] Line 6:  GetDataStore('TycoonPlayerData_v1') — only one call; handle only.")
print("[ ] No LockStore: search 'LockStore', 'TycoonSessionLocks' — expected: zero.")
print("[ ] Lines 22–30: exactly 9 state tables:")
print("     playerState, sessionTokens, activeLocks, lastRefresh, loadedData,")
print("     inFlightSaves, shuttingDown, invalidated, activePlayers")
print("[ ] Line 18: JOB_ID — exact text:")
print("     game.JobId ~= '' and game.JobId or HttpService:GenerateGUID(false)")
print("[ ] No UpdateAsync calls anywhere — search 'UpdateAsync': expected zero.")
print("[ ] loadPlayer (line 63) uses GetAsync (pre-Stage-2 implementation).")

if failed == 0 then
	print("")
	print("T-stage1-01: AUTOMATED CHECKS PASS")
	print("Final verdict pending manual inspection checklist above.")
else
	warn(string.format("T-stage1-01: FAIL — %d automated check(s) failed.", failed))
end

-- =============================================================================
-- EXPECTED OUTPUT (blank place, all checks pass):
--
--   T-stage1-01 ISOLATION: TycoonManager — not found. OK.
--   T-stage1-01 ISOLATION: LeaderboardServer — not found. OK.
--   T-stage1-01 ISOLATION: Check passed — blank place confirmed.
--   [PASS] T-stage1-01-A through T-stage1-01-O
--   T-stage1-01 INFO: game.JobId = ''
--     → Studio: JOB_ID assigned via HttpService:GenerateGUID(false) (C-1 fix)
--   T-stage1-01 AUTOMATED: 15 passed, 0 failed  (expected: 15 passed, 0 failed)
--   T-stage1-01: AUTOMATED CHECKS PASS
--
-- EXPECTED OUTPUT (live project — isolation check fires):
--
--   T-stage1-01 ABORT: Found in ServerScriptService: TycoonManager, LeaderboardServer
--   This test requires a blank isolated place (Method A).
--   T-stage1-01: ABORT — no automated checks executed.
-- =============================================================================
