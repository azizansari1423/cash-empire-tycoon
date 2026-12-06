# Phase 1 Candidate Review — commit b05aa20

**Review date:** 2026-11-25
**Commit:** `b05aa20e3bdb82a4b842e4d1131cd11a16b37170`
**Parent:** `22a5bb9298ff35df1a2ad518aab7fe0bf8b729a6`
**Branch:** `feature/phase-1-data-foundation`
**Architecture baseline:** Revision 18 (accepted)
**Reviewer:** Claude Sonnet 4.6 (independent, read-only)

> **Method:** All source was read exclusively via `git show b05aa20:<path>`. The working tree
> was not checked out, switched, or modified. No runtime tests were executed.

---

## Commit Identity and Blob SHAs

| File | Blob at 22a5bb9 | Blob at b05aa20 | Changed |
|---|---|---|---|
| `PlayerDataManager.lua` | `68231a1` | `74efd5b` | **Yes** |
| `TycoonManager.server.lua` | `926b5a5` | `bf2bde3` | **Yes** |
| `MapBuilder.server.lua` | `98229cb` | `1b35993` | **Yes** |
| `ShopHandler.lua` | `192f3fa` | `192f3fa` | No |
| `LeaderboardServer.server.lua` | `ddf4e116` | `ddf4e116` | No |
| `DropperSystem.lua` | `fa0a643` | `fa0a643` | No |
| `VehicleSystem.server.lua` | `139cd88` | `139cd88` | No |

Three files changed. The review is focused on the three modified files; unchanged files are
re-assessed only where their interaction with the new code is relevant.

---

## Overview of Changes in b05aa20

### `PlayerDataManager.lua` (full rewrite)
- Added `LockStore` (`TycoonSessionLocks_v1` DataStore) for session-exclusive locking.
- Added `loadFailed` and `activeLocks` per-player tables.
- Three-case load distinction: DataStore error → kick; `nil` → new player; table → merge.
- `acquireLock` / `releaseLock` / `refreshLock` using `LockStore:UpdateAsync`.
- Lock refresh loop running every 20 s.
- `savePlayer` uses `PlayerStore:UpdateAsync` with `withRetry` (3 attempts, linear backoff).
- Autosave spawns concurrent `task.spawn` per player.
- `BindToClose` uses concurrent saves with 25 s deadline and `savingCount` counter.
- Dead Heartbeat handler removed.

### `TycoonManager.server.lua` (targeted fixes)
- `ServerStorage:WaitForChild("MapReady", 30)` blocks until MapBuilder signals readiness.
- Module-level `plotsFolder` reference replaces redundant `FindFirstChild("Plots")` calls.
- Nil guard after `loadPlayer`: `if not data then return end`.

### `MapBuilder.server.lua` (readiness signal)
- After building all plots, writes `ServerStorage.MapReady` BoolValue.

---

## Assessment of Previously Identified Defects (D-1 through D-24 and SR-series)

### D-1 — Two-DataStore Architecture · **OPEN (Critical)**

**Architecture requirement (§1):** `_session` metadata must be embedded inside
`TycoonPlayerData_v1`. All lock operations must be a single `UpdateAsync` on that one key.
There is no cross-key atomic operation in Roblox DataStores.

**b05aa20 source:**
```lua
local PlayerStore = DataStoreService:GetDataStore("TycoonPlayerData_v1")
local LockStore   = DataStoreService:GetDataStore("TycoonSessionLocks_v1")
```
`acquireLock` writes to `LockStore`; data is read from `PlayerStore:GetAsync`. These are
two separate network operations with no atomicity guarantee. Another server can read and
write `PlayerStore` between the two calls.

**Status: NOT FIXED.** The fundamental two-DataStore design remains.

---

### D-2 — Unconditional Save Write · **OPEN (Critical)**

**Architecture requirement (§6.2):** The `UpdateAsync` save callback must verify
`current._session.token == capturedToken` and return `nil` on mismatch.

