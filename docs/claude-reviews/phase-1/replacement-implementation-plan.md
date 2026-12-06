# Phase 1 Replacement Implementation Plan

**Date:** 2026-11-25
**Specification:** Architecture Revision 18 (accepted)
**Candidate reviewed:** b05aa20 (NOT APPROVED — root cause: two-DataStore design D-1)
**Status:** Awaiting independent review and explicit implementation authorization

---

## Overview

The b05aa20 candidate used two separate DataStore keys (`TycoonSessionLocks_v1` + `TycoonPlayerData_v1`). Roblox DataStores provide no cross-key atomic operations; therefore token-verified writes were impossible regardless of lock-acquisition correctness. This plan replaces that design with the Revision 18 single-key fencing design.

**Root change:** Remove `TycoonSessionLocks_v1` entirely. Embed `_session` metadata inside `TycoonPlayerData_v1[tostring(userId)]`. All operations (acquire, save, refresh, release) become a single `UpdateAsync` on the player's one key.

---

## Files in Scope

| File | Action |
|---|---|
| `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua` | Full replacement |
| `RobloxTycoon/src/ServerScripts/TycoonManager.server.lua` | Targeted edits (retain b05aa20 fixes) |
| `RobloxTycoon/src/ServerScripts/MapBuilder.server.lua` | Retain b05aa20 fix as-is |

No new files outside `ServerScripts/`. No external frameworks. No separate lock DataStore.

---

## b05aa20 Work to Retain

The following b05aa20 fixes are correct and must be preserved verbatim or semantically equivalent in the replacement:

| Finding | File | What to retain |
|---|---|---|
| SR-001 (fixed) | PlayerDataManager | Three-case `load` distinction: error / nil / table |
| SR-003 (fixed) | PlayerDataManager | `if loadFailed[userId] then return end` guard in `savePlayer` (replaced by `invalidated` table in Revision 18 — semantically equivalent) |
| SR-004 (partial fix) | PlayerDataManager | BindToClose concurrent saves with 25-second deadline (architecture adds Phase-1/Phase-2 wait protocol) |
| SR-007 (fixed) | TycoonManager + MapBuilder | `ServerStorage:WaitForChild("MapReady", 30)` with fatal error on timeout; `Instance.new("BoolValue")` named `MapReady` parented to `ServerStorage` |
| SR-008 (fixed) | TycoonManager | `if not data then return end` nil guard after `loadPlayer` |
| SR-011 (fixed) | PlayerDataManager | Dead Heartbeat connection removed |

---

## Constants

```lua
local LOCK_TTL       = 60     -- seconds; session expires if not refreshed
local LOCK_REFRESH   = 20     -- seconds; interval between refreshes
local LOAD_RETRIES   = 3
local SAVE_RETRIES   = 3
local RELEASE_RETRIES = 3
local LOAD_BACKOFF   = 2      -- seconds × attempt
local SAVE_BACKOFF   = 1      -- seconds × attempt
local DRAIN_DEADLINE = 5      -- seconds to wait for in-flight autosaves before disconnect
local LOAD_WAIT_TIMEOUT = 30  -- seconds; D-22 same-server rejoin wait
local AUTOSAVE_INTERVAL = 60  -- seconds
local JOB_ID = game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)
-- Studio fallback uses GenerateGUID to match the per-player token uniqueness strategy (UDQ-3).
-- If GenerateGUID fails at module load, the error propagates before any handler is registered (correct failure mode).
```

---

## State Tables (module-level)

```lua
local playerState    = {}   -- [userId] → nil/"loading"/"active"/"disconnecting"/"released"/"abandoned"/"failed"/"invalidated"
local sessionTokens  = {}   -- [userId] → GUID string; set after confirmed acquisition; preserved through disconnectPlayer step 2
local activeLocks    = {}   -- [userId] → true; refresh loop iterates this
local lastRefresh    = {}   -- [userId] → os.time() of last confirmed refresh
local loadedData     = {}   -- [userId] → game-data table (never contains _session)
local inFlightSaves  = {}   -- [userId] → number; count of outstanding UpdateAsync calls
local shuttingDown   = {}   -- [userId] → true; single-owner disconnect guard
local invalidated    = {}   -- [userId] → true; blocks getData/addCash/spendCash after session loss
local activePlayers  = {}   -- [userId] → Player object; D-23/D-24 identity guards
```

**Invariant:** `activePlayers[userId]` is non-nil in `"active"` and `"disconnecting"` states. It remains non-nil in `"invalidated"` until the matching Player object passes the D-24 guard and performs cleanup. The authorized invalidated cleanup clears `activePlayers` and transitions `playerState` to either nil or `"abandoned"` in the same non-yielding block. It is nil in `"failed"` and `"abandoned"` states, subject to the documented transition paths.

These invariants describe stable coroutine boundaries. Cleanup may temporarily update the two tables in sequence, but those updates occur within non-yielding blocks, preventing another coroutine from observing an intermediate state.

---

## Implementation Stages

### Stage 1 — DataStore Record and Token Foundation

**Purpose:** Establish the single-DataStore design, constants, and state tables. Remove all references to `TycoonSessionLocks_v1`.

**Files / functions:**
- `PlayerDataManager.lua`: module preamble — constants block, state tables, `PlayerStore` reference

**Changes:**
```lua
-- REMOVE:
local LockStore  = DataStoreService:GetDataStore("TycoonSessionLocks_v1")

-- ADD:
local PlayerStore = DataStoreService:GetDataStore("TycoonPlayerData_v1")
-- (PlayerStore already exists in b05aa20; this removes the second store)
```

**On-disk record format:**
```
TycoonPlayerData_v1[tostring(userId)]
{
    _session = { jobId, token, since, released },
    Cash, TotalEarned, PrestigeLevel, PrestigeMultiplier,
    UnlockedUpgrades, StarterPackClaimed, RedeemedCodes,
    GroupBonusClaimed, Gamepasses
}
```

**`_session` invariant:** `_session` is stripped before `loadedData[userId]` is populated. It is never present in the table returned by `getData`. It is restored from `current._session` inside save callbacks — never from memory.

**Legacy records:** Absence of `_session` is treated identically to `released == true` — available for acquisition.

**State changes:** None (foundation stage).
**DataStore ops:** None in this stage.
**Failure / retry:** N/A.

**Regression tests:** T-stage1-01 — module loads without error; `PlayerStore` is the only DataStore handle; `LockStore` does not exist in module scope.

**Dependencies:** None.

---

### Stage 2 — Load / Session Acquisition (`loadPlayer`)

**Purpose:** Implement the full `loadPlayer` function: concurrent-load guard (D-22), fencing token generation, acquisition callback, result verification, post-acquisition presence check, and state activation.

**Files / functions:**
- `PlayerDataManager.lua`: `loadPlayer(player)`

**Key correctness rules (Revision 18 §5):**

1. **D-22 concurrent-load guard (§5.1):** At entry, check `playerState[userId]`. If `"loading"`, wait up to `LOAD_WAIT_TIMEOUT` for it to become nil, then perform pre-load presence check before setting `"loading"`. Non-nil, non-`"loading"` → warn and return nil.

2. **Non-yielding serialization boundary (§5.1 Revision 16):** The entire sequence from "wait loop exits" to `playerState[userId] = "loading"` is non-yielding.

3. **Fencing token generation (§5.2):** `token = HttpService:GenerateGUID(false)` — called **once**, **outside** the callback, before callback construction. If `GenerateGUID` raises (unexpected; §15 Risk 3 downgraded to non-issue): handle per UDQ-3 failure protocol — set `playerState[userId] = "failed"`, kick the player, return nil. Do not leave `playerState = "loading"`. See UDQ-3 for the full 7-requirement path and rationale.

4. **Acquisition callback (§5.3, pure function):**
   - Captures `token` and `JOB_ID` as read-only closure values.
   - Mutates no external variables.
   - Acquisition rule: session available if absent, `released == true`, or `(now - sess.since) >= LOCK_TTL`.
   - Idempotent retry: if `sess.token == token` and not expired/released, re-write the same record.
   - Otherwise if live session and token mismatch: `return nil`.

5. **Result verification without closure mutation (§5.4):** After `pcall(UpdateAsync)`: success iff `result._session.token == token`. If `ok=true` and token mismatch or nil → kick, do not retry.

6. **Load retry loop (§5.5):** Up to `LOAD_RETRIES` attempts for DataStore errors. Confirmed rejection (token mismatch) → immediate failure, no retry.

7. **Post-acquisition presence check (§5.6):** After confirmed acquisition, check `player.Parent == nil`. If gone: inline release (up to `RELEASE_RETRIES`), `playerState = nil`, return nil.

8. **Activation block (§5.6, non-yielding):**
   ```lua
   sessionTokens[userId]  = token
   activeLocks[userId]    = true
   lastRefresh[userId]    = os.time()
   loadedData[userId]     = data   -- game fields only; _session stripped
   activePlayers[userId]  = player -- D-23
   playerState[userId]    = "active"
   return data
   ```
   All six assignments are in a single non-yielding block.

