-- test_receipt_processor.luau — regression tests for ReceiptProcessor.lua
-- Covers same-session retry and simulated cross-session persistence scenarios.
-- RP-01 through RP-08  (26 assertions: 18 same-session, 8 cross-session)
--
-- NOTE: These tests validate the state machine against a simulated persistence
-- boundary (an in-process Lua table acting as a fake DataStore). They do NOT
-- validate real Roblox DataStore behaviour. Studio validation remains separate.

local ReceiptProcessor = require("../src/ServerScripts/ReceiptProcessor")
local DataManagerCore  = require("../src/ServerScripts/DataManagerCore")

local deepCopy = DataManagerCore.deepCopy

local passed = 0
local failed = 0

local function checkEq(label, actual, expected)
    if actual == expected then
        print("[PASS] " .. label)
        passed = passed + 1
    else
        print("[FAIL] " .. label
            .. " — expected: " .. tostring(expected)
            .. " | got: "      .. tostring(actual))
        failed = failed + 1
    end
end

-- Helper: make a fresh data table with an empty ProcessedReceipts
local function newData()
    return { Cash = 0, ProcessedReceipts = {} }
end

-- Helper: saveFn that always succeeds
local function saveOk()   return true  end
-- Helper: saveFn that always fails
local function saveFail() return false end

-- ── RP-01  First save succeeds ───────────────────────────────────────────────
-- Normal purchase. grantFn called once; result = "granted".
do
    ReceiptProcessor.resetState()
    local data     = newData()
    local grants   = 0
    local result   = ReceiptProcessor.process(data, 1, "A", function() grants += 1 end, saveOk)
    checkEq("RP-01a: first save success → granted",    result, "granted")
    checkEq("RP-01b: grantFn called exactly once",     grants, 1)
    checkEq("RP-01c: receipt recorded in data",        data.ProcessedReceipts["A"], true)
end

-- ── RP-02  First save fails ──────────────────────────────────────────────────
-- DataStore temporarily unavailable. result = "not_yet"; grant in memory.
do
    ReceiptProcessor.resetState()
    local data   = newData()
    local grants = 0
    local result = ReceiptProcessor.process(data, 1, "B", function() grants += 1 end, saveFail)
    checkEq("RP-02a: first save fail → not_yet",      result, "not_yet")
    checkEq("RP-02b: grantFn still called once",      grants, 1)
    checkEq("RP-02c: receipt in memory despite fail", data.ProcessedReceipts["B"], true)
end

-- ── RP-03  First save fails; retry succeeds ──────────────────────────────────
-- Roblox retries in same session after first save failure.
-- grantFn must NOT fire again; result = "granted".
do
    ReceiptProcessor.resetState()
    local data   = newData()
    local grants = 0
    ReceiptProcessor.process(data, 1, "C", function() grants += 1 end, saveFail)
    local result = ReceiptProcessor.process(data, 1, "C", function() grants += 1 end, saveOk)
    checkEq("RP-03a: retry save success → granted",      result, "granted")
    checkEq("RP-03b: grantFn NOT called again on retry", grants, 1)
end

-- ── RP-04  Multiple retries; eventually succeeds ─────────────────────────────
-- DataStore unavailable for two retries; third succeeds.
-- grantFn called exactly once throughout.
do
    ReceiptProcessor.resetState()
    local data   = newData()
    local grants = 0
    ReceiptProcessor.process(data, 1, "D", function() grants += 1 end, saveFail)
    local r2 = ReceiptProcessor.process(data, 1, "D", function() grants += 1 end, saveFail)
    local r3 = ReceiptProcessor.process(data, 1, "D", function() grants += 1 end, saveOk)
    checkEq("RP-04a: second retry still not_yet when save fails", r2, "not_yet")
    checkEq("RP-04b: third retry granted when save succeeds",     r3, "granted")
    checkEq("RP-04c: grantFn called exactly once across retries", grants, 1)
end

-- ── RP-05  Receipt already durably recorded (cross-session) ─────────────────
-- Data loaded from DataStore already has the PurchaseId.
-- grantFn must NOT fire; result = "granted" immediately (no save needed).
do
    ReceiptProcessor.resetState()
    local data = newData()
    data.ProcessedReceipts["E"] = true  -- already in persistent store
    local grants = 0
    local result = ReceiptProcessor.process(data, 1, "E", function() grants += 1 end, saveOk)
    checkEq("RP-05a: already-recorded receipt → granted",   result, "granted")
    checkEq("RP-05b: grantFn NOT called for known receipt", grants, 0)
end

-- ── RP-06  Two different receipts for same player: independent state ─────────
do
    ReceiptProcessor.resetState()
    local data   = newData()
    local grants = 0
    ReceiptProcessor.process(data, 2, "F", function() grants += 1 end, saveFail)
    local rG = ReceiptProcessor.process(data, 2, "G", function() grants += 1 end, saveOk)
    local rF = ReceiptProcessor.process(data, 2, "F", function() grants += 1 end, saveOk)
    checkEq("RP-06a: receipt G succeeds independently",  rG, "granted")
    checkEq("RP-06b: receipt F retry also succeeds",     rF, "granted")
    checkEq("RP-06c: total grants across both receipts", grants, 2)
end