**b05aa20 source** (`savePlayer`):
```lua
local ok = withRetry(function()
    PlayerStore:UpdateAsync(userId, function(_current)
        -- This server holds the session lock and is authoritative for this player.
        -- Write the in-memory copy unconditionally.
        return data
    end)
end, ...)
```
`_current` is ignored. The comment's assumption that this server "holds the lock" is
invalidated whenever the lock has been stolen (see B-C-03). There is no `_session` field
in `data` to compare against, and no `capturedToken` exists.

**Status: NOT FIXED.** Write remains unconditional.

---

### D-3 — Closure Mutation in UpdateAsync Callback · **OPEN (Medium)**

**Architecture requirement:** Callback must be pure. All values used in the returned record
must be computed inside the callback.

**b05aa20 source** (`acquireLock`):
```lua
local acquired = false
local now      = os.time()           -- captured BEFORE UpdateAsync
local ok, err = pcall(function()
    LockStore:UpdateAsync(userId, function(current)
        ...
        acquired = true              -- mutation inside callback
        return { jobId = JOB_ID, timestamp = now, released = false }
    end)
end)
```
`now` is captured before the `UpdateAsync` call. If the callback is retried after a
lost-ack (DataStore Case C/D), the lock record is written with a stale timestamp. The
boolean mutation is idempotent but architecturally incorrect.

**Status: NOT FIXED.**

---

### D-4 through D-11 — Session Lifecycle, Token Fencing, Snapshot · **OPEN (Critical)**

These defects require the full session lifecycle architecture:

| Requirement | Present in b05aa20? |
|---|---|
| `_session` metadata in `TycoonPlayerData_v1` | **No** |
| Per-session GUID (fencing token) | **No** |
| `playerState` state machine | **No** |
| `activePlayers` table | **No** |
| `sessionTokens` table | **No** |
| `inFlightSaves` counter | **No** |
| `shuttingDown` flag | **No** |
| `disconnectPlayer` function | **No** |
| `getData` blocked after `"invalidated"` | **No** |
| Save snapshot (`deepCopy` before `UpdateAsync`) | **No** |

None of these exist. All findings from D-4 through D-11 (and the later equivalents through
D-24) describe a system that b05aa20 does not implement.

**Status: ALL OPEN.**

---

### D-23 — Active-Session Identity Guard · **ABSENT**

**Architecture requirement (Revision 17 §8):** `activePlayers[userId] ~= player` checked
before active-session disconnect code.

**b05aa20:** No `activePlayers` table. No `disconnectPlayer` function. PlayerRemoving calls
`savePlayer` directly with no ownership check on the Player object.

**Status: ABSENT — cannot be assessed as fixed or broken; underlying system does not exist.**

---

### D-24 — Invalidated-Session Identity Guard · **ABSENT**

**Architecture requirement (Revision 18 §8):** `activePlayers[userId] ~= player` checked
at the start of the `"invalidated"` cleanup branch.

**b05aa20:** Same as D-23 — no `disconnectPlayer`, no `activePlayers`, no `"invalidated"` state.

**Status: ABSENT.**

---

### SR-001 — Failed Load Indistinguishable from New Player · **FIXED ✓**

**b05aa20 source** (`loadPlayer`):
```lua
if not loadOk then
    loadFailed[userId] = true
    activeLocks[userId] = nil
    releaseLock(userId)
    player:Kick("Your data could not be loaded...")
    return nil
end
...
if raw ~= nil then
    -- Existing player: merge
else
    -- New player: deepCopy(DEFAULT_DATA)
end
```
Error case → kick, guard set, nil returned. New player (`raw == nil`) → `DEFAULT_DATA`.
Existing player (`raw ~= nil`) → merge. Three-case distinction is correctly implemented.

**Status: FIXED.**

---

### SR-003 — `savePlayer` Does Not Block After Failed Load · **FIXED ✓**

**b05aa20 source** (`savePlayer`):
```lua
if loadFailed[userId] then
    warn("[DataManager] Refusing to save " .. player.Name .. " — load was not successful.")
    return false
end
```
Explicit `loadFailed` guard before any DataStore call.

**Status: FIXED.**

---

### SR-004 — BindToClose Sequential Saves with No Timeout · **FIXED ✓**