**State transitions:**
- nil → `"loading"` (§5.1 guard)
- `"loading"` → `"active"` (confirmed acquisition + player present)
- `"loading"` → `"failed"` (all retries exhausted)
- `"loading"` → nil (post-acquisition presence check: player left)

**DataStore ops:**
- Acquisition: `PlayerStore:UpdateAsync(userId, callback)` — up to `LOAD_RETRIES`
- Inline release: `PlayerStore:UpdateAsync(userId, releaseCallback)` — up to `RELEASE_RETRIES` (presence-check failure path only)

**Failure / retry:**
- DataStore error (not ok): retry with `task.wait(LOAD_BACKOFF * attempt)`.
- Confirmed rejection (token mismatch): `playerState = "failed"`, kick, return nil immediately.
- All retries exhausted: `playerState = "failed"`, `invalidated[userId] = true`, kick, return nil.
- Inline release all-retries-failed: ghost session risk (§15 Risk 9); `playerState = nil` set regardless.

**Regression tests:** RP-T-02, SS-1, SS-2, SS-3, SS-4, SS-5 (D-22 Option A timelines — same-server rejoin during active load), SR-T-01 (DataStore error produces kick, not default data), BT-04 (transient GetAsync error triggers retry, not immediate kick).

**Dependencies:** Stage 1 (constants, PlayerStore, state tables).

---

### Stage 3 — Save / Ownership-Verified Snapshot (`savePlayer` + `disconnectSave`)

**Purpose:** Implement the autosave path and the internal disconnect-path save, both using captured immutable token + snapshot with token-verified UpdateAsync.

**Files / functions:**
- `PlayerDataManager.lua`: `savePlayer(player)`, internal `disconnectSave(userId, player, token, snapshot)`

**`savePlayer` (§6.1–6.3, autosave path only):**

- Accepts `"active"` state exclusively. Rejects `"disconnecting"` and all other states at entry guard.
- Captures `token = sessionTokens[userId]` and `snapshot = deepCopy(loadedData[userId])` before `UpdateAsync`. Callback uses only these captured values — never reads shared mutable state.
- `inFlightSaves[userId] += 1` before `UpdateAsync`; decremented unconditionally in Step 1 of completion protocol.

**Save callback (§6.2):**
```lua
callback(current):
    if current == nil or current._session == nil: return nil
    if current._session.token ~= token: return nil     -- captured token; not sessionTokens[userId]
    newRecord = deepCopy(snapshot)
    newRecord._session = current._session              -- session metadata from DataStore, not memory
    return newRecord
```

**Completion protocol ordering (§6.3, Steps 1–5):**
1. Decrement `inFlightSaves[userId]` unconditionally (always first).
2. Dual identity check: `sessionTokens[userId] == token` — if not, return false (stale completion; do not modify T_B state).
3. Session-loss handling: if `confirmedSessionLoss` and `playerState == "active"` → `playerState = "invalidated"`, `invalidated[userId] = true`, kick.
4. Drain-timeout cleanup: if `playerState == "abandoned"` and `inFlightSaves == 0` → clear `sessionTokens`, `inFlightSaves`, `playerState` to nil.
5. Normal return.

**`disconnectSave` (§6.5, internal):**
- Called only from `disconnectPlayer` after drain completes.
- Accepts explicit `token` and `snapshot` parameters — does not read `sessionTokens` or `loadedData`.
- Accepts `"disconnecting"` state exclusively.
- Same callback structure and retry loop as `savePlayer`. **Note: §6.3 Steps 1–5 do not apply to `disconnectSave`.** `disconnectSave` uses `inFlightSaves[userId] = 0` (direct assignment, not `math.max` decrement from 1) and does not apply the dual identity check (Step 2) or drain-timeout cleanup (Step 4). Those steps are unnecessary because `disconnectSave` is called only after drain completes (`inFlightSaves == 0`), when no concurrent new session can cause a stale completion.
- On `confirmedSessionLoss`: `playerState = "abandoned"`, `invalidated = true`, return false.
- On all-retries-exhausted: return false (caller transitions state to `"abandoned"`).
- On success: return true.

**State transitions:**
- `"active"` → `"invalidated"` (confirmed session loss in autosave, `§6.3 Step 3`)
- `"disconnecting"` → `"abandoned"` (confirmed session loss in `disconnectSave`)
- `"abandoned"` → nil (deferred: `§6.3 Step 4` after last in-flight save + `inFlightSaves == 0`)

**DataStore ops:**
- `PlayerStore:UpdateAsync(userId, callback)` — up to `SAVE_RETRIES` per save call.

**Failure / retry:**
- DataStore error: retry with `task.wait(SAVE_BACKOFF * attempt)`.
- Confirmed loss (`result == nil` or token mismatch in result): do not retry.
- All retries exhausted without confirmed loss: return false (data may be lost for this tick).

**Regression tests:** SR-T-03 (autosave token check rejects stale server write), BT-02 (save callback returns nil on token mismatch; no DataStore write occurs), RP-T-04 (§6.3 Step 2 dual identity check — T_A autosave completes after T_B activates; identity check blocks stale completion from modifying T_B state), SR-T-02 (all save paths blocked after a failed load).

**Dependencies:** Stage 2.

---

### Stage 4 — Session Refresh and Invalidation (`refreshSession`)

**Purpose:** Implement the refresh loop and the dual identity check that prevents stale refresh results from invalidating a newer session.

**Files / functions:**
- `PlayerDataManager.lua`: `refreshSession(userId)`, refresh loop spawned at module load

**Refresh callback (§7.1):**
```lua
-- token captured once before UpdateAsync in refreshSession outer function
callback(current):
    if current == nil or current._session == nil: return nil
    if current._session.token ~= token: return nil    -- captured local; not sessionTokens[userId]
    newRecord = deepCopy(current)
    newRecord._session.since = os.time()
    return newRecord
```

**Dual identity check after UpdateAsync (§7.2):**
Both conditions must hold before modifying any per-player state:
1. `playerState[userId] == "active"`
2. `sessionTokens[userId] == token` (the captured value)

If `result` confirms success but either check fails → return false silently (stale result; T_B session unaffected).
If `result` indicates loss but either check fails → return false (do not invalidate; disconnect lifecycle handles cleanup).
If both checks pass and loss confirmed → `playerState = "invalidated"`, `invalidated = true`, kick.

**Persistent failure / TTL expiry (§7.3):**
If `os.time() - lastRefresh[userId] > LOCK_TTL`: same dual identity check applies before treating expiry as genuine ownership loss.

**Refresh loop (§7.4):**
```lua
task.spawn(function()
    while true do
        task.wait(LOCK_REFRESH)
        for userId in pairs(activeLocks) do
            task.spawn(function() refreshSession(userId) end)
        end
    end
end)
```

**State transitions:**
- `"active"` → `"invalidated"` (confirmed session loss in refresh, both identity checks pass)

**DataStore ops:**
- `PlayerStore:UpdateAsync(userId, callback)` — single attempt per refresh tick (non-fatal on error; TTL expiry handles persistent failure).

**Failure / retry:**
- Single DataStore error: non-fatal if `os.time() - lastRefresh < LOCK_TTL`.
- TTL expiry path: treat as stolen only after dual identity check passes.

**Regression tests:** RP-T-06 (stale T_A refresh completes after T_B activates — §7.2 dual identity check blocks stale result; T_B not invalidated), RP-T-07 (§7.3 TTL-expiry dual identity check — persistent refresh failure triggers session-stolen path only after both identity checks pass).

**Dependencies:** Stages 2, 3 (state tables populated by loadPlayer; `invalidated` consumed by getData).

---

### Stage 5 — Disconnect Lifecycle and Deferred Cleanup (`disconnectPlayer`, `releaseSession`)

**Purpose:** Implement the unified disconnect lifecycle, the D-23/D-24 identity guards, the two-phase observer wait, and the `releaseSession` helper.

**Files / functions:**
- `PlayerDataManager.lua`: `disconnectPlayer(userId, player)`, internal `releaseSession(userId, token)`

**`disconnectPlayer` lifecycle (§10.1):**

**Step 1 — Single-owner guard:**
- If `shuttingDown[userId]`: Phase-1 wait (`while shuttingDown[userId]`), then Phase-2 wait (`while (inFlightSaves[userId] or 0) > 0`), then return.

**D-21 terminal state cleanup:**
- `"failed"` state: immediate cleanup (`playerState = nil`, `invalidated = nil`). No async ops outstanding; `activePlayers` is nil here (activation never ran). Return.
- `"invalidated"` state: D-24 identity guard first (`activePlayers[userId] ~= player` → return). Then clear `loadedData`, `invalidated`, `activeLocks`, `lastRefresh`, `activePlayers`. If `inFlightSaves == 0`: full cleanup (`sessionTokens = nil`, `inFlightSaves = nil`, `playerState = nil`). If `inFlightSaves > 0`: `playerState = "abandoned"` (§6.3 Step 4 performs deferred cleanup). Return.