-- ── RP-07  Cross-session scenarios with simulated persistence boundary ───────
--
-- A fake DataStore is modelled as a Lua table. saveFn copies the current
-- player data into the store only when the save succeeds, exactly as
-- UpdateAsync would. loadFromStore returns a deep copy of what was last
-- persisted, simulating what the next server session would load.
--
-- Three sub-scenarios:
--   RP-07a: Initial save fails and no later save runs → receipt absent in
--           new session → grant runs again (reward is re-issued as expected).
--   RP-07b: Initial save succeeds → receipt present in new session → no
--           re-grant (normal idempotency path).
--   RP-07c: Initial ProcessReceipt save fails but a subsequent external save
--           (e.g. autosave / disconnect save) captures the in-memory data →
--           receipt and reward both survive into the new session.
do
    ReceiptProcessor.resetState()

    local fakeStore = {}  -- [userId] = persisted data snapshot

    local function persistData(uid, data)
        fakeStore[uid] = deepCopy(data)
    end

    local function loadFromStore(uid)
        if fakeStore[uid] then
            return deepCopy(fakeStore[uid])
        end
        return newData()
    end

    -- RP-07a: Save never succeeds → new session starts fresh → re-grant
    do
        local uid = 10
        local data1 = newData()
        local grants1, grants2 = 0, 0
        -- Session 1: grant runs; save fails; no data reaches fakeStore
        ReceiptProcessor.process(data1, uid, "H_fail",
            function() grants1 += 1; data1.Cash += 500 end,
            saveFail)
        ReceiptProcessor.clearPlayer(uid)
        -- Session 2: load from store — receipt absent because save never succeeded
        local data2 = loadFromStore(uid)
        local r2 = ReceiptProcessor.process(data2, uid, "H_fail",
            function() grants2 += 1; data2.Cash += 500 end,
            saveOk)
        checkEq("RP-07a-1: new session result = granted",          r2, "granted")
        checkEq("RP-07a-2: re-grant fires (data was lost)",        grants2, 1)
        checkEq("RP-07a-3: total grants across sessions = 2",      grants1 + grants2, 2)
    end

    -- RP-07b: Save succeeds → new session sees receipt → no re-grant
    do
        local uid = 11
        local data1 = newData()
        local grants1, grants2 = 0, 0
        -- Session 1: grant runs; save succeeds; data reaches fakeStore
        ReceiptProcessor.process(data1, uid, "H_ok",
            function() grants1 += 1; data1.Cash += 500 end,
            function()
                persistData(uid, data1)  -- save succeeds, copy to store
                return true
            end)
        ReceiptProcessor.clearPlayer(uid)
        -- Session 2: load from store — receipt is present
        local data2 = loadFromStore(uid)
        local r2 = ReceiptProcessor.process(data2, uid, "H_ok",
            function() grants2 += 1 end,
            saveOk)
        checkEq("RP-07b-1: new session result = granted",          r2, "granted")
        checkEq("RP-07b-2: no re-grant when receipt durable",      grants2, 0)
    end

    -- RP-07c: ProcessReceipt save fails; external autosave captures in-memory
    --         data; new session receives receipt and reward without re-granting
    do
        local uid = 12
        local data1 = newData()
        local grants1, grants2 = 0, 0
        -- Session 1: grant runs (cash added to data1); ProcessReceipt save fails
        ReceiptProcessor.process(data1, uid, "H_ext",
            function() grants1 += 1; data1.Cash += 500 end,
            saveFail)
        -- External autosave (e.g. PlayerDataManager autosave loop) succeeds and
        -- captures the current in-memory data1, which already has the receipt and
        -- the updated Cash value.
        persistData(uid, data1)
        ReceiptProcessor.clearPlayer(uid)
        -- Session 2: load from store — receipt AND cash are present
        local data2 = loadFromStore(uid)
        local r2 = ReceiptProcessor.process(data2, uid, "H_ext",
            function() grants2 += 1 end,
            saveOk)
        checkEq("RP-07c-1: new session result = granted",           r2, "granted")
        checkEq("RP-07c-2: no re-grant (autosave preserved receipt)", grants2, 0)
        checkEq("RP-07c-3: cash survived via autosave",             data2.Cash, 500)
    end
end

-- ── RP-08  resetState clears pending-save entries; unrelated keys unaffected ─
-- resetState() is a test-isolation helper, not a production path.
-- This test only verifies that it clears internal state without corrupting
-- behaviour for subsequent, unrelated process() calls on fresh data.
-- It does NOT assert that an unsaved in-memory receipt becomes durable.
do
    ReceiptProcessor.resetState()
    local data = newData()
    -- Establish pending state for userId 4, key "I"
    ReceiptProcessor.process(data, 4, "I", function() end, saveFail)
    ReceiptProcessor.resetState()
    -- A new key on a fresh data table must still follow the normal first-grant
    -- path: grantFn fires, saveFn succeeds, result = "granted".
    local data2  = newData()
    local grants = 0
    local result = ReceiptProcessor.process(data2, 4, "J", function() grants += 1 end, saveOk)
    checkEq("RP-08a: post-reset new key → granted",   result, "granted")
    checkEq("RP-08b: grantFn called for new key",     grants, 1)
end

local function run()
    return passed, failed
end

return { run = run }