**b05aa20 source** (`BindToClose`):
```lua
for _, player in ipairs(Players:GetPlayers()) do
    savingCount += 1
    local userId = tostring(player.UserId)
    task.spawn(function()
        PlayerDataManager.savePlayer(player)
        releaseLock(userId)
        savingCount -= 1
    end)
end
local deadline = os.clock() + 25
while savingCount > 0 and os.clock() < deadline do
    task.wait(0.1)
end
if savingCount > 0 then
    warn("[DataManager] BindToClose: shutdown deadline reached with " ...)
end
```
Concurrent spawns, 25 s deadline, explicit warning on timeout.

**Status: FIXED** for the BindToClose-initiated saves. See B-H-02 for the in-flight
autosave tracking gap.

---

### SR-007 — No MapBuilder Readiness Check · **FIXED ✓**

**MapBuilder.server.lua (b05aa20, final lines):**
```lua
local mapReadySignal = Instance.new("BoolValue")
mapReadySignal.Name   = "MapReady"
mapReadySignal.Value  = true
mapReadySignal.Parent = game:GetService("ServerStorage")
```

**TycoonManager.server.lua (b05aa20, lines 15–21):**
```lua
local _mapReady = ServerStorage:WaitForChild("MapReady", 30)
if not _mapReady then
    error("[TycoonManager] FATAL: MapBuilder did not signal readiness within 30 seconds.")
end
local plotsFolder = workspace:WaitForChild("Plots", 5)
```
Explicit signal and wait with 30 s timeout. Fatal error on timeout prevents silent failure.

**Status: FIXED.**

---

### SR-008 — PlayerAdded Continues After Failed Load · **FIXED ✓**

**b05aa20 source** (`PlayerAdded`):
```lua
local data = PlayerDataManager.loadPlayer(player)
if not data then return end  -- player was kicked due to load failure
```
Nil guard present immediately after `loadPlayer`.

**Status: FIXED.**

---

### SR-011 — Dead Heartbeat Handler · **FIXED ✓**

No `RunService.Heartbeat:Connect` present in b05aa20's `PlayerDataManager.lua`.

**Status: FIXED.**

---

### SR-012 — Leaderboard Writes Zeros After Failed Load · **FIXED ✓**

After a failed load, `loadedData[userId]` is never set (loadPlayer returns nil without
writing to `loadedData`). `PlayerDataManager.getData` returns nil. `LeaderboardServer`'s
`if data then` guard correctly skips the leaderboard write.

**Status: FIXED.**

---

## New Findings — b05aa20 Specific

### B-C-03 · Critical — Lock Theft Silently Ignored; Session Continues After Ownership Loss

**File:** `PlayerDataManager.lua` — `refreshLock` function

**Source:**
```lua
local function refreshLock(userId)
    pcall(function()
        LockStore:UpdateAsync(userId, function(current)
            if current and current.jobId == JOB_ID and not current.released then
                return { jobId = JOB_ID, timestamp = os.time(), released = false }
            end
            return nil   -- not our lock; leave unchanged — no action taken
        end)
    end)
end
```
When another server has stolen the lock (`current.jobId ~= JOB_ID`), the callback returns
nil. The `pcall` succeeds. `refreshLock` returns. The caller (the refresh loop) does not
inspect the return value. `activeLocks[userId]` remains `true`. Future autosaves proceed.

**Expected behaviour (architecture §7.2–§7.3):** A refresh callback that returns nil
(ownership lost) must set `confirmedSessionLoss = true`, transition `playerState` to
`"invalidated"`, and kick the player. The session must not continue.

**Failure scenario:**
> Server A holds Player X. Server B connects and, after 60 s (LOCK_TTL), steals X's lock.
> Server A's next refresh fires: callback returns nil. Server A's refresh loop does nothing.
> Server A continues autosaving. Server A's save overwrites Server B's data unconditionally
> (D-2 is also open). Server B's session is silently corrupted.

**Status: PROVEN FROM SOURCE. Critical.**

---

### B-C-04 · Critical — No `_session` Token in DataStore Record; No GUID Fencing

**File:** `PlayerDataManager.lua` — `savePlayer`, `DEFAULT_DATA`

No `_session` field anywhere. `savePlayer` callback: `return data` where `data` is the
game-data table. The DataStore record for any player never contains a `token`, `since`, or
`server` field. There is no per-session GUID, no capturedToken variable anywhere in the file.