**D-23 active-session identity guard (§10.1):**
- After D-21 checks, if `playerState ~= "active"`: return.
- `activePlayers[userId] ~= player`: return (stale PlayerRemoving).

**Main lifecycle (state must be `"active"` and player object matches):**
1. `shuttingDown[userId] = true`; `playerState = "disconnecting"`
2. `activeLocks[userId] = nil` (refresh loop stops); capture `local token = sessionTokens[userId]`. **Do not clear `sessionTokens[userId]`** — preserved for §6.3 Step 2.
3. Drain: wait up to `DRAIN_DEADLINE` for `inFlightSaves[userId] == 0`.
   - Timeout: clear `loadedData`, `invalidated`, `lastRefresh`, `activePlayers`; `playerState = "abandoned"`; `shuttingDown = nil`; return. (`sessionTokens` and `inFlightSaves` left for §6.3.)
4. `snapshot = deepCopy(loadedData[userId])`
5. `saveOk = disconnectSave(userId, player, token, snapshot)`
   - `saveOk == false`: clear all state including `sessionTokens`; `playerState = nil`; `shuttingDown = nil`; return.
6. `releaseSession(userId, token)`
7. Full step-7 cleanup: all state → nil including `sessionTokens`. `playerState = nil`. `shuttingDown = nil`.

**`releaseSession` (§8.2):**
- Callback: token match required; sets `released = true`.
- Result: confirmed release OR token mismatch (another server holds it → effectively released).
- All-retries-failed (DataStore errors): `playerState = "abandoned"`.
- Success: `playerState = "released"`.

**State transitions (all):** See §4 architecture state machine.

**DataStore ops:**
- `releaseSession`: `PlayerStore:UpdateAsync(userId, releaseCallback)` — up to `RELEASE_RETRIES`.

**Failure / retry:**
- Release DataStore error: retry with `task.wait(SAVE_BACKOFF * attempt)`.
- All retries failed: `playerState = "abandoned"`; session expires by TTL.

**Regression tests:** T-37, T-38, T-39 (D-24 — invalidated-state identity guard; stale PlayerRemoving rejected when playerState is "invalidated"), T-40 (D-21 terminal-state cleanup — "failed" state is identity-independent; activePlayers nil), RP-T-09, T-32, T-34 (D-23 active-session identity guard), T-41 (duplicate final saves — single-owner guard blocks second caller), RP-T-08 (D-20 fix — sessionTokens preserved through drain-timeout; §6.3 Step 4 fires after last in-flight save completes), T-42 (stale PlayerRemoving in "abandoned" state — `~= "active"` guard fires), BT-05 (no autosave fires after activeLocks cleared).

**Dependencies:** Stages 3, 4.

---

### Stage 6 — BindToClose / Shutdown (§10.3)

**Purpose:** Implement the BindToClose handler with the two-phase observer wait and 25-second deadline.

**Files / functions:**
- `PlayerDataManager.lua`: `game:BindToClose(...)` handler

**Implementation (§10.3):**
```lua
game:BindToClose(function()
    local disconnectCount = 0
    for _, player in ipairs(Players:GetPlayers()) do
        disconnectCount += 1
        local userId = tostring(player.UserId)
        task.spawn(function()
            disconnectPlayer(userId, player)
            -- Returns only after Phase-1 (shuttingDown nil) AND Phase-2 (inFlightSaves == 0).
            disconnectCount -= 1
        end)
    end
    local deadline = os.clock() + 25
    while disconnectCount > 0 and os.clock() < deadline do
        task.wait(0.1)
    end
    if disconnectCount > 0 then
        warn("[DataManager] BindToClose: 25s deadline reached with "
             .. disconnectCount .. " player(s) outstanding.")
    end
end)
```

**Two-phase wait (§10.1 Step 1, observer path):**
- Phase 1 covers: drain + disconnectSave + releaseSession (all complete before owner clears `shuttingDown`).
- Phase 2 covers: drain-timeout in-flight autosaves (may still be in flight when owner cleared `shuttingDown`).
- Refresh tasks deliberately excluded from tracking (dual identity check provides correctness; see D-18, §10.1).

**25-second budget:** `DRAIN_DEADLINE (5s) + SAVE_RETRIES × SAVE_BACKOFF (3s) + RELEASE_RETRIES × SAVE_BACKOFF (3s) + buffer ≈ 14s`. Budget leaves ~11 seconds of buffer before the 25s internal deadline.

**Regression tests:** T-42 (drain timeout — Phase-2 wait ensures BindToClose counter not decremented until last in-flight save completes), BT-03 (in-flight autosave counted in BindToClose deadline wait), BT-06 (exactly one save per player on server shutdown; no double-save).

**Dependencies:** Stages 3, 4, 5.

---

### Stage 7 — MapBuilder / TycoonManager Integration

**Purpose:** Retain all b05aa20 fixes in TycoonManager and MapBuilder verbatim.

**Files / functions:**
- `MapBuilder.server.lua`: retain b05aa20 `MapReady` BoolValue signal as-is (SR-007 fix).
- `TycoonManager.server.lua`: retain b05aa20 `WaitForChild("MapReady", 30)` with fatal error on timeout (SR-007 fix) and `if not data then return end` nil guard (SR-008 fix).

**No new changes to these files** beyond confirming the b05aa20 versions are present. If the working tree differs from b05aa20 (working tree is 22a5bb9), apply only the three b05aa20 changes.

**TycoonManager nil guard (SR-008):**
```lua
local data = PlayerDataManager.loadPlayer(player)
if not data then return end
-- proceed with tycoon setup
```

**MapBuilder signal (SR-007):**
```lua
-- at end of MapBuilder, after all plots placed:
local ready = Instance.new("BoolValue")
ready.Name = "MapReady"
ready.Parent = ServerStorage
```

**TycoonManager wait (SR-007):**
```lua
local mapReady = ServerStorage:WaitForChild("MapReady", 30)
if not mapReady then
    error("[TycoonManager] MapReady not found after 30s — MapBuilder failed to initialize.")
end
```

**Regression tests:** SR-T-05 (PlayerAdded handler aborts after failed load; no plot assigned), SR-T-06 (MapBuilder readiness signal received before first PlayerAdded fires).

**Dependencies:** Stage 2 (`loadPlayer` returns nil on failure).

---

### Stage 8 — Regression Tests

**Purpose:** Define and document the full test suite validating correctness across all stages.

**Files:**
- `docs/claude-reviews/phase-1/test-results.md` (update with new test IDs)
- Test implementation (Roblox Studio test place or unit harness): not part of this plan — requires explicit implementation authorization.

**Test definitions are documentation-only at this stage.**

---

## Mandatory Design Verification

### Scenario V-1: T_A saving after T_B has acquired the session

**Risk:** T_A's autosave overwrites T_B's data.

**Prevention:**
- Save callback (§6.2): `if current._session.token ~= token: return nil` — `token` is T_A's captured token; `current._session.token` is T_B's after T_B acquires. Callback returns nil. No write.
- §6.3: `result == nil` or `result._session.token ~= T_A` → `confirmedSessionLoss = true`.
- Step 3: `playerState == "active"` and `sessionTokens[userId] == T_A` → `playerState = "invalidated"`; kick.

**Architecture sections:** §6.2, §6.3
**Test IDs:** SR-T-03, BT-02, RP-T-04

---

### Scenario V-2: Old refresh invalidating a newer session

**Risk:** T_A's in-flight refresh returns after T_A's cleanup and T_B has activated. T_A's result sets `playerState = "invalidated"` for T_B.