**Expected behaviour (architecture §5.3):** The DataStore record must embed
`_session = { token = GUID, since = os.time(), server = JOB_ID }`. All write callbacks
must check `current._session.token == capturedToken`. Without this, no ownership
verification is possible at the data layer.

**Status: PROVEN FROM SOURCE. Critical.**

---

### B-C-05 · Critical — No Lifecycle State Machine; No activePlayers, sessionTokens, inFlightSaves

**File:** `PlayerDataManager.lua` (entire file)

A grep of the full file finds none of these identifiers: `playerState`, `activePlayers`,
`sessionTokens`, `inFlightSaves`, `shuttingDown`, `invalidated`, `disconnectPlayer`.

The save path is stateless with respect to session ownership. All multi-session protection
(D-23, D-24, §6.3 Step 4, deferred cleanup, single-owner disconnect) depends on this
infrastructure. It is entirely absent.

**Status: PROVEN FROM SOURCE. Critical.**

---

### B-H-02 · High — BindToClose `savingCount` Excludes Pre-Existing In-Flight Autosaves

**File:** `PlayerDataManager.lua` — `BindToClose` and autosave loop

The autosave loop:
```lua
task.spawn(function()
    while true do
        task.wait(60)
        for _, player in ipairs(Players:GetPlayers()) do
            task.spawn(function()
                PlayerDataManager.savePlayer(player)
            end)
        end
    end
end)
```
Each `task.spawn` for `savePlayer` runs concurrently and independently. When `BindToClose`
fires, any in-flight autosave `task.spawn` is not reflected in `savingCount`. The 25 s
deadline may expire and BindToClose may return while autosave coroutines are still writing.

**Expected behaviour (architecture §9):** An `inFlightSaves[userId]` counter must be
incremented before every `UpdateAsync` call and decremented on completion. BindToClose
must wait until all `inFlightSaves` reach zero.

**Failure scenario:**
> At t=59s, autosave loop spawns 20 concurrent saves (task.spawn). At t=60s, server begins
> shutdown; BindToClose fires with `savingCount = 0` (no players since it ticks past
> deadline immediately). BindToClose returns at once. The 20 in-flight autosave coroutines
> are killed mid-UpdateAsync. Data loss for all 20 players.

**Status: PROVEN FROM SOURCE. High.**

---

### B-H-03 · High — Post-Release Write Window: Autosave Fires After `releaseLock` but Before `loadedData` Cleared

**File:** `PlayerDataManager.lua` — `releaseLock` + `PlayerRemoving`

```lua
Players.PlayerRemoving:Connect(function(player)
    local userId = tostring(player.UserId)
    PlayerDataManager.savePlayer(player)   -- (1) yields
    releaseLock(userId)                    -- (2) sets activeLocks=nil immediately, then yields
    loadedData[userId] = nil               -- (3) only reached after (2) completes
    loadFailed[userId] = nil
end)
```
`releaseLock` sets `activeLocks[userId] = nil` synchronously (non-yielding), then calls
`LockStore:UpdateAsync` which yields. While `releaseLock` is yielding, the autosave loop
can run. `savePlayer`'s guards: `loadFailed` is nil, `loadedData[userId]` still has data.
`savePlayer` calls `PlayerStore:UpdateAsync` unconditionally (D-2). Write proceeds after
lock release. Another server may have already acquired the lock and loaded fresh data;
this server's write then overwrites it.

**Status: PROVEN FROM SOURCE. High.** (Root cause is D-1/D-2 — single-key design prevents
this race entirely by making data write and lock release atomic.)

---

### B-H-04 · High — Double-Save Race Between PlayerRemoving and BindToClose; No `shuttingDown` Guard

**File:** `PlayerDataManager.lua` — `PlayerRemoving` + `BindToClose`

Both handlers call `savePlayer(player)` and `releaseLock(userId)` for the same player
concurrently during server shutdown. No coordination flag exists. Concurrent `UpdateAsync`
calls for the same key: last-write-wins. No data corruption, but wasted DataStore budget
and unpredictable final state depending on which concurrent UpdateAsync commits last.