**Prevention:**
- Dual identity check (§7.2): `playerState[userId] == "active"` passes, but `sessionTokens[userId] == T_B ≠ T_A` (captured by T_A's refresh call) → second check fails → return false. T_B session unaffected.

**Architecture sections:** §7.2, §7.5
**Test IDs:** RP-T-06

---

### Scenario V-3: Old autosave modifying state after new session T_B is active

**Risk:** T_A's autosave completes after T_B's session is active. T_A's §6.3 Step 3 sets `playerState = "invalidated"` for T_B.

**Prevention:**
- §6.3 Step 2 dual identity check: `sessionTokens[userId] == T_B ≠ T_A` (T_A's captured token) → return false. T_A does not modify T_B's `playerState`.

**Architecture sections:** §6.3 Steps 1–2
**Test IDs:** RP-T-04

---

### Scenario V-4: Stale PlayerRemoving cleaning up an active session

**Risk:** A PlayerRemoving for an older Player object (T_B from a previous session) fires after T_C has fully activated. T_B's `disconnectPlayer` saves and releases T_C's session.

**Prevention:**
- D-23 identity guard (§10.1): `activePlayers[userId] == T_C ≠ T_B (the stale player object)` → return immediately. T_C session unaffected.
- D-24 identity guard (§10.1): same check for the `"invalidated"` cleanup path.

**Architecture sections:** §10.1 (D-23, D-24)
**Test IDs:** T-32, T-34, RP-T-09 (D-23 active-session guard), T-37, T-38, T-39 (D-24 invalidated-state guard)

---

### Scenario V-5: Duplicate final saves at disconnect

**Risk:** PlayerRemoving and BindToClose both call `disconnectPlayer`. Both proceed independently, taking two disconnect snapshots and writing twice.

**Prevention:**
- Single-owner guard (§10.1 Step 1): `shuttingDown[userId] = true` is set by the first caller. Second caller sees `shuttingDown[userId] == true` → enters Phase-1 wait → waits for first caller to complete all ops → returns. Only one disconnect save is ever made.

**Architecture sections:** §10.1 Steps 1, §10.3
**Test IDs:** T-41

---

### Scenario V-6: Drain-timeout premature cleanup blocking rejoin

**Risk:** Autosave takes longer than `DRAIN_DEADLINE`. Disconnect clears all state including `sessionTokens`. §6.3 Step 2's identity check reads nil → identity check passes (nil == nil). Stale completion modifies `playerState` for a future session.

**Prevention:**
- D-20 fix: `disconnectPlayer` does NOT clear `sessionTokens[userId]` in Step 2. `sessionTokens` is preserved through the drain-timeout path. It is only cleared by §6.3 Step 4 (after last in-flight save completes and `inFlightSaves == 0`) or by Step-7 cleanup in the normal path.
- §6.3 Step 2: `sessionTokens[userId] == T_A` (preserved) == captured `token` → identity check passes correctly for T_A. Stale completion for a different session would see token mismatch → return false.
- §6.3 Step 4: `playerState == "abandoned"` and `inFlightSaves == 0` → clear `sessionTokens`, `inFlightSaves`, `playerState` → enable rejoin.

**Architecture sections:** §6.3 Steps 1–4, §10.1 drain-timeout path
**Test IDs:** RP-T-08, DT-1, DT-4, DT-6

---

### Scenario V-7: Failed load overwriting valid data

**Risk:** `loadPlayer` fails all retries. The error path constructs a default-data table and writes it to DataStore, overwriting the player's real data.

**Prevention:**
- Failed load path (§5.5): on all retries exhausted, `playerState = "failed"`, kick, return nil. No write operation is performed.
- Acquisition callback (§5.3): writes only on acquisition success. No write occurs on the error path.
- `invalidated[userId] = true` set alongside `playerState = "failed"` — blocks all subsequent data operations.

**Architecture sections:** §5.5, §9.1
**Test IDs:** SR-T-01

---

### Scenario V-8: Released session accepting a late autosave

**Risk:** T_A's autosave is in-flight when `releaseSession` completes and writes `released = true`. T_A's autosave callback re-acquires the session by overwriting `released = true` with `released = false`.

**Prevention:**
- Save callback (§6.2): `if current._session.token ~= token: return nil`. After release and before another server acquires, `current._session.token` is still T_A, `released = true`. Token matches → callback re-writes the data record WITH the existing `_session` metadata (`newRecord._session = current._session`), which preserves `released = true`. The released flag is not cleared.
- After another server (T_B) acquires: `current._session.token = T_B ≠ T_A` → callback returns nil → no write.
- Structural guarantee: `disconnectPlayer` drains all in-flight autosaves (§10.1 Step 3) before calling `disconnectSave` (§10.1 Step 5) and before calling `releaseSession` (§10.1 Step 6). No autosave is in flight when `releaseSession` runs in the normal path.

**Architecture sections:** §6.2, §10.1 Steps 3–6
**Test IDs:** SR-T-03, BT-02 (token mismatch after T_B acquires — callback returns nil), RP-T-05 (session stolen during disconnectSave — released-flag path covered structurally)

---

## Requirements-to-Tests Traceability Matrix

**Row count: 29.** `deepCopy` is row 3 (Stage 1 requirement). Tests prefixed `RP-T-` are proposed new tests defined in the section immediately following this matrix; they do not exist in `test-results.md` today (RP-T-13 is an exception — it has been added to `test-results.md`).

| # | Requirement | Architecture Section | Stage | Test IDs |
|---|---|---|---|---|
| 1 | Single-DataStore design | §1 | 1 | T-stage1-01 |
| 2 | `_session` embedded in record | §2 | 1 | T-stage1-01 |
| 3 | `deepCopy` module-local helper (nested tables, no aliasing) | §5.3, §6.1, §6.2 | 1 | RP-T-11 |
| 4 | Token generated outside callback | §3, §5.2 | 2 | RP-T-01 |
| 5 | No closure mutation in acquisition callback | §5.3–5.4 | 2 | RP-T-01 |
| 6 | D-22 concurrent-load guard (same-server rejoin) | §5.1 | 2 | RP-T-02 |
| 7 | Token-verified acquisition result (no closure flag) | §5.4 | 2 | RP-T-01 |
| 8 | `_session` stripped from `loadedData` | §5.6 | 2 | SR-T-08 |
| 9 | Token-verified save callback | §6.2 | 3 | BT-02, SR-T-03 |
| 10 | Captured snapshot — `loadedData` mutation does not affect callback | §6.1 | 3 | RP-T-03 |
| 11 | `inFlightSaves` counter — incremented before / decremented unconditionally | §6.3 Step 1 | 3 | BT-03 |
| 12 | §6.3 Step 2 dual identity check (same-server T_A save after T_B active) | §6.3 Step 2 | 3 | RP-T-04 |
| 13 | `invalidated` table replaces `loadFailed` | §9.1 | 3 | SR-T-01, SR-T-02 |
| 14 | `disconnectSave` explicit token+snapshot; rejects token mismatch | §6.5 | 3 | RP-T-05 |
| 15 | Refresh callback captures token once; never reads live `sessionTokens` | §7.1 | 4 | RP-T-06 |
| 16 | §7.2 dual identity check (stale refresh after new session activates) | §7.2 | 4 | RP-T-06, BT-01 |
| 17 | §7.3 TTL-expiry dual identity check | §7.3 | 4 | RP-T-07 |
| 18 | `activeLocks` refresh loop — iterates active players, respects cleared entries | §7.4 | 4 | SR-T-07 |
| 19 | `sessionTokens` preserved through drain-timeout (§6.3 Step 2 valid post-abandon) | §6.3 Step 2, §10.1 drain-timeout | 5 | RP-T-08 |
| 20 | D-23 active-session identity guard | §10.1 D-23 | 5 | RP-T-09 |
| 21 | D-24 invalidated-state identity guard | §10.1 D-21/D-24 | 5 | T-37, T-38, T-39 |
| 22 | `releaseSession` token-verified; does not release another server's session | §8.2 | 5 | RP-T-10 |
| 23 | Single-owner disconnect guard (`shuttingDown`) | §10.1 Step 1 | 5 | T-41 |
| 24 | Two-phase observer wait (Phase 1: `shuttingDown`; Phase 2: `inFlightSaves`) | §10.3 | 5, 6 | T-41, BT-03, RP-T-12 |
| 25 | BindToClose 25-second deadline with concurrent saves | §10.3 | 6 | SR-T-04, BT-06 |
| 26 | MapReady signal (SR-007) | — | 7 | SR-T-06 |
| 27 | TycoonManager nil guard after `loadPlayer` failure (SR-008) | — | 7 | SR-T-05 |
| 28 | TycoonManager `WaitForChild("MapReady", 30)` timeout (SR-007) | — | 7 | SR-T-06 |
| 29 | `GenerateGUID` failure at §5.2 handled per UDQ-3 failure protocol | §5.2, UDQ-3 | 2 | RP-T-13 |

---

## Proposed Replacement Tests (RP-T Series)

These tests have no existing entry in `test-results.md`. They are proposed here as acceptance criteria for the replacement implementation. Each must be added to `test-results.md` before Stage 2 implementation begins (Stage 1 test RP-T-11 before Stage 1). No runtime tests have been executed; all expected results reflect the Revision 18 architecture.

---

### RP-T-01: Token generated once outside callback; acquisition callback mutates no external state

| Field | Detail |
|---|---|
| ID | RP-T-01 |
| Requirements covered | #4, #5, #7 |
| Precondition | Player X triggers `loadPlayer`. |
| Setup | Instrument `loadPlayer`: record when `HttpService:GenerateGUID(false)` is called (before or after callback construction). Instrument the callback: assert no assignment to any outer variable occurs inside the callback body. After `UpdateAsync` returns, verify result-based acquisition check (not a closure flag). |
| Expected result | (a) `GenerateGUID` called exactly once, before the callback table/function is constructed. (b) Callback body performs no external assignment (`sessionVerified`, `acquired`, etc. are absent). (c) `result._session.token == capturedToken` is the sole success criterion — no closure variable consulted. |
| Failure modes | `GenerateGUID` called inside callback; closure variable set inside callback (`acquired = true`); outer check reads `sessionVerified` rather than `result._session.token`. |
| Classification | Critical. Must pass before Stage 2 approval. |

---

### RP-T-02: D-22 concurrent-load guard — same-server rejoin during active load

| Field | Detail |
|---|---|
| ID | RP-T-02 |
| Requirements covered | #6 |
| Precondition | Player X triggers `PlayerAdded` (T_A). T_A's `UpdateAsync` has not yet returned (`playerState[X] == "loading"`). Player X triggers `PlayerAdded` again (T_B — same player, e.g., rapid rejoin). |
| Setup | Studio: hold T_A's `UpdateAsync` open via mock. Fire T_B's `PlayerAdded`. Assert T_B enters the wait loop. Complete T_A's load. Assert T_B performs the pre-load presence check and then proceeds normally (or returns nil if player left). |
| Expected result | T_B does not set `playerState = "loading"` until T_A's load resolves to nil. The wait-loop exit and `playerState[X] = "loading"` assignment are non-yielding (atomic at coroutine boundary). No concurrent load state. |
| Failure modes | T_B proceeds past guard while T_A is mid-load; two concurrent `UpdateAsync` calls for the same key; `playerState` overwritten mid-load. |
| Classification | Critical. D-22 guard prevents ghost sessions from same-server rejoins. Must pass before Stage 2 approval. |

---

### RP-T-03: Snapshot capture immutability — `loadedData` mutation during autosave does not corrupt callback

| Field | Detail |
|---|---|
| ID | RP-T-03 |
| Requirements covered | #10 |
| Precondition | Player X is active with `loadedData[X].Cash = 100`. Autosave fires (`savePlayer(X)`); snapshot captured (`snapshot.Cash = 100`); `UpdateAsync` yields. |
| Setup | While `UpdateAsync` is yielded, call `addCash(X, 500)` → `loadedData[X].Cash = 600`. Let `UpdateAsync` complete. |
| Expected result | The DataStore record written by the callback reflects `Cash = 100` (the snapshot value), not `Cash = 600` (the post-mutation value). `snapshot` is a deepCopy captured before `UpdateAsync`; the callback uses `snapshot`, not `loadedData[userId]`. |
| Failure modes | Callback reads `loadedData[userId]` directly; DataStore record contains `Cash = 600`; the addCash mutation is committed prematurely before disconnect save. |
| Classification | High. Verifies the immutable-snapshot design decision in §6.1. |

---

### RP-T-04: §6.3 Step 2 dual identity check — T_A autosave completes after T_B activates on same server

| Field | Detail |
|---|---|
| ID | RP-T-04 |
| Requirements covered | #12 |
| Precondition | T_A disconnects and cleanup completes (`playerState[X] = nil`, `sessionTokens[X] = nil`). T_B activates (`playerState[X] = "active"`, `sessionTokens[X] = T_B_token`). T_A's last in-flight autosave (from before disconnect) now completes. T_A's captured token is `T_A_token`. |
| Setup | Studio: hold T_A's autosave `UpdateAsync` open via mock until after T_B's activation block completes. Assert `sessionTokens[X] == T_B_token` at the moment T_A's save-completion handler runs. |
| Expected result | §6.3 Step 2: `sessionTokens[X] == T_B_token ≠ T_A_token (captured)` → return false. T_B's `playerState` and `sessionTokens` unmodified. `inFlightSaves` decremented (Step 1) before the check. |
| Failure modes | Step 2 check not performed; `confirmedSessionLoss` for T_A causes T_B to be invalidated and kicked. |
| Classification | Critical. Guards T_B session against stale T_A completion. |

---

### RP-T-05: `disconnectSave` token mismatch — session stolen during disconnect save

| Field | Detail |
|---|---|
| ID | RP-T-05 |
| Requirements covered | #14 |
| Precondition | Player X is in "disconnecting" state. `disconnectSave` is called with captured token T_A. Before `disconnectSave`'s `UpdateAsync` callback runs, another server writes T_B's session to DataStore. |
| Setup | Studio two-server simulation: Server B acquires X's session while Server A is mid-disconnect. Assert the callback sees `current._session.token == T_B ≠ T_A`. |
| Expected result | `disconnectSave` callback returns nil → `confirmedSessionLoss = true` → `playerState = "abandoned"` → return false. T_A's disconnect snapshot is NOT written. `disconnectPlayer` skips `releaseSession` (nothing to release). |
| Failure modes | `disconnectSave` writes T_A's snapshot unconditionally; Server B's data overwritten. |
| Classification | High. Verifies `disconnectSave`'s token-verified callback. |

---

### RP-T-06: Refresh captured-token check — stale T_A refresh completes after T_B activates

| Field | Detail |
|---|---|
| ID | RP-T-06 |
| Requirements covered | #15, #16 |
| Precondition | T_A is active. `refreshSession(X)` fires; captures `local token = T_A_token`. T_A disconnects; cleanup completes; T_B activates (`sessionTokens[X] = T_B_token`, `playerState[X] = "active"`). T_A's refresh `UpdateAsync` now returns. |
| Setup | Studio: hold T_A's refresh `UpdateAsync` open via mock until T_B's activation block completes. Assert `sessionTokens[X] == T_B_token` at the moment T_A's refresh result handler runs. |
| Expected result | §7.2 dual identity check: `sessionTokens[X] == T_B_token ≠ T_A_token (captured)` → return false. T_B not invalidated. `lastRefresh[X]` not modified. |
| Failure modes | T_A's stale refresh result invalidates and kicks T_B. |
| Classification | Critical. Guards T_B against stale T_A refresh. |

---

### RP-T-07: §7.3 TTL-expiry dual identity check — T_A TTL expiry detected after T_B activates

| Field | Detail |
|---|---|
| ID | RP-T-07 |
| Requirements covered | #17 |
| Precondition | T_A's `lastRefresh[X]` is old (simulated elapsed > LOCK_TTL). T_A disconnects; cleanup completes; T_B activates (`sessionTokens[X] = T_B_token`, `playerState[X] = "active"`). T_A's refresh loop detects TTL expiry (DataStore errors persisted past LOCK_TTL). |
| Setup | Studio: instrument the TTL-expiry path in `refreshSession`; simulate persistent DataStore errors for T_A until TTL expires; activate T_B before the expiry check fires. |
| Expected result | §7.3 check: `sessionTokens[X] ~= capturedToken` (second identity check) → return false. T_B not invalidated due to T_A's stale TTL check. |
| Failure modes | TTL-expiry path skips the second identity check; T_B kicked because T_A's stale TTL triggered invalidation. |
| Classification | High. Validates the TTL-expiry path of the dual identity check. |

---

### RP-T-08: `sessionTokens` preserved through drain-timeout — §6.3 Step 2 identity valid after abandon

| Field | Detail |
|---|---|
| ID | RP-T-08 |
| Requirements covered | #19 |
| Precondition | Player X is in drain-timeout path. `disconnectPlayer` exits with `playerState[X] = "abandoned"` and `sessionTokens[X] = T_A_token` (non-nil, preserved). In-flight autosave is still running. |
| Setup | Studio: instrument `disconnectPlayer` to assert `sessionTokens[X] ~= nil` after the drain-timeout branch exits. Let the in-flight autosave complete. Assert §6.3 Step 4 fires and clears state. |
| Expected result | (a) `sessionTokens[X] == T_A_token` after drain-timeout exit (not cleared by `disconnectPlayer`). (b) When autosave completes: §6.3 Step 2: `sessionTokens[X] == T_A_token == capturedToken` → identity check passes. (c) §6.3 Step 4: `playerState == "abandoned"` and `inFlightSaves == 0` → `sessionTokens[X] = nil`, `inFlightSaves[X] = nil`, `playerState[X] = nil`. Rejoin enabled. |
| Failure modes | `sessionTokens` cleared in drain-timeout path; Step 2 check sees nil == capturedToken; stale completion modifies T_B state. |
| Classification | Critical. Validates D-20 fix. Drain-timeout path is the most complex cleanup path. |

---

### RP-T-09: D-23 active-session identity guard — stale `PlayerRemoving` for a previous player object

| Field | Detail |
|---|---|
| ID | RP-T-09 |
| Requirements covered | #20 |
| Precondition | T_A loads; `activePlayers[X] = T_A_player`; `playerState[X] = "active"`. T_A disconnects normally; full cleanup runs; `activePlayers[X] = nil`; `playerState[X] = nil`. T_B loads and activates: `activePlayers[X] = T_B_player`; `playerState[X] = "active"`. T_A's delayed `PlayerRemoving` now fires (player object = `T_A_player`). |
| Setup | Studio: instrument `disconnectPlayer`; assert which branch executes for T_A's stale `PlayerRemoving`. |
| Expected result | `disconnectPlayer(X, T_A_player)`: `playerState == "active"` branch reached; D-23 guard: `activePlayers[X] == T_B_player ≠ T_A_player` → return immediately. T_B's `sessionTokens`, `loadedData`, `playerState`, DataStore session all unmodified. |
| Failure modes | D-23 guard not present; T_A's stale disconnect proceeds with T_B's token; T_B's session saved and released by T_A; T_B left with no session while still on the server. |
| Classification | Critical. D-23 is the primary guard against stale PlayerRemoving corrupting an active session. |

---

### RP-T-10: `releaseSession` token mismatch — does not release another server's session

| Field | Detail |
|---|---|
| ID | RP-T-10 |
| Requirements covered | #22 |
| Precondition | Player X is in "disconnecting" state. `disconnectSave` returned true (data committed). `releaseSession` is called with T_A_token. Before the release `UpdateAsync` callback runs, Server B has acquired the session (T_B in DataStore). |
| Setup | Studio two-server simulation: Server B acquires X's session between Server A's `disconnectSave` and `releaseSession`. Assert the release callback sees `current._session.token == T_B ≠ T_A`. |
| Expected result | `releaseSession` callback returns nil (token mismatch) → outer check: `result == nil` → `released = true` (effectively released — another server holds it). `playerState = "released"`. Server B's DataStore session unaffected (`released = false` remains for Server B). |
| Failure modes | Callback unconditionally writes `released = true` despite token mismatch; Server B's session marked released; Server B detects ownership loss incorrectly. |
| Classification | High. Validates §8.2 token-verified release. |

---

### RP-T-11: `deepCopy` correctness — nested tables, no aliasing, no cyclic-reference crash

| Field | Detail |
|---|---|
| ID | RP-T-11 |
| Requirements covered | #3 |
| Precondition | A table with nested sub-tables matching the player-data shape: `{ Cash=100, UnlockedUpgrades={1,2,3}, RedeemedCodes={["CODE_A"]=true}, Gamepasses={PremiumSpeed=true} }`. |
| Setup | (a) `local copy = deepCopy(original)`. (b) Modify `original.UnlockedUpgrades[1] = 999`. (c) Add `original.RedeemedCodes["CODE_B"] = true`. (d) Assert `copy` values. |
| Expected result | `copy.Cash == 100`. `copy.UnlockedUpgrades[1] == 1` (not 999 — no aliasing). `copy.RedeemedCodes["CODE_B"] == nil` (not propagated). `copy` is a fully independent table. |
| Failure modes | `copy.UnlockedUpgrades` is the same table reference as `original.UnlockedUpgrades`; mutation of original corrupts the snapshot passed to the callback. |
| Classification | Critical. `deepCopy` is called in every save callback and every snapshot. If it aliases nested tables, all snapshot-based correctness guarantees break. Must pass before Stage 1 is considered complete. |

---

### RP-T-12: Two-phase observer wait — Phase 1 and Phase 2 exercised independently through drain-timeout path

| Field | Detail |
|---|---|
| ID | RP-T-12 |
| Requirements covered | #24 |
| Precondition | Player X is active with one autosave in-flight (`inFlightSaves[X] = 1`). T_C calls `disconnectPlayer(X, T_C_player)` and wins the single-owner guard: `shuttingDown[X] = true`. Concurrently, T_A's `PlayerRemoving` fires (`player == T_A_player`, stale) and enters `disconnectPlayer(X, T_A_player)`. |
| Setup | Studio instrumented with explicit yielding: (1) T_C enters drain wait; drain timeout fires (5s elapsed, autosave still running); T_C clears `shuttingDown[X] = nil` and transitions `playerState[X] = "abandoned"` before exiting — `inFlightSaves[X]` is still 1 at this point. (2) T_A is confirmed blocked in Phase 1 (waiting for `shuttingDown[X] == nil`). Assert T_A does not proceed to Phase 2 until after Step (1) above completes. (3) T_A's Phase 1 wait exits (`shuttingDown` is nil). T_A checks Phase 2: `inFlightSaves[X] == 1 > 0` → T_A enters Phase 2 wait. Assert T_A has not yet returned. (4) The outstanding autosave `UpdateAsync` completes. `inFlightSaves[X]` decrements to 0. (5) T_A's Phase 2 wait exits. T_A returns. |
| Expected result | (a) T_A does not exit Phase 1 until `shuttingDown[X]` is nil — it does not race ahead because `inFlightSaves > 0`. (b) T_A does not exit Phase 2 until `inFlightSaves[X] == 0`. (c) T_A returns AFTER both Phase 1 and Phase 2 clear sequentially, never before. (d) T_A performs no mutations: `sessionTokens[X]`, `loadedData[X]`, `playerState[X]`, and `activePlayers[X]` are unmodified by T_A's observer path. |
| Failure modes | T_A returns after Phase 1 alone (while `inFlightSaves[X] > 0`); T_A proceeds to Phase 2 before T_C has exited the drain-timeout branch; T_A modifies any session state; T_A races with T_C to clear `shuttingDown`. |
| Distinguishes from | T-41 covers Phase 1 (single-owner guard) in the normal non-timeout disconnect path. BT-03 covers Phase 2 (in-flight save counted) in the BindToClose shutdown context. RP-T-12 covers both phases exercised sequentially through the drain-timeout path in the concurrent-observer context. |
| Classification | High. The drain-timeout path is the most complex lifecycle path. Phase 2 is only reachable when T_C exits with `inFlightSaves > 0`, which only happens via drain-timeout. Without this test, Phase 2 of the observer wait is not specifically covered for the concurrent-disconnect scenario. |

---

### RP-T-13: `GenerateGUID` failure at §5.2 — failed-state slot management and clean rejoin

| Field | Detail |
|---|---|
| ID | RP-T-13 |
| Requirements covered | UDQ-3 failure protocol; Stage 2 §5.2 error path |
| Precondition | `playerState[X] = nil` before the call. No session in DataStore for userId X. |
| Setup | Mock `HttpService:GenerateGUID` to raise on the first call for userId X. Fire `PlayerAdded` for userId X (triggers `loadPlayer(X)`). |
| Expected state | (a) `playerState[X] = "failed"` (not `"loading"` — slot not stuck indefinitely). (b) `loadedData[X] = nil` (never set; activation never ran). (c) `sessionTokens[X] = nil` (never set). (d) `activePlayers[X] = nil` (activation never ran). |
| DataStore behavior | No `UpdateAsync` call issued for userId X. Token generation failed before callback construction; no acquisition attempt. |
| Kick behavior | Player X is kicked with a load-failure message before or immediately after `playerState = "failed"` is set. |
| Cleanup behavior | `PlayerRemoving` fires for X → `disconnectPlayer(X, player)` → D-21 guard: `playerState == "failed"` → identity-independent cleanup → `playerState[X] = nil`, `invalidated[X] = nil`. Slot cleared. |
| Rejoin behavior | After D-21 cleanup, a fresh `PlayerAdded` for userId X enters `loadPlayer` normally. `playerState[X]` is nil (D-22 guard passes). Assuming `GenerateGUID` now succeeds, load proceeds to full acquisition and activation. |
| Failure modes | (a) `playerState[X] = "loading"` after the error (permanent slot block — subsequent loads wait LOAD_WAIT_TIMEOUT, then are kicked; slot never frees). (b) `playerState[X]` cleared to nil immediately by error handler (slot vacated before D-21 cleanup, allowing race with concurrent load). (c) `UpdateAsync` issued with no token (undefined DataStore behavior). (d) Default data written to DataStore (data corruption). |
| Separation | Covers §5.2 per-player GUID failure only. Module-initialization JOB_ID failure (startup) is a separate path: it propagates as an `error()` before any handler registration and is not covered here. |
| Classification | High. A "loading" slot that never clears permanently breaks future loads for this userId on this server for the duration of the server process. Must pass before Stage 2 is considered complete. |

---

## Unresolved Design Questions

### UDQ-1: Cash flush on disconnect (SR-009)

**Classification: Explicitly deferred — Phase 2.**

**Issue:** b05aa20 and 22a5bb9 do not perform an explicit cash/income flush before the disconnect snapshot. If income ticks fire in the last autosave interval, the final disconnect save may miss up to `AUTOSAVE_INTERVAL` seconds of cash accumulation.

**Impact:** Data loss of up to 1 autosave interval at disconnect (consistent with original b05aa20 behaviour; not a regression from that candidate).

**Decision needed:** Should the disconnect path explicitly call a final income-flush routine before `snapshot = deepCopy(loadedData[userId])` in §10.1 Step 4? This requires coordination with the income system (outside `PlayerDataManager`).

**Current position:** Not addressed in Revision 18 architecture. Deferred to Phase 2 — requires cross-module income-system design that is out of scope for Phase 1 `PlayerDataManager`. Phase 1 implementation does not need to resolve this. No Phase 1 test coverage required.

---

### UDQ-2: ProcessReceipt idempotency (SR-010)

**Classification: Explicitly deferred — Phase 2.**

**Issue:** `MarketplaceService.ProcessReceipt` is not implemented in `PlayerDataManager`. If a purchase receipt fires during disconnect or session loss, the receipt callback may read nil from `getData` and return `Enum.ProductPurchaseDecision.NotProcessedYet`, causing Roblox to retry indefinitely or drop the receipt.

**Impact:** Potential purchase receipt loss or duplicate grant.

**Decision needed:** Should Phase 1 include a `ProcessReceipt` stub that queues receipts for processing after re-authentication? Or is receipt handling fully deferred to a Phase 2 economy system?

**Current position:** Not in scope for Phase 1 based on the Revision 18 architecture document. Deferred to Phase 2 economy system. No Phase 1 implementation or test coverage required. Explicit Phase 2 scope confirmation required before that phase begins.

---

### UDQ-3: Studio token-generation fallback — collision analysis and disposition

**Classification: Implementation requirement — fallback must be collision-resistant before Stage 1 ships.**

**Issue:** §3 of the Revision 18 architecture defines the fencing-token generation as:

```lua
token = HttpService:GenerateGUID(false)   -- primary path (pcall)
-- fallback if pcall fails:
token = tostring(math.random(1e15)) .. "_" .. JOB_ID
```

The fallback fires when `HttpService:GenerateGUID(false)` raises an error. The token is the SOLE correctness anchor for DataStore ownership. The fallback must be collision-resistant for the ownership invariant to hold on every code path.

**Collision analysis:**

*Can two Studio sessions generate the same token from the fallback?*

Yes, with certainty under same-second launch:

- In Studio, `game.JobId` = `""` (empty string). The fallback becomes `tostring(math.random(1e15)) .. "_"` — the JOB_ID suffix contributes zero entropy.
- Roblox/Luau's `math.random` uses a seeded PRNG. The seed is NOT guaranteed to differ across Studio sessions started within the same second. If the seed is time-based at second granularity (`os.time()`), two sessions started within the same second receive the same seed and produce the same first value from `math.random(1e15)`.
- With JOB_ID empty, both tokens are `"<same number>_"` — identical.
- BT-07 ("Studio JOB_ID uniqueness under same-second launch") exists precisely because this collision is a known concern.

*Does the fallback fire in production or normal Studio use?*

No. §15 Risk 3 (architecture) is confirmed downgraded to non-issue: `HttpService:GenerateGUID(false)` carries no `Network` capability — it is a local UUID operation that works in Studio without HTTP enabled and cannot fail under normal conditions. The `pcall` is defensive programming only. The fallback does not execute in practice.

*What is the impact if the fallback fires with a colliding token?*

The token appears in `_session.token` in DataStore and in `capturedToken` in the callback closure. §5.3 idempotent-retry check: `ourRetry = (sess.token == token)`. If Server A and Server B both derive the same token T:
- Server A writes `_session.token = T` during acquisition.
- Server B reads the record and evaluates `sess.token == T == capturedToken(B)` → true.
- Server B concludes it already owns the session (idempotent-retry path), skips the TTL check, and proceeds as if it is the session owner.
- **Both servers hold the session simultaneously.** All subsequent saves from both servers overwrite each other with no ownership verification. Player data is undefined.

This is a full ownership invariant break — not merely a diagnostic error.

*Does the fallback matter given it cannot fire?*

Yes, for two reasons:
1. If the invariant `token is globally unique` has an exception (even a theoretical one), Stage 8 regression tests cannot state the invariant without qualification, and future maintainers may unknowingly create conditions that cause the exception to fire.
2. BT-07 as written tests Studio JOB_ID, not token uniqueness per se. Without a correct fallback, BT-07 cannot be written to test the full token-generation path.

**Required fix:**

Call `HttpService:GenerateGUID(false)` directly with no pcall and no fallback. The function is confirmed to not require HTTP (§15 Risk 3 downgraded). There is no valid fallback: a predictable random token breaks the token-uniqueness invariant, which is the sole correctness anchor for DataStore ownership. `os.clock() + os.time() + math.random()` is not acceptable because it is predictable under known seeding conditions and does not provide a correctness guarantee for the token-uniqueness invariant.

```lua
-- Stage 1 required implementation:
local token = HttpService:GenerateGUID(false)
-- NO pcall. NO fallback.
```

**`GenerateGUID` failure handling:**

If `GenerateGUID` raises an error (unexpected; confirmed not to occur in practice):

1. The error must be caught at the `loadPlayer`/`PlayerAdded` boundary — not inside the callback, not inside the retry loop.
2. `playerState[userId]` must be set to `"failed"` (the existing terminal state that blocks all save paths). Do not leave it as `"loading"`.
3. `loadedData[userId]` must remain nil (no data was loaded; nothing to clear).
4. `sessionTokens[userId]` must remain nil (no token was assigned).
5. The player must be kicked with a load-failure message. No default data is saved or assigned.
6. `PlayerRemoving` fires → `disconnectPlayer` → D-21 terminal-state cleanup path (identity-independent, as for all "failed" state) → `playerState[userId] = nil`. The slot becomes available for a future rejoin.
7. This is not retried. There is no safe path to activate without a valid, cryptographically unique token.

The `"failed"` state assignment in step 2 is critical: if `playerState` were cleared to nil immediately, a concurrent load on the same server (before the kick clears the player) could start before `PlayerRemoving` fires and before the slot is cleanly vacated. The terminal-state path through `disconnectPlayer` is the correct cleanup mechanism.

**Current position:** Stage 1 implementation requirement. `loadPlayer` must call `GenerateGUID` directly. If the call errors, the failure handling protocol above applies. No fallback token of any kind is permitted. Stage 1 is not complete until RP-T-01 passes (token generated outside callback) and BT-07 passes (no two sessions hold the same token).

---

### §5.3 Idempotency Decision Record

**Status: DECISION REQUIRED before Stage 2.**

This record documents both alternatives for the §5.3 acquisition callback `ourRetry` check. The decision-maker must select one alternative and record it here with explicit written approval before Stage 2 implementation begins.

---

#### Alt 1 — Token-only check (current accepted architecture)

**Check:** `ourRetry = (sess.token == token)`

**Rationale:** Relies on 2^-122 token collision probability from `HttpService:GenerateGUID(false)`. If token uniqueness is guaranteed, the scenario where two independent servers share the same token is structurally unreachable.

**Consequences:**
- Scenario B (BT-07a) is a theoretical vulnerability, not an exploitable one in practice.
- No change to architecture §5.3.
- Simpler callback code.

**Required tests:** BT-07a Scenario A (legitimate idempotent retry still works), BT-07b (Studio token uniqueness confirmed).

---

#### Alt 2 — Compound check with jobId (defense-in-depth)

**Check:** `ourRetry = (sess.token == token AND sess.jobId == JOB_ID)`

**Rationale:** Makes the independent-server collision scenario (Scenario B) structurally impossible even under token collision. `JOB_ID` is now also a GenerateGUID value (see JOB_ID constants block), providing a second independent 2^-122 factor. Combined collision probability: 2^-244.

**Consequences:**
- Requires explicit update to architecture §5.3 (the architecture document currently has the token-only check).
- Architecture §5.3 must be revised before Stage 2 implementation begins.
- Scenario A (legitimate idempotent retry) is unaffected: same server means `sess.jobId == JOB_ID` holds.
- Recommended in `idempotency-gap-proposal.md`.

**Required tests:** BT-07a Scenario A (verify legitimate retry still passes with jobId check added), BT-07a Scenario B (verify independent server with injected same token is rejected by jobId check), BT-07b (Studio session uniqueness — both token and jobId differ).

---

#### Decision (fill in before Stage 2)

> **Selected alternative:** [ Alt 1 / Alt 2 — to be filled in by authorized reviewer ]
>
> **Rationale:** [ To be filled in ]
>
> **Architecture §5.3 update required:** [ Yes (Alt 2) / No (Alt 1) ]
>
> **Authorization record:** [ Name, date, reference ]

---

**BT-07 revised definition (to be applied to `test-results.md` in Stage 8):**

The existing BT-07 definition in `test-results.md` tests JOB_ID printing and suggests `os.time()` as a fix. That definition is insufficient: it does not test token collision at the ownership level. Stage 8 must replace it with the following two-part definition. The two parts are independent and both required.

---

#### BT-07a — Deterministic collision unit test

**Relevant architecture pseudocode (§5.3):**

```lua
-- Acquisition callback — the decisive check for the idempotent-retry path:
if not sessionExpired and not sessionReleased then
    if sess.token == token then
        -- Idempotent retry: our write succeeded but ack was lost. Fall through.
    else
        return nil  -- session held by another server or invocation
    end
end
```

The check is `sess.token == token` only. `sess.jobId` is NOT consulted in the idempotent-retry branch.

BT-07a covers two distinct scenarios that the current check handles differently:

##### Scenario A — Legitimate idempotent retry (same server, same invocation)

| Field | Detail |
|---|---|
| Test type | Deterministic unit test |
| Precondition | Server A, `JOB_ID = "SERVER_A"`. `loadPlayer(X)` generates `token = T_FIXED`. First `UpdateAsync` write succeeds (`_session.token = T_FIXED, jobId = "SERVER_A"`) but the ack is lost. Roblox retries the callback. |
| Setup | Inject `T_FIXED` as the captured token. Second callback invocation receives the already-written record. `sess.token = T_FIXED`, `sess.jobId = "SERVER_A"`. Architecture check: `sess.token == T_FIXED == token` → `ourRetry = true`. |
| Expected result | Callback re-writes the record (no-op). `result._session.token == T_FIXED` → `loadPlayer` activates. No duplicate session created — this is a single load invocation recovering from a lost ack. `playerState[X] = "active"` attributed to exactly one invocation. |
| Failure condition | Load fails despite the record already carrying this server's token; player kicked when they should activate. |
| Classification | High. Verifies the idempotent-retry path works correctly for its intended purpose. |

##### Scenario B — Independent server collision (different server, injected same token)

| Field | Detail |
|---|---|
| Test type | Deterministic unit test |
| Precondition | Server A activated with `token = T_FIXED`, `JOB_ID = "SERVER_A"`. DataStore record: `_session = { token = T_FIXED, jobId = "SERVER_A", ... }`. `playerState[X] = "active"` on Server A. Server B starts independently with `JOB_ID = "SERVER_B"` and is injected with the same token value `T_FIXED` (simulating a collision). Session B is live (not TTL-expired, not released). |
| Setup | Server B runs acquisition callback. `sess.token = T_FIXED`, `sess.jobId = "SERVER_A"`. Architecture check: `sess.token == T_FIXED == token` → `ourRetry = true` (Server B passes the idempotent-retry branch despite being an independent server). |
| Expected result per architecture | ⚠ **Architecture gap.** The current `§5.3` callback returns to the write-through path and writes `_session = { token = T_FIXED, jobId = "SERVER_B", ... }`. `result._session.token == T_FIXED` → Server B activates. Both Server A and Server B hold `playerState[X] = "active"` for the same userId simultaneously. This is the dual-active failure mode. |
| Required behaviour | Server B must NOT activate. The callback must return nil when `sess.jobId ~= JOB_ID` even if `sess.token == token`. Two sessions cannot both become active for the same userId. |
| Architecture clarification required | **The accepted architecture (Revision 18 §5.3) does not distinguish Scenario A from Scenario B.** The idempotent-retry check `sess.token == token` relies solely on cryptographic token uniqueness (2^-122 collision probability with `GenerateGUID`) to make Scenario B unreachable in practice. If the invariant `token is globally unique` holds, Scenario B cannot occur and the missing jobId check is irrelevant. However, the check `ourRetry = (sess.token == token AND sess.jobId == JOB_ID)` would make the distinction explicit and provide defence-in-depth without changing valid behaviour. **This must be resolved as an architecture clarification before Stage 2.** Do not implement either option until the architecture review approves one. Architecture.md must not be changed without explicit authorization. |
| Failure condition | Server B activates independently while Server A is still active; `playerState[X] = "active"` on two servers simultaneously; `sessionTokens[X]` on both servers; subsequent saves overwrite each other. |
| Classification | Critical — architecture clarification required before Stage 2 implementation. |

---

#### BT-07b — Studio integration test

| Field | Detail |
|---|---|
| ID | BT-07b |
| Test type | Studio integration test — two simultaneous Studio sessions |
| Purpose | Prove that in the actual Studio environment, two sessions started within the same second generate different tokens from `HttpService:GenerateGUID(false)`, and that neither session's acquisition callback triggers the `ourRetry` path from the other's DataStore record. |
| Precondition | Two Studio sessions (`S1`, `S2`) start within the same second. No pcall, no fallback — `GenerateGUID` is called directly in both. |
| Setup | In both sessions, instrument `loadPlayer` to print the generated `capturedToken` to output immediately after generation (before the callback is constructed). |
| Action | Load the same test userId on both Studio sessions simultaneously. Collect `capturedToken` from each session's output. |
| Expected result | (a) Both tokens are RFC 4122 UUID strings (36 characters, format `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`). (b) `S1.capturedToken ~= S2.capturedToken` — they differ. (c) Neither session's acquisition callback evaluates `ourRetry = true` from the other session's DataStore record. (d) `playerState[X]` is "active" under at most one session at any given time — the second session is serialized by the D-22 guard or wins acquisition only after the first's session ends. |
| Failure condition | Tokens are identical; either session's `ourRetry` path is triggered by the other's record; `playerState[X] = "active"` on both sessions simultaneously. |
| Classification | High. Validates the Studio environment specifically, confirming `GenerateGUID` produces distinct UUIDs even under same-second launch. Must pass in Stage 8. |

---

### UDQ-4: `deepCopy` implementation

**Classification: Implementation requirement — must be delivered in Stage 1 before Stage 2 begins.**

**Issue:** Revision 18 pseudocode uses `deepCopy(t)` throughout. The b05aa20 candidate does not implement a `deepCopy` function; it uses direct table assignment in some places, risking aliased writes.

**Decision needed:** Confirm that a correct recursive `deepCopy` (handling nested tables but not cyclic references) is included in the replacement. Array-type fields (`UnlockedUpgrades`, `RedeemedCodes`, `Gamepasses`) require deep copy to prevent aliased mutation.

**Current position:** `deepCopy` must be implemented in Stage 1 as a module-local helper before any callback or snapshot code is written. It is now explicit requirement #3 in the traceability matrix with proposed test RP-T-11. Stage 1 is not complete until RP-T-11 passes. This is a hard dependency for stages 2–8.

---

### UDQ-5: `LOAD_WAIT_TIMEOUT` kick message wording

**Classification: Non-blocking product decision — does not affect correctness or test outcomes.**

**Issue:** §5.1 specifies `kick("Your data is still loading. Please wait and rejoin.")` when the D-22 wait expires and state did not become nil. Confirm this message is acceptable as the player-facing string, or specify a different string.

**Decision needed:** Final kick message strings for all error paths (load failure, session stolen, data loading timeout, session loss).

**Current position:** Architecture Revision 18 uses placeholder strings. This decision does not block any stage. Strings should be finalized before Stage 2 implementation begins but have no impact on session-correctness logic, test outcomes, or DataStore behaviour. A placeholder is acceptable during stages 1–2 for test purposes.

---

## Open b05aa20 Findings Not Addressed by This Plan

The following b05aa20 findings are structural and are resolved by the Stage 1–6 replacement:

| Finding ID | Resolved by Stage |
|---|---|
| D-1 (two-DataStore design) | Stage 1 |
| D-6 (closure mutation in acquisition) | Stage 2 |
| D-7 (stale `now` capture before UpdateAsync) | Stage 2 |
| D-8 (unconditional write in savePlayer) | Stage 3 |
| D-9 (refreshLock mismatch ignored by caller) | Stage 4 |
| D-20 (sessionTokens cleared too early) | Stage 5 |
| D-21 (terminal-state cleanup) | Stage 5 |
| D-22 (same-server rejoin during active load) | Stage 2 |
| D-23 (active-session identity guard) | Stage 5 |
| D-24 (invalidated-state identity guard) | Stage 5 |
| SR-005 (autosave uses SetAsync without ownership check) | Stage 3 |
| SR-006 (no session refresh; lock TTL would expire) | Stage 4 |
| SR-009 (cash flush on disconnect) | UDQ-1 (deferred) |
| SR-010 (ProcessReceipt idempotency) | UDQ-2 (deferred) |

---

## Implementation Authorization Gate

This plan is documentation-only. No application source code has been modified. Implementation of any stage requires:

1. Independent review of this plan.
2. Explicit written authorization to proceed.
3. Confirmation of UDQ-1 through UDQ-5 disposition before or during Stage 1.
4. **§5.3 idempotency-gap architecture decision** (`idempotency-gap-proposal.md`) independently reviewed and one alternative (Alt 1 or Alt 2) explicitly approved in writing **before Stage 2 begins**. Stage 1 may proceed without this approval, but Stage 2 must not begin until this decision is on record. The acquisition callback (§5.3) cannot be correctly implemented without knowing whether the `ourRetry` check requires `sess.jobId == JOB_ID`. See BT-07a Scenario B and the §5.3 Idempotency Decision Record below for the full decision framework.

After authorization, stages must be implemented in order (each stage depends on the previous). Each stage should be independently reviewed before the next begins.