**Expected behaviour (architecture §8.3):** A `shuttingDown` flag ensures only one caller
executes the full disconnect lifecycle. The second caller performs a two-phase wait and
returns without its own save.

**Status: PROVEN FROM SOURCE. High.**

---

### B-H-05 · High — `loadPlayer` Has No Retry; Single `GetAsync` Attempt on Data Read

**File:** `PlayerDataManager.lua` — `loadPlayer`

```lua
local loadOk, raw = pcall(function()
    return PlayerStore:GetAsync(userId)
end)
if not loadOk then
    loadFailed[userId] = true
    player:Kick(...)
    return nil
end
```
A single transient DataStore error immediately kicks the player and permanently blocks their
session. The architecture specifies `LOAD_RETRIES` attempts with backoff before concluding
failure.

**Expected behaviour:** Retry `GetAsync` up to `LOAD_RETRIES` times. Only after all retries
fail, set `loadFailed` and kick. A transient error should not cause data-loss-equivalent
behaviour (kick on first failure = player treated as data-failed even on a 500ms glitch).

**Status: PROVEN FROM SOURCE. High.**

---

### B-M-01 · Medium — Autosave Does Not Snapshot `data` Before `UpdateAsync`

**File:** `PlayerDataManager.lua` — `savePlayer`

```lua
local data = loadedData[userId]
...
withRetry(function()
    PlayerStore:UpdateAsync(userId, function(_current)
        return data   -- live reference
    end)
end, ...)
```
`data` is a reference to the live game-data table. `withRetry` retries with
`task.wait(SAVE_BACKOFF * attempt)` between attempts. During the wait, another coroutine
(income tick, collector pad touch, promo code redemption) may mutate `data.Cash` or
`data.UnlockedUpgrades`. The second retry writes a different snapshot than the first,
potentially committing a partially-later state over a DataStore record that may have
advanced further.

**Expected behaviour (architecture §6.1):** `snapshot = deepCopy(loadedData[userId])`
taken before entering `withRetry`. Callback returns `snapshot`, not the live reference.

**Status: PROVEN FROM SOURCE. Medium.**

---

### B-M-02 · Medium — Pending Vault Cash Lost on Disconnect (unchanged from 22a5bb9)

**File:** `TycoonManager.server.lua` — `PlayerRemoving`

`PENDING_CASH[uid] = nil` without flushing to `data.Cash`. Unchanged from 22a5bb9.

**Status: PROVEN FROM SOURCE. Medium.**

---

### B-M-03 · Medium — `ShopHandler.ProcessReceipt` Not Idempotent (unchanged from 22a5bb9)

**File:** `ShopHandler.lua:50–100`

No `PurchaseId` deduplication. Unchanged.

**Status: PROVEN FROM SOURCE. Medium.**

---

### B-M-04 · Medium — Studio `JOB_ID` Fallback Has 1-Second Collision Window

**File:** `PlayerDataManager.lua:12`

```lua
local JOB_ID = game.JobId ~= "" and game.JobId or ("studio_" .. math.floor(os.time()))
```
Two Studio sessions started within the same clock second share identical `JOB_ID`. Lock
acquisition callback: `current.jobId == JOB_ID` → passes live-lock check as "own lock" →
acquisition granted spuriously. Lock appears to be held by this server when another Studio
session actually holds it.

**Status: PROVEN FROM SOURCE. Medium in Studio; Low in production (real `game.JobId` UUIDs).**

---

### B-L-01 · Low — `TycoonSessionLocks_v1` Is a New DataStore; Stale Locks Persist Beyond Sessions

**File:** `PlayerDataManager.lua:10`

Lock records in `TycoonSessionLocks_v1` are released by `releaseLock` on PlayerRemoving and
BindToClose. If a server crashes without calling `releaseLock`, the lock record persists for
up to `LOCK_TTL` (60 s) before another server can acquire it. During this window, a rejoining
player is kicked with "session still active on another server." This is by design, but the
60 s window is exposed to players as an error.

**Status: BY DESIGN. Low.**

---

### B-L-02 · Low — `withRetry` Uses Linear Backoff, Not Exponential

**File:** `PlayerDataManager.lua` — `withRetry`

```lua
task.wait(SAVE_BACKOFF * attempt)   -- 2s, 4s, 6s
```
Linear backoff. Acceptable; not a correctness concern.

---

## Findings Summary

| ID | Severity | File | Description | Prior D-nn / SR-nn |
|---|---|---|---|---|
| B-C-01 (D-1) | Critical | `PlayerDataManager.lua:9–10` | Two-DataStore architecture; non-atomic lock+data operations | D-1 — OPEN |
| B-C-02 (D-2) | Critical | `PlayerDataManager.lua`, savePlayer | Save callback ignores `_current`; unconditional write | D-2 — OPEN |
| B-C-03 | Critical | `PlayerDataManager.lua`, refreshLock | Lock theft silently ignored; session continues after ownership loss | NEW |
| B-C-04 | Critical | `PlayerDataManager.lua`, savePlayer | No `_session` token in DataStore record; no per-session GUID | D-4/D-5 — OPEN |
| B-C-05 | Critical | `PlayerDataManager.lua` (absent) | No lifecycle state machine, no activePlayers/sessionTokens/inFlightSaves | D-6 through D-24 — OPEN |
| B-H-01 | High | `PlayerDataManager.lua`, PlayerRemoving | No `disconnectPlayer`; no drain loop, state guards, or final-snapshot | D-8/D-13/D-14/D-15/D-16/D-17/D-18/D-19 — OPEN |
| B-H-02 | High | `PlayerDataManager.lua`, BindToClose | `savingCount` excludes pre-existing in-flight autosaves | D-7 — OPEN |
| B-H-03 | High | `PlayerDataManager.lua`, releaseLock/PlayerRemoving | Post-release write window; autosave fires after lock released | NEW |
| B-H-04 | High | `PlayerDataManager.lua`, PlayerRemoving+BindToClose | Double-save race; no `shuttingDown` guard | D-17/D-18 — OPEN |
| B-H-05 | High | `PlayerDataManager.lua`, loadPlayer | No load retries; single transient error permanently kicks player | NEW |
| B-M-01 | Medium | `PlayerDataManager.lua`, savePlayer | Autosave writes live data reference, not snapshot | D-4 — OPEN |
| B-M-02 | Medium | `TycoonManager.server.lua:595` | Pending vault cash lost on disconnect | SR-009 — UNCHANGED |
| B-M-03 | Medium | `ShopHandler.lua:50–100` | `ProcessReceipt` not idempotent | SR-010 — UNCHANGED |
| B-M-04 | Medium | `PlayerDataManager.lua:12` | Studio `JOB_ID` 1-second collision window | NEW |
| B-D-03 (D-3) | Medium | `PlayerDataManager.lua`, acquireLock | Closure mutation + stale timestamp in UpdateAsync callback | D-3 — OPEN |
| B-L-01 | Low | `PlayerDataManager.lua:10` | `TycoonSessionLocks_v1` stale lock → 60 s rejoin delay on crash | BY DESIGN |
| B-L-02 | Low | `PlayerDataManager.lua`, withRetry | Linear backoff (not exponential) | Minor |

---

## Defects Fixed in b05aa20 (Relative to 22a5bb9)

| Prior ID | Description | Status |
|---|---|---|
| SR-001 | Failed load indistinguishable from new player | ✅ FIXED |
| SR-003 | `savePlayer` guard does not block after error | ✅ FIXED |
| SR-004 | BindToClose sequential, no timeout | ✅ FIXED (concurrent saves, 25 s deadline) |
| SR-007 | No MapBuilder readiness signal | ✅ FIXED (MapReady BoolValue + WaitForChild) |
| SR-008 | PlayerAdded continues after failed load | ✅ FIXED (nil guard) |
| SR-011 | Dead Heartbeat handler | ✅ FIXED (removed) |
| SR-012 | Leaderboard zeros for failed-load players | ✅ FIXED (loadedData not set on error) |

---

## Architecture Conformance Against Revision 18

| Revision 18 Section | Requirement | b05aa20 Status |
|---|---|---|
| §1 Single-key design | `_session` in `TycoonPlayerData_v1` | **NOT MET** (D-1) |
| §5.3 Session token | GUID per session, captured before `UpdateAsync` | **NOT MET** |
| §5.4 Three-case load | Error / nil / table | **MET** ✓ |
| §5.5 `loadFailed` guard | Blocks all saves after error | **MET** ✓ |
| §5.6 `activePlayers` activation | Set in same non-yielding block as `playerState="active"` | **NOT MET** |
| §6.1 Autosave snapshot | `deepCopy` before `UpdateAsync` | **NOT MET** |
| §6.2 Save ownership check | `current._session.token == capturedToken` | **NOT MET** |
| §6.3 `inFlightSaves` tracking | Counts all in-flight saves | **NOT MET** |
| §7 Session refresh | Refresh every 20 s, detect ownership loss | **PARTIAL** (refresh fires but loss not detected) |
| §8 `disconnectPlayer` | Drain, final snapshot, state guards | **NOT MET** |
| §8.1 D-23 guard | `activePlayers ~= player` in active-session path | **NOT MET** |
| §8.2 D-24 guard | `activePlayers ~= player` in invalidated path | **NOT MET** |
| §9 BindToClose with `inFlightSaves` | Full in-flight accounting | **NOT MET** (BindToClose saves only) |
| §10 MapBuilder readiness | MapReady BoolValue + WaitForChild | **MET** ✓ |
| §5.4 PlayerAdded nil guard | Abort on failed load | **MET** ✓ |
| Load retries | `LOAD_RETRIES` with backoff | **NOT MET** (single attempt) |

---

## Required Tests Before Implementation Approval

Tests marked Critical must pass before this candidate can be approved for production.

| Test ID | Coverage | Classification |
|---|---|---|
| SR-T-01 | Failed load → kick, no default data saved | Critical (re-verify) |
| SR-T-02 | All save paths blocked by `loadFailed` | Critical (re-verify) |
| SR-T-03 | Autosave token check rejects stale server | Critical — **NOT TESTABLE** in b05aa20 (no token) |
| SR-T-04 | BindToClose concurrent saves within 25 s | High (verify BindToClose saves only; B-H-02 scope) |
| BT-01 | Lock theft detected in refresh; player kicked and state invalidated | Critical — requires B-C-03 fix |
| BT-02 | Save callback returns nil on token mismatch; no write occurs | Critical — requires D-2 fix |
| BT-03 | In-flight autosave counted in BindToClose deadline wait | High — requires B-H-02 fix |
| BT-04 | First transient `GetAsync` error triggers retry, not immediate kick | High — requires B-H-05 fix |
| BT-05 | No autosave fires after `releaseLock` returns | High — requires D-1/B-H-03 fix |
| BT-06 | Only one save executed per player on server shutdown (PlayerRemoving + BindToClose) | High — requires B-H-04 fix |

---

## Limitations and Unknowns

1. **Runtime behaviour not observed.** All findings are static analysis from source.
2. **Working tree was not modified.** `git show b05aa20:<path>` was used exclusively; the
   checked-out files on `claude-review/phase-1` remain unchanged.
3. **Multi-server race conditions** (B-C-03, B-H-03, B-H-04) are described as expected
   failure modes derivable from the architecture; they have not been reproduced in a
   two-server Studio test.
4. **B-M-03 (`ProcessReceipt` idempotency)** requires a Roblox-side receipt retry; not
   directly testable in Studio without a real Marketplace transaction.

---

## Conclusion

b05aa20 addresses seven of twelve findings from the 22a5bb9 source review. The three-case
load distinction, `loadFailed` guard, concurrent BindToClose, MapBuilder signal, and
PlayerAdded nil guard are all correctly implemented.

**However, the fundamental architectural design — two separate DataStores for lock and data
— is preserved from the initial commit. This violates the Revision 18 requirement for a
single-key design and makes it impossible to implement token-verified saves (D-2), atomic
lock+data operations (D-1), session-loss detection (B-C-03), or the full lifecycle state
machine (D-23, D-24, §6.3 Step 4). Five Critical findings remain open.**

b05aa20 is **not approved** against Revision 18. A fresh implementation following the
single-key architecture is required.

---

*Review completed 2026-11-25. No application source files were modified. No runtime tests
were executed. Working tree unchanged from HEAD (`claude-review/phase-1`).*
