# Phase 1 Implementation Report — Cash Empire Tycoon (Revision 18)

**Date:** 2026-11-25
**Branch:** `feature/phase-1-data-foundation` (commit b05aa20)
**Review branch:** `claude-review/phase-1`
**Status:** Revision 18 — pending approval before implementation

---

## Deliverable Status

| Deliverable | Status | Notes |
|---|---|---|
| Session locking prevents concurrent writes | Partial | Single-key design specified; not yet implemented |
| Three-case load distinction | Implemented (b05aa20) | New / existing / failed correctly distinguished |
| `UpdateAsync` for all writes | Partial | Implemented in b05aa20 but save callback does not verify token |
| Retry with backoff | Implemented (b05aa20) | In savePlayer; LOAD_RETRIES not yet present |
| `loadFailed` guard on saves and reads | Partial | `loadFailed` blocks saves; does not block `getData`/`addCash`/`spendCash` |
| Safe shutdown (`BindToClose`) | Implemented (b05aa20) | 25 s deadline, parallel saves |
| `MapReady` signal | Implemented (b05aa20) | MapBuilder writes BoolValue; TycoonManager waits on it |

---

## Defects Found in b05aa20

### D-1: Two-DataStore architecture (CRITICAL)

**File:** `PlayerDataManager.lua`

`TycoonSessionLocks_v1` and `TycoonPlayerData_v1` are separate DataStore keys. There is no cross-key atomic operation in Roblox DataStores. `savePlayer` cannot verify that the server still holds the lock at the time the data is written — the lock may have expired or been claimed by another server between the lock check and the data write.

**Fix:** Embed `_session` metadata inside `TycoonPlayerData_v1`. Remove `TycoonSessionLocks_v1` entirely. All lock logic (acquire, verify, refresh, release) becomes a single `UpdateAsync` on the player's one key. See architecture §1.

---

### D-2: Unconditional save write (CRITICAL)

**File:** `PlayerDataManager.lua`, `savePlayer`

```lua
PlayerStore:UpdateAsync(userId, function(_current)
    return data   -- ignores current; writes unconditionally
end)
```

The callback ignores `_current` entirely. It writes `data` regardless of whether this server still holds the session. A server that lost its session will silently overwrite another server's data.

**Fix:** Save callback must verify `current._session.token == token` (the token captured before entering UpdateAsync). If the token does not match, return nil — no write. See architecture §6.2.

---

### D-3: Closure mutation in UpdateAsync callback (CRITICAL)

**File:** `PlayerDataManager.lua`, `acquireLock`

```lua
local acquired = false
LockStore:UpdateAsync(userId, function(current)
    ...
    acquired = true   -- set inside callback
    return { ... }
end)
return acquired
```

Roblox may invoke the UpdateAsync callback multiple times on retry. If call 1 sets `acquired = true` then call 2 returns nil (session taken by another server), the outer function still sees `acquired == true` and reports success. The session may not have been acquired.

**Fix:** Never set correctness-critical variables inside the UpdateAsync callback. Verify acquisition only from the return value: `ok == true AND result ~= nil AND result._session.token == token`. See architecture §5.4.

---

### D-4: `loadFailed` does not block `getData` (HIGH)

**File:** `PlayerDataManager.lua`, `getData`

```lua
function PlayerDataManager.getData(player)
    return loadedData[tostring(player.UserId)]  -- no loadFailed check
end
```

`loadFailed[userId]` blocks `savePlayer` but `getData` returns `loadedData[userId]` unconditionally. After a mid-game session loss, `addCash` and `spendCash` both call `getData` and can still modify the in-memory profile. Those mutations will be lost (the save is blocked) but the player sees incorrect currency balances and can spend currency they no longer have permission to spend.

**Fix:** Introduce `invalidated[userId]` (replacing `loadFailed`) that covers both initial load failure and mid-game session loss. `getData` checks `invalidated[userId]` before returning data. See architecture §9.

---

### D-5: Stolen session not detected on refresh (HIGH)

**File:** `PlayerDataManager.lua`, refresh logic

The refresh function calls `UpdateAsync` to extend the lock TTL but does not verify the token in the returned record. If another server has acquired the session (overwriting the token), the refresh will silently succeed (writing our job ID back over their session) or silently fail — but the outer code takes no action either way. No invalidation, no kick.

**Fix:** Refresh callback verifies `current._session.token == sessionTokens[userId]`. If the token does not match, return nil and treat as confirmed session loss. See architecture §7.2.

---

## Architectural Issue: No Per-Player Lifecycle State (HIGH)

There is no formal state machine governing player data lifecycle. This creates several gaps:

- Two concurrent `loadPlayer` calls for the same player (e.g., rapid rejoin) can race, with the second potentially overwriting the first's session.
- After `releaseSession` clears `sessionTokens[userId]`, a concurrent in-flight save that already captured the token still holds a reference to it. Without a state guard, `releaseSession` can be called twice by both `PlayerRemoving` and `BindToClose`, writing two release records.
- No mechanism prevents `savePlayer` from starting after the session has been released.

**Fix:** Introduce `playerState[userId]` state machine with states: `nil/"loading"/"active"/"releasing"/"released"/"failed"/"invalidated"`. All operations check state before proceeding. See architecture §4.

---

## Revised Requirements

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R1 | All lock and data operations use a single DataStore key (`TycoonPlayerData_v1`). `TycoonSessionLocks_v1` is not referenced. | D-1 | §1, §2 |
| R2 | The fencing token is generated outside the UpdateAsync callback using `HttpService:GenerateGUID(false)`. The token is a read-only closure capture; it is never mutated inside any callback. | D-3 | §3, §5.2 |
| R3 | Acquisition is confirmed only when `ok==true AND result._session.token==token`. A nil result or token mismatch is treated as confirmed session loss and triggers a kick without retry. | D-3 | §5.4 |
| R4 | The save callback returns nil if `current._session.token ~= token`. Confirmed session loss in savePlayer transitions state to "invalidated" and kicks the player without retry. DataStore errors are retried up to SAVE_RETRIES times. | D-2 | §6 |
| R5 | `invalidated[userId]` is set on initial load failure, confirmed save session loss, confirmed refresh session loss, and persistent refresh failure (elapsed > LOCK_TTL). `getData` checks `invalidated[userId]` and returns nil if set. | D-4 | §9 |
| R6 | The refresh callback verifies `current._session.token == sessionTokens[userId]` and returns nil on mismatch. A nil result transitions state to "invalidated" and kicks the player. | D-5 | §7 |
| R7 | `playerState[userId]` state machine governs all per-player operations. `addCash`/`spendCash` require state "active". `savePlayer` (autosave path) requires state "active" only — rejects "disconnecting" and all other states. `disconnectSave` requires state "disconnecting" (called only from `disconnectPlayer`). The "releasing" state does not exist in the current design; it was removed in Revision 5. | Arch issue | §4, §6.1, §6.5 |
| R8 | A concurrent second `loadPlayer` call for the same player (state "loading" or non-nil) is rejected immediately with a warning. It does not acquire, overwrite, or modify any existing session. | Arch issue | §5.1 |
| R9 | A same-server session in the acquisition callback is treated as an idempotent retry **only** when `current._session.token == token`. If `current._session.jobId == JOB_ID` but `current._session.token ~= token`, the callback returns nil (another invocation on this server holds the session). | Arch issue (Issue 2) | §5.3 |
| R10 | `_session` metadata is never present in `loadedData[userId]` or in the value returned by `getData`. It is stripped at load time and reconstructed from `current._session` inside the save callback. | Existing requirement | §2, §5.6, §6.2 |
| R11 | Legacy records without `_session` are treated as available for acquisition. All existing game fields are preserved. `_session` is added to the record on first load without overwriting any other field. | Existing requirement | §12 |
| R12 | A new player (no prior DataStore record) is initialized from `DEFAULT_DATA`. An existing player whose load fails (all retries exhausted, or confirmed session loss at load time) is kicked without being initialized as a new player. `loadedData[userId]` is never populated on failure. | Existing requirement | §5.5 |
| R13 | `savePlayer` deep-copies `loadedData[userId]` into a local `snapshot` before the `UpdateAsync` call. The callback uses only `snapshot` and the captured `token` — both are immutable from that point forward. The callback does not read `loadedData`, `sessionTokens`, or any other shared mutable table. | D-6 | §6.1, §6.2 |
| R14 | The acquisition callback uses a single TTL-based availability rule: a session is available if absent, released, or `(now - sess.since) >= LOCK_TTL`. A live session is blocked if and only if `sess.token ~= token`. The job ID is not independently evaluated for blocking. | D-7 | §5.3 |
| R15 | `refreshSession` treats any non-error `UpdateAsync` result where `result._session.token ~= sessionTokens[userId]` as confirmed ownership loss, including both `result == nil` and a non-nil result with a different token. Only `result._session.token == sessionTokens[userId]` constitutes a confirmed refresh. | D-8 | §7.2 |
| R16 | `inFlightSaves[userId]` tracks the count of active `savePlayer` UpdateAsync calls. It is incremented before each UpdateAsync and decremented unconditionally after. `disconnectPlayer` confirms `inFlightSaves[userId] == 0` before starting the disconnect save and before calling `releaseSession`. | D-9, D-11 | §8.1, §10.1 |
| R17 | `releaseSession` is called only from `disconnectPlayer` after `inFlightSaves[userId] == 0` is confirmed. If the drain or save deadline is exceeded, `releaseSession` is not called. State transitions to "abandoned" and the session expires by TTL. Release is never attempted while saves remain in flight. | D-10 | §8, §10.1 |
| R18 | `disconnectPlayer(userId, player)` is the single entry point for all disconnect logic. A `shuttingDown[userId]` flag ensures only one caller (PlayerRemoving or BindToClose) owns the drain→save→release lifecycle. The second caller returns immediately without starting any saves or releases. | D-12 | §10 |
| R19 | State table cleanup (`loadedData`, `invalidated`, `lastRefresh`, `inFlightSaves`, `shuttingDown`) is performed only after all async operations have completed. `inFlightSaves[userId]` is not cleared while an in-flight autosave is still running (drain-timeout path). | D-11 | §10.1 |
| R20 | `UpdateAsync` return value when callback returns nil is not confirmed. No code path or test asserts either return behaviour as fact. Both `result == nil` and `result._session.token ~= token` are treated as ownership loss across all four operations (acquire, save, refresh, release). | Revision 5 | §15 Risk 1 |

---

## Defects Found in Revision 3 Architecture (7aa733d)

### D-6: Save callback reads `loadedData[userId]` during UpdateAsync retry (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

The revision 3 save callback reads `loadedData[userId]` inside the UpdateAsync callback:

```lua
newRecord = deepCopy(loadedData[userId])
```

The UpdateAsync callback can be retried by Roblox. If `releaseSession` runs while the callback is mid-execution and clears `loadedData[userId]`, the retry sees `loadedData[userId] == nil` and either errors or writes a nil record.

**Fix:** Deep-copy `loadedData[userId]` into a local `snapshot` variable **before** the UpdateAsync call. The callback uses only `snapshot` and `token` — both immutable after capture. See architecture §6.1–6.2 (Revision 4).

---

### D-7: Acquisition callback has contradictory same-jobId handling (HIGH)

**File:** `PlayerDataManager.lua` (design)

Revision 3 §5.3 had two independent guards — an `anotherServer` check and a `same-server different-token` check — that could produce contradictory results. Specifically:
- §5.3 unconditionally rejected `sess.jobId == JOB_ID, sess.token ~= token`
- Test scenario DS-3 expected an expired same-jobId session to be acquirable

An expired session that happens to share the same job ID (normal in Studio) would be rejected by the same-server guard even though the TTL had expired.

**Fix:** Replace the two independent guards with a single TTL-based rule. A session is available if it is absent, explicitly released, or has `(now - sess.since) >= LOCK_TTL`. A live session (`TTL not expired`) is blocked if and only if `sess.token ~= token`. The job ID is not evaluated separately. See architecture §5.3 (Revision 4).

---

### D-8: `refreshSession` did not handle non-nil wrong-token result (HIGH)

**File:** `PlayerDataManager.lua` (design)

Revision 3 §7.2 handled `result == nil` as ownership loss but did not handle the case where `UpdateAsync` returns the existing DataStore record (another server's token) rather than nil when the callback returns nil. In that case, `result._session.token ~= sessionTokens[userId]` but the code did not reach the ownership-loss branch.

**Fix:** Treat any `ok==true` result where `result._session.token ~= sessionTokens[userId]` as ownership loss. Both `result==nil` and wrong-token non-nil now share the same `else` path. See architecture §7.2 (Revision 4).

---

### D-9: No mechanism to wait for in-flight saves before releasing (HIGH)

**File:** `PlayerDataManager.lua` (design)

Revision 3 `releaseSession` cleared `sessionTokens` to block new saves, but did not wait for saves already in-flight. If the release UpdateAsync was serialized by DataStore before an in-flight save's UpdateAsync, the release would mark the session as released, and then the in-flight save's callback would see `current._session.released == false` (the pre-release state cached by Roblox) and re-write the data record, temporarily removing the `released=true` flag.

Additionally, two concurrent saves with different snapshots (autosave + PlayerRemoving save) can produce a last-DataStore-write-wins race where the older snapshot overwrites the newer one.

**Fix:** Add `inFlightSaves[userId]` counter. `savePlayer` increments it before UpdateAsync and decrements it after. `releaseSession` waits for `inFlightSaves[userId] == 0` (5-second deadline) before proceeding to its own UpdateAsync. This guarantees the final save is committed before the release. See architecture §8.1 (Revision 4).

---

## Summary of Changes from Revision 2 (88d7ff1)

| Issue | Revision 2 problem | Revision 3 fix |
|---|---|---|
| Issue 1 — closure mutation | `sessionVerified = true` set inside UpdateAsync callback; persistent across retries | Removed. Success verified exclusively from `result._session.token == token` after pcall returns |
| Issue 2 — same-server idempotency | `current._session.jobId == JOB_ID` allowed re-acquisition regardless of token | Idempotent retry only when `current._session.token == token`. Different token + same jobId → abort |
| Issue 3 — mutation after ownership loss | `loadFailed` did not block `getData`; `addCash`/`spendCash` could mutate stale data | `invalidated[userId]` checked in `getData`; covers load failure AND mid-game session loss |
| Issue 4 — save/release coordination | No formal lifecycle; `sessionTokens` clear did not prevent concurrent release calls | `playerState[userId]` state machine; "releasing" state blocks duplicate releases; in-flight saves use captured token |

## Defects Found in Revision 4 Architecture (4ec3797)

### D-10: Release proceeded after drain timeout, violating ordering guarantee (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

Revision 4 §8.1 warned when `inFlightSaves > 0` after the 5-second deadline but then proceeded with the release UpdateAsync anyway. The stated ordering guarantee was "saves must commit before release." Proceeding with release while a save was still in-flight violated that guarantee: the release UpdateAsync could be serialised in DataStore before the late save, and the late save's callback would then run after `released=true` was written.

**Actual risk of late save with Revision 4's callback:** The save callback does `newRecord._session = current._session`, copying `current._session` from DataStore. If the release had already committed `released=true`, the late save's callback would see `current._session.released=true` and copy it into the new record. So `released=true` would be preserved. The actual risk was not session re-opening but stale snapshot overwriting newer data, and the session being unavailable to other servers until the late save committed (since another server's acquisition callback would see `released=false` from the stale current record until the late save ran).

**Fix:** When the drain deadline is exceeded, do NOT proceed with the release UpdateAsync. Set state to "abandoned". The session expires by TTL (activeLocks cleared → no refreshes → LOCK_TTL countdown). See architecture §10.1 (Revision 5).

---

### D-11: Cleanup cleared `inFlightSaves[userId]` while save was still in flight (HIGH)

**File:** `PlayerDataManager.lua` (design)

Revision 4 `PlayerRemoving` unconditionally cleared `inFlightSaves[userId] = nil` at the end of cleanup, even in the drain-timeout path where an autosave was still in flight. The in-flight autosave would later try to decrement `inFlightSaves[userId]` — which was now nil — resulting in a nil arithmetic error.

**Fix:** In the drain-timeout TTL path, do NOT clear `inFlightSaves[userId]`. The in-flight autosave owns its counter slot and decrements it itself when its UpdateAsync completes. Only clear `inFlightSaves[userId]` after confirming it is 0 (normal path) or after deliberately giving up on a stuck save (save-deadline path with explicit warning). See architecture §10.1 (Revision 5).

---

### D-12: Both PlayerRemoving and BindToClose could start competing saves (HIGH)

**File:** `PlayerDataManager.lua` (design)

Revision 4 had both `PlayerRemoving` and `BindToClose` independently calling `savePlayer` and `releaseSession`. There was no mechanism to prevent both from starting saves before either called `releaseSession`. The `inFlightSaves` counter would reach 2, and `releaseSession` (called from whichever thread first acquired the "releasing" state) would wait for both — but the two snapshots could differ, and the last-DataStore-write-wins would not necessarily be the more recent snapshot.

**Fix:** Introduce `disconnectPlayer(userId, player)` with a `shuttingDown[userId]` single-ownership guard. The first caller (PlayerRemoving or BindToClose) owns the entire lifecycle (drain → save → release). The second caller returns immediately. Only one save is ever started per disconnect. See architecture §10 (Revision 5).

---

### D-13: IW-1 test scenario incorrectly described late-save risk (DOCUMENTATION)

**File:** `test-results.md` (Revision 4)

Scenario IW-1 stated that a late save would "re-write `released=false`", which is incorrect. The Revision 4 save callback copies `current._session` from DataStore, not from memory. If the DataStore record already has `released=true`, the late save's callback would copy that field and the written record would also have `released=true`. The session would not be re-opened.

The actual risks of allowing a late save were: (a) stale snapshot overwrites newer data written to DataStore by the release, (b) another server's acquisition callback sees a non-released record from the stale `current` passed to the late save callback before it commits, potentially delaying that server's acquisition.

**Fix:** Correct the IW-1 scenario to describe the accurate risk. See test-results.md (Revision 5).

---

## Summary of Changes from Revision 3 (7aa733d)

| Issue | Revision 3 problem | Revision 4 fix |
|---|---|---|
| D-6 — save callback reads shared state | Callback read `loadedData[userId]` during UpdateAsync; could see nil on retry after releaseSession clears it | `snapshot = deepCopy(loadedData[userId])` captured before UpdateAsync; callback uses only snapshot + token |
| D-7 — acquisition contradiction | Same-jobId rejection was unconditional; contradicted test DS-3 for expired sessions | Single TTL rule: session available if expired or released; live sessions blocked only by token mismatch |
| D-8 — refresh non-nil wrong-token | Only checked `result == nil` for ownership loss; missed non-nil result with wrong token | All `ok==true` outcomes where `result._session.token ~= sessionTokens[userId]` treated as ownership loss |
| D-9 — no in-flight save wait | `releaseSession` did not wait for in-flight saves; release could be serialized before save in DataStore | `inFlightSaves[userId]` counter; `disconnectPlayer` confirms counter is 0 before saving and before releasing |

## Summary of Changes from Revision 4 (4ec3797)

| Issue | Revision 4 problem | Revision 5 fix |
|---|---|---|
| D-10 — release after drain timeout | `releaseSession` proceeded even when drain deadline exceeded; violated ordering guarantee | TTL path: if deadline exceeded, do NOT call `releaseSession`; state→"abandoned"; session expires by TTL |
| D-11 — cleanup cleared in-flight counter | `inFlightSaves[userId]=nil` cleared unconditionally in cleanup, even with in-flight autosave | Only clear `inFlightSaves` after confirmed 0 (normal path) or after deliberate give-up (save-deadline path) |
| D-12 — competing saves from both callers | Both PlayerRemoving and BindToClose could independently call `savePlayer`, creating overlapping saves | `disconnectPlayer` with `shuttingDown[userId]` single-owner guard; second caller is a no-op |
| D-13 — IW-1 inaccurate risk description | Claimed late save would write `released=false`; callback actually copies `current._session` preserving `released=true` | Corrected IW-1 to describe actual risks: stale snapshot, delayed acquisition by other servers |

---

## Defects Found in Revision 5 Architecture (fb02581)

### D-14: `savePlayer` guards reject the disconnect save (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

In Revision 5 §6.1, `savePlayer` accepted state `"active"` or `"releasing"`. In §10.1, `disconnectPlayer` set state to `"disconnecting"` and cleared `sessionTokens[userId]` before calling `savePlayer(player)`. This caused both guards to reject the call:

1. **State guard:** `playerState[userId] == "disconnecting"` — not `"active"` or `"releasing"` → `return false`
2. **Token guard:** `sessionTokens[userId] == nil` → `return false`

The result: the final disconnect save was silently skipped. All normal-path timelines (Timelines A and B in §10.4) claiming a successful final save were invalid. Data written since the last autosave would be lost, and no `releaseSession` call would be issued because `savePlayer` returned false before `disconnectPlayer` reached that step.

**Additional issue:** The `"releasing"` state referenced in the §6.1 guard and §9.2 guard does not exist in the Revision 5 state machine. It was replaced by `"disconnecting"` in Revision 5 but the guards were not updated. This meant even a hypothetical correct path could not use the "releasing" state, which was no longer defined.

**Fix:** Introduce `disconnectSave(userId, player, token, snapshot)` as a new internal function that:
- Accepts only `"disconnecting"` state (checked explicitly)
- Uses explicitly passed `token` and `snapshot` (not read from shared state tables)
- May only be called from `disconnectPlayer` after drain completes
- Uses the same UpdateAsync callback structure as `savePlayer`
- Returns `true` on success; on confirmed session loss, sets state to `"abandoned"` and returns `false`

`disconnectPlayer` calls `disconnectSave(userId, player, token, snapshot)` instead of `savePlayer(player)`. The snapshot is taken after the drain completes. The token is the value captured from `sessionTokens` before it was cleared. `savePlayer` is updated to accept `"active"` state only (removing the now-removed `"releasing"` reference). See architecture §6.5 and §10.1 (Revision 6).

---

## Revised Requirements (additions)

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R21 | `disconnectSave(userId, player, token, snapshot)` is an internal function called only from `disconnectPlayer`, only in `"disconnecting"` state, only after `inFlightSaves[userId] == 0` is confirmed by drain. It uses explicitly passed `token` and `snapshot` (not `sessionTokens` or `loadedData`). It is the only save operation permitted in `"disconnecting"` state. Regular autosaves (`savePlayer`) reject `"disconnecting"` immediately via the state guard in §6.1. | D-14 | §6.5, §10.1 |

---

## Summary of Changes from Revision 5 (fb02581)

| Issue | Revision 5 problem | Revision 6 fix |
|---|---|---|
| D-14 — savePlayer rejects disconnect save | `disconnectPlayer` set state→"disconnecting" and cleared `sessionTokens` before calling `savePlayer`; both guards rejected it → no save, no release | `disconnectSave(userId, player, token, snapshot)` accepts "disconnecting" state and uses explicit token+snapshot; `disconnectPlayer` calls it after drain with captured token and post-drain snapshot |
| "releasing" state references | §6.1 and §9.2 guards referenced non-existent "releasing" state; also R7 described it as valid | Removed all "releasing" references; `savePlayer` accepts "active" only; `getData` checks "active" only; R7 updated |
| In-flight refresh TTL extension | Abandoned-path timelines described TTL countdown starting from activeLocks clear | Documented in §7.5 and Risk 8: TTL countdown starts from last `_session.since` DataStore write, which may be later than activeLocks clear if a refresh was in-flight when disconnect began |

---

## Defects Found in Revision 6 Architecture (9a640fc)

### D-15: `refreshSession` callback reads `sessionTokens[userId]` live — race with disconnect (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

In Revision 6, §7.1 showed the refresh callback comparing `current._session.token ~= sessionTokens[userId]` (reading the shared mutable table directly). §7.2 captured a local `token = sessionTokens[userId]` before the `UpdateAsync` call, but the **callback** did not use that captured value.

This created a race:

1. `refreshSession` starts, capturing `local token = sessionTokens[userId]` (= T_A).
2. The callback is constructed — but its body reads `sessionTokens[userId]` live, not the captured `token`.
3. `disconnectPlayer` runs, sets `sessionTokens[userId] = nil`.
4. The callback is retried by Roblox.
5. Inside the retry: `current._session.token ~= sessionTokens[userId]` → `T_A ~= nil` → true → callback returns nil.
6. §7.2 result handler: `result == nil` → `playerState[userId] = "invalidated"` + kick.
7. `disconnectSave` requires `playerState[userId] == "disconnecting"` → state is now `"invalidated"` → returns false.
8. Final disconnect save is skipped. Session is abandoned without saving. Player is kicked mid-disconnect.

**Additional issue:** Even with a correctly captured token, the §7.2 result handler always set `"invalidated"` and kicked the player on nil result — without checking whether the player was already in `"disconnecting"` state. This meant any ownership-loss signal during a disconnect (even legitimate ones) would fight with the disconnect lifecycle.

**Fix:**
1. §7.1 callback must use the captured `token` (not live `sessionTokens[userId]`). The comment in §7.1 is explicit: "token is a captured read-only local."
2. §7.2 result handler: before transitioning to `"invalidated"`, check `playerState[userId] ~= "active"`. If the player is in `"disconnecting"` or any post-disconnect state, return false without modifying `playerState` or kicking.
3. §7.3 persistent failure: apply the same state guard before transitioning to `"invalidated"`.

See architecture §7.1, §7.2, §7.3 (Revision 7).

---

## Revised Requirements (Revision 7 additions)

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R22 | The `refreshSession` callback must capture `token = sessionTokens[userId]` once in the outer function before the `UpdateAsync` call and use that captured value inside the callback. The callback must not read `sessionTokens[userId]` directly. The §7.2 result handler and §7.3 persistent-failure handler must each check `playerState[userId] == "active"` before transitioning to `"invalidated"` or kicking. If the player is in any other state (`"disconnecting"`, `"released"`, `"abandoned"`, etc.), both handlers must return false without modifying `playerState` or calling `Kick`. | D-15 | §7.1, §7.2, §7.3 |

---

## Summary of Changes from Revision 6 (9a640fc)

| Issue | Revision 6 problem | Revision 7 fix |
|---|---|---|
| D-15 — refresh callback reads sessionTokens live | §7.1 callback read `sessionTokens[userId]` directly; cleared by disconnectPlayer mid-retry → callback returns nil → "invalidated" overwrites "disconnecting" → disconnectSave rejects | §7.1 callback uses captured `token` (read-only local); §7.2 and §7.3 handlers check `playerState == "active"` before invalidating or kicking |
| Stale state description in §4 "abandoned" | "abandoned" only described drain-timeout; did not mention session-stolen path from disconnectSave | Updated to include "session stolen during disconnectSave" |
| Stale §4 cleanup note | Listed only some state tables; said "On PlayerRemoving" | Updated to list all tables (including `inFlightSaves`, `shuttingDown`) and attributed cleanup to `disconnectPlayer` |
| Stale §7.5 | Described in-flight refresh risk without addressing whether the refresh would falsely detect ownership loss or overwrite disconnect state | Revised to explain: fixed callback prevents false ownership loss; state guard prevents "invalidated" overwrite; TTL-extension risk remains in abandoned path only |

---

## Defects Found in Revision 7 Architecture (6ff285d)

### D-16: Stale refresh operation invalidates a newer session for the same userId (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

Revision 7 §7.2 and §7.3 guard refresh result handling with a single check:

```
if playerState[userId] ~= "active": return false
```

This is insufficient. A player can disconnect (session T_A), and the same server cleans up and accepts a rejoin (session T_B, state → "active"). An old `refreshSession` task from T_A that was in-flight during the disconnect captured `local token = T_A` and is now completing. With T_B active, `playerState[userId] == "active"` — the state guard passes. The handler then proceeds to invalidate the current session:

1. T_A session disconnects fully. `disconnectPlayer` cleanup: `playerState[userId]` left as `"released"` (not cleared to nil).
2. `loadPlayer` check: `playerState[userId] ~= nil` → **loadPlayer rejects the rejoin** ← separate contradiction (see below).

   _If playerState were cleared to nil_ (the §4/§10.1 contradiction fix):
3. Player rejoins: `playerState[userId] == nil` → `loadPlayer` allowed. T_B: state → "active", `sessionTokens[userId] = T_B`.
4. Old T_A refresh completes. `result == nil` or `result._session.token == T_B ≠ T_A`.
5. §7.2 handler: `playerState[userId] == "active"` → state guard passes.
6. `playerState[userId] = "invalidated"`, `invalidated[userId] = true`, player kicked.
7. T_B session is destroyed by a T_A refresh result. **Data loss; player incorrectly kicked.**

**Additional issue — cleanup contradiction:**

§4 cleanup note says `playerState` is cleared after disconnect, but §10.1 cleanup code sets `playerState` to `"released"` or `"abandoned"` without also clearing it to nil. `loadPlayer` §5.1 rejects any non-nil `playerState`. Therefore, after a session disconnects, `loadPlayer` always rejects a rejoin on the same server — the player can never rejoin the same server instance. This contradicts the design intent (TTL path, same-server rejoins, Studio testing).

**Additional issue — BindToClose `disconnectCount` premature decrement:**

§10.3 BindToClose spawns a task per player that calls `disconnectPlayer` and then decrements `disconnectCount`. If `PlayerRemoving` has already set `shuttingDown[userId] = true`, the BindToClose spawn's `disconnectPlayer` call returns immediately (single-owner guard), and `disconnectCount -= 1` fires before the actual lifecycle is complete. BindToClose's wait loop can reach 0 and exit while `PlayerRemoving` is still running saves.

**Fix:**

1. **§7.2 and §7.3 dual identity check:** Before applying any refresh result to per-player state (whether success, failure, or TTL-expiry), verify BOTH: `playerState[userId] == "active"` AND `sessionTokens[userId] == token` (the captured value). If either fails, the refresh belongs to a stale session; return false without modifying any state.

2. **§10.1 cleanup:** All three cleanup paths (normal, drain-timeout, save-failed) must explicitly set `playerState[userId] = nil` before returning. The drain-timeout path is special: `playerState` is left as `"abandoned"` temporarily so that `loadPlayer` knows a rejoin is not yet safe. When the stalled autosave eventually completes and `inFlightSaves` reaches 0 in §6.3, `savePlayer` must check if `playerState == "abandoned"` and clear it to nil at that point.

3. **§10.3 BindToClose observe-and-wait:** When `disconnectPlayer` observes `shuttingDown[userId]` already set by another caller, it must loop-wait (`while shuttingDown[userId] do task.wait(0.05) end`) before returning. This ensures `disconnectCount -= 1` fires only after the owner's cleanup is complete.

See architecture §7.2, §7.3, §10.1, §10.3 (Revision 8).

---

## Revised Requirements (Revision 8 additions)

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R23 | The §7.2 result handler and §7.3 persistent-failure handler must each check BOTH `playerState[userId] == "active"` AND `sessionTokens[userId] == token` (the captured value) before transitioning to `"invalidated"` or kicking. If either check fails, the refresh belongs to a stale session and must return false without modifying `playerState`, `invalidated`, `lastRefresh`, or calling `Kick`. The same dual check applies to the successful refresh path before updating `lastRefresh[userId]`. | D-16 | §7.2, §7.3 |
| R24 | All `disconnectPlayer` cleanup paths must explicitly clear `playerState[userId] = nil` as the final cleanup step, to enable a legitimate rejoin on the same server. Exception: the drain-timeout path clears `playerState` to nil only after the stalled autosave's `inFlightSaves` decrement reaches 0 in §6.3 (i.e., `savePlayer` clears `playerState[userId]` when `inFlightSaves` hits 0 and `playerState == "abandoned"`). At no other point may `playerState` be left as a non-nil terminal state after all async operations for the old session are complete. | D-16 | §4, §10.1 |
| R25 | When `disconnectPlayer` detects that `shuttingDown[userId]` is already `true` (another caller owns the lifecycle), it must loop-wait (`while shuttingDown[userId] do task.wait(0.05) end`) before returning. This ensures that `BindToClose`'s `disconnectCount -= 1` fires only after the actual lifecycle completes, not when the observing caller returns early. The wait exits when the owner clears `shuttingDown[userId] = nil` in its cleanup. | D-16 | §10.3 |

---

## Summary of Changes from Revision 7 (6ff285d)

| Issue | Revision 7 problem | Revision 8 fix |
|---|---|---|
| D-16 — stale refresh invalidates new session | §7.2/§7.3 guarded only on `playerState == "active"`; a rejoin T_B could be active while old T_A refresh completes → T_B session invalidated/kicked | Dual identity check: `playerState == "active"` AND `sessionTokens[userId] == capturedToken` both required; stale T_A refresh returns false on second check |
| §4/§10.1 cleanup contradiction | §4 said playerState is cleared; §10.1 set it to "released"/"abandoned" but never nil'd it; §5.1 rejects non-nil playerState → rejoin always blocked | §10.1 cleanup explicitly clears `playerState[userId] = nil`; drain-timeout path defers clear to §6.3 after autosave completes |
| BindToClose disconnectCount premature decrement | Second caller's `disconnectPlayer` returned immediately (shuttingDown guard); `disconnectCount -= 1` fired before lifecycle complete; BindToClose could exit early | Observing caller waits on `shuttingDown` before returning; counter only decremented after real completion |

---

## Defects Found in Revision 8 Architecture (3464ec5)

### D-17: BindToClose completion still premature during drain timeout (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

Revision 8 §10.1 drain-timeout path clears `shuttingDown[userId] = nil` while `inFlightSaves[userId]` is still > 0 (the autosave is in flight). The Revision 8 fix added a Phase-1 wait (`while shuttingDown`) for observing callers. When `shuttingDown` clears, the observer returns and `disconnectCount -= 1` fires — but the autosave has not completed. BindToClose may therefore exit its wait loop and return before the autosave commits.

**Example:** PlayerRemoving starts disconnect; drain times out after 5s; `shuttingDown[X]=nil` cleared; BindToClose observer exits Phase-1; `disconnectCount` goes to 0; BindToClose outer loop exits; server shuts down with autosave still in flight.

**Fix:** Observing caller's wait must be two-phase:
1. Phase 1: `while shuttingDown[userId] do task.wait(0.05) end` — wait for lifecycle owner to exit
2. Phase 2: `while (inFlightSaves[userId] or 0) > 0 do task.wait(0.05) end` — wait for all outstanding saves

`disconnectCount -= 1` fires only after both phases. In the normal path, Phase 2 passes immediately (`inFlightSaves` was cleared to nil in step 7 cleanup). In the drain-timeout path, Phase 2 blocks until the autosave commits. The BindToClose 25-second outer deadline provides the escape hatch if Phase 2 never completes.

See architecture §10.1, §10.3 (Revision 9).

---

### D-18: Async operation tracking is incomplete and undocumented (HIGH)

**File:** `PlayerDataManager.lua` (design)

The design explicitly tracks saves with `inFlightSaves`, but `refreshSession` tasks can also be in flight during and after disconnect. Revision 8 did not explicitly categorize which operations must drain and which may safely outlive cleanup. This creates ambiguity: can BindToClose claim all async operations are done when `inFlightSaves == 0`? The answer is yes — but only if refresh tasks are explicitly justified as safe to leave in flight.

**Categorization (Revision 9 clarification):**

- **Autosave UpdateAsync (`savePlayer`):** tracked by `inFlightSaves`; must drain before BindToClose returns. Safety: captured immutable token+snapshot; callback does not read shared state.
- **Disconnect save UpdateAsync (`disconnectSave`):** `inFlightSaves[userId] = 1` while running; synchronous within lifecycle (completes before owner clears `shuttingDown`). Safety: same captured-token pattern.
- **Release UpdateAsync (`releaseSession`):** synchronous within lifecycle; completes before owner clears `shuttingDown`. Not tracked by `inFlightSaves`.
- **Refresh tasks (`refreshSession` UpdateAsync):** not tracked by `inFlightSaves`; may safely outlive cleanup. Safety: dual identity check in §7.2/§7.3 — stale T_A refresh cannot modify T_B session state. BindToClose does not need to track these.

**Why refresh tasks are not tracked:** Refresh tasks are fire-and-forget (spawned on 20s cycle). Adding a counter would require coordination across the refresh loop and `disconnectPlayer`. The dual identity check provides the same correctness guarantee without that complexity. The tradeoff is accepted: a refresh task may still be running when the server shuts down, but it cannot corrupt per-player state.

See architecture §10.1 D-18 discussion (Revision 9).

---

### D-19: Contradictory shutdown documentation — "returns immediately" vs "waits for owner" (DOCUMENTATION)

**File:** `PlayerDataManager.lua` (design)

The opening paragraph of §10 (Revision 8) states: "A `shuttingDown[userId]` flag ensures only one caller owns the lifecycle; the other returns immediately without competing saves or releases."

§10.3 (Revision 8) corrects this for the BindToClose case: "It loops on `shuttingDown[userId]`..."

Timelines C and D (Revision 8) showed the observer looping, which was correct. But the §10 introduction still said "returns immediately," creating a contradiction in the same document.

**Fix:** §10 introduction updated to: "The second (observing) caller does not return immediately — it waits for the owner to complete all outstanding operations before returning." All timelines and pseudocode are consistent with this. See architecture §10 (Revision 9).

---

## Revised Requirements (Revision 9 additions)

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R26 | The observing caller in `disconnectPlayer` must perform a two-phase wait before returning: (1) wait for `shuttingDown[userId]` to clear (lifecycle owner has exited), then (2) wait for `(inFlightSaves[userId] or 0) == 0` (all tracked saves complete). `disconnectCount -= 1` in BindToClose fires only after both phases. In the normal path, Phase 2 passes immediately. In the drain-timeout path, Phase 2 blocks until the stalled autosave commits or the BindToClose 25-second outer deadline fires. | D-17 | §10.1 (step 1 pseudocode), §10.3 |
| R27 | The design must explicitly document which async operations are tracked by `inFlightSaves`, which may safely outlive cleanup, and what prevents untracked operations from corrupting newer sessions. Saves (`savePlayer`, `disconnectSave`, `releaseSession`) must drain before BindToClose returns. Refresh tasks (`refreshSession`) are exempt from tracking because the dual identity check in §7.2/§7.3 prevents them from modifying any state belonging to a different session. | D-18 | §10.1 D-18 discussion, §10.3 |

---

## Summary of Changes from Revision 8 (3464ec5)

| Issue | Revision 8 problem | Revision 9 fix |
|---|---|---|
| D-17 — BindToClose premature completion during drain-timeout | Observing caller's Phase-1 wait exited when shuttingDown cleared; autosave still in flight; disconnectCount decremented prematurely | Two-phase wait: Phase 1 (shuttingDown), then Phase 2 (inFlightSaves == 0); counter decremented only after both phases |
| D-18 — async operation tracking undocumented | No explicit statement of which operations must drain vs may safely outlive cleanup | §10.1 table: saves tracked/must drain; refresh tasks untracked/safe to outlive (dual identity check justification) |
| D-19 — contradictory §10 introduction | §10 intro said "other returns immediately"; §10.3 and timelines showed waiting | §10 intro corrected to describe two-phase wait; all timelines consistent |

---

## Defects Found in Revision 9 Architecture (c10bd86)

### D-20: Drain-timeout autosave completion handler has an unresolved state-transition race (CRITICAL)

**File:** `PlayerDataManager.lua` (design)

The §6.3 completion handler in Revision 9 applies `"invalidated"` state without checking:

1. **No dual identity check on the save path.** The captured `token` (local variable in `savePlayer`) is never compared against `sessionTokens[userId]` in the completion handler. If a new session T_B has started on the same server, T_A's save completion can still apply state transitions to T_B.

2. **`confirmedSessionLoss` fires unconditionally regardless of `playerState`.** In the drain-timeout path, `playerState[userId] == "abandoned"` when the autosave eventually completes. The existing code sets `playerState[userId] = "invalidated"` without checking whether the session is still active. This turns "abandoned" → "invalidated", a non-nil terminal state that blocks rejoin permanently.

3. **`disconnectPlayer` step 2 clears `sessionTokens[userId] = nil` before the drain wait.** This means that by the time the drain-timeout autosave completes in §6.3, `sessionTokens[userId]` is `nil` — making a token-based identity check impossible. Even if a check were added, `nil ≠ capturedToken` would always fire, causing §6.3 to silently return false without clearing `playerState` to nil — permanently blocking the userId.

**Failure scenario:**

```
T_A autosave in flight during drain-timeout.
disconnectPlayer clears sessionTokens[X]=nil (step 2).
Autosave completes after drain-timeout: confirmedSessionLoss=true (DataStore has another token).
§6.3 (Revision 9): confirmedSessionLoss fires → playerState[X]="invalidated".
§6.3 drain-timeout cleanup: playerState != "abandoned" → not triggered.
Result: playerState[X]="invalidated" permanently. Same-server rejoin blocked forever. ← D-20
```

**Additional failure — T_A success path with T_B active:**

If `sessionTokens[userId]` is preserved (not cleared in step 2), and T_B starts between T_A's save and its completion (impossible per §5.1 ordering, but as a defence-in-depth concern), T_A's `confirmedSessionLoss=false` path would reach the drain-timeout cleanup check. If `playerState == "active"` (T_B active), the check `playerState == "abandoned"` would fail and fall through to the normal return — harmless but correct to guard explicitly.

**Fix:**

1. **Preserve `sessionTokens[userId]` through `disconnectPlayer` step 2.** Do not clear it before the drain wait. Autosaves are blocked by the `playerState == "active"` state guard; the token clearing in step 2 is redundant for new-save blocking and harmful for the §6.3 identity check.

2. **Add a dual identity check as Step 2 of §6.3:** `if sessionTokens[userId] ~= token: return false`. This prevents any stale T_A completion from modifying T_B state.

3. **State-conditional session-loss handling (Step 3):** `confirmedSessionLoss` applies invalidation only when `playerState[userId] == "active"`. When state is `"abandoned"` or `"disconnecting"`, log a warning and fall through to cleanup — no kick, no invalidation.

4. **Drain-timeout cleanup as Step 4:** Clear `sessionTokens[userId] = nil` and `playerState[userId] = nil` when `playerState == "abandoned"` and `inFlightSaves == 0`. This is the only point where `sessionTokens` is cleared in the drain-timeout path.

5. **Clear `sessionTokens[userId]` in step 7 (normal / save-failed cleanup).** Since step 2 no longer clears it, step 7 must.

**Ordering invariant:**

Decrement first → identity check → state-conditional session-loss → drain-timeout cleanup → normal return.

See architecture §6.3, §10.1 step 2, §10.1 step 7, Timelines E/G/H/I/K/L (Revision 10).

---

### D-21: Terminal state cleanup gap — `playerState` persists after `"failed"` / `"invalidated"` on `PlayerRemoving` (MEDIUM)

**File:** `PlayerDataManager.lua`, `disconnectPlayer`

**Root cause:** `disconnectPlayer` guards its disconnect lifecycle with `if playerState[userId] ~= "active": return`. For the `"failed"` and `"invalidated"` terminal states, this returns immediately without clearing `playerState`. After `PlayerRemoving` fires (triggered by the kick that follows both states), `playerState` remains `"failed"` or `"invalidated"` indefinitely. `loadPlayer` rejects any non-nil state (§5.1 guard), permanently blocking same-server rejoin until server restart.

**Exact lifecycle — "failed" state:**

```
loadPlayer → all retries exhausted → playerState="failed" → kick
PlayerRemoving → disconnectPlayer → "failed" ≠ "active" → return (no cleanup)
playerState stays "failed" forever (session never activated; no async operations)
```

**Exact lifecycle — "invalidated" state:**

```
savePlayer §6.3 Step 3 → confirmedSessionLoss while "active" → playerState="invalidated" → kick
PlayerRemoving → disconnectPlayer → "invalidated" ≠ "active" → return (no cleanup)
playerState stays "invalidated" forever; in-flight saves still complete (with confirmedSessionLoss)
```

**Fix:** Add terminal state cleanup in `disconnectPlayer` before the `"active"` guard:

- **`"failed"` path:** Clear `playerState = nil`, `invalidated = nil` immediately (session was never activated; no async operations outstanding). All other tables are nil.
- **`"invalidated"` path, `inFlightSaves == 0`:** Clear all per-player state tables to nil immediately.
- **`"invalidated"` path, `inFlightSaves > 0`:** Clear `loadedData`, `invalidated`, `activeLocks`, `lastRefresh` to nil; transition `playerState = "abandoned"`. Deferred cleanup of `sessionTokens`, `inFlightSaves`, `playerState` delegated to `§6.3 Step 4` (same protocol as the drain-timeout path). The remaining in-flight saves will all complete with `confirmedSessionLoss` and write nothing.

**New state transitions added:**

- `"failed" → nil`: on `PlayerRemoving`
- `"invalidated" → nil` (immediate): on `PlayerRemoving` when `inFlightSaves == 0`
- `"invalidated" → "abandoned"` (deferred): on `PlayerRemoving` when `inFlightSaves > 0`

See architecture §4, §10.1 terminal state cleanup block, Timelines N, N-B, O (Revision 14).

---

### D-22: Ghost session when `PlayerRemoving` fires during `loadPlayer` yield (MEDIUM)

**File:** `PlayerDataManager.lua`, `loadPlayer`

**Root cause:** If a player connects then disconnects while `loadPlayer`'s `UpdateAsync` call is in progress, `PlayerRemoving` fires when `playerState == "loading"`. `disconnectPlayer` returns immediately (not "active"). `UpdateAsync` subsequently succeeds; `loadPlayer`'s §5.6 activates the session (`playerState → "active"`, `sessionTokens`, `loadedData` populated). The player is gone, but an active session exists in both memory and DataStore. The session blocks other servers for up to `LOCK_TTL` (60 s).

**Exact race sequence:**

```
1. PlayerAdded → loadPlayer → playerState="loading" → UpdateAsync yields
2. PlayerRemoving fires → disconnectPlayer: "loading" ≠ "active" → returns (no lifecycle)
3. UpdateAsync succeeds → loadPlayer §5.6 activates session → playerState="active"
4. Ghost session: "active" in memory + live token in DataStore, no one to disconnect it
```

**Fix — §5.6 presence check after confirmed acquisition:**

After the acquisition break and before session activation, check `player.Parent == nil`:
- If the player has left: perform an inline best-effort release (write `released=true` to DataStore via RELEASE_RETRIES × SAVE_BACKOFF); clear `playerState = nil`; return nil. TTL is the safety net if the release DataStore call fails.
- If the player is still present: activate the session normally.

**Ordering invariant:**
1. Acquisition confirmed (break from retry loop)
2. Presence check (`player.Parent == nil`)
3. If absent: inline release → `playerState = nil` → `return nil`
4. If present: build data record → activate session → `return data`

**Revision 14 fix (presence check):** A presence check (`player.Parent == nil`) in §5.6 after confirmed acquisition prevents the ghost session. If the player has left, an inline best-effort release is issued and `playerState` is cleared to nil.

**Revision 15 redesign — same-server rejoin during active load (Option A vs Option B):**

The Revision 14 design kicked the rejoining player (T_B) and required a fresh reconnection. This creates a kick-and-reconnect loop: T_B is kicked, T_B reconnects, if T_A's presence check has not yet cleared state T_B sees "loading" again and is kicked again. The loop terminates only when T_B reconnects after T_A's state is nil — but it requires at least two reconnection attempts.

Two designs were evaluated:

**Option A — wait-then-start (chosen):** T_B's `loadPlayer` call waits in a bounded loop (`LOAD_WAIT_TIMEOUT = 30 s`) until `playerState[userId]` becomes nil. T_B does not set any state during the wait. When playerState becomes nil:
- **Pre-load presence check** (`player.Parent == nil`): if T_B has disconnected during the wait, return nil — no state left behind.
- If present: T_B proceeds with a fresh normal load (`playerState = "loading"`, new token, fresh `UpdateAsync`).
- The existing §5.6 post-acquisition presence check remains, covering T_B leaving during acquisition.

State transitions:
- T_A's load completes: presence check → inline release → `playerState = nil`
- T_B's wait exits with nil → pre-load check passes → `playerState = "loading"` → T_B acquires

DataStore operations:
- T_A: standard acquisition `UpdateAsync` → inline release `UpdateAsync` (if presence check fails)
- T_B: independent fresh acquisition `UpdateAsync` after T_A's nil clear

Token ownership:
- T_A: captured before T_A's UpdateAsync; used for inline release callback
- T_B: generated fresh when T_B's wait exits; independent of T_A's token; no cross-operation dependency

Old operation completion behavior:
- T_A's inline release completes before T_B starts (T_B waits for `playerState == nil`, which is set only after T_A's inline release)
- T_A's token is cleared from DataStore (`released=true`) before T_B's DataStore acquisition runs

Cleanup ordering:
- T_A: presence check → inline release → `playerState = nil`
- T_B: wait exits → pre-load check → `playerState = "loading"` → UpdateAsync → §5.6 check → activation

Can T_A clear or modify T_B's session?
- No. T_B's session starts only after `playerState[userId] = nil`, which is set at the end of T_A's presence check path. T_A has no further operations after that point. The cooperative scheduler serialises T_A's nil assignment and T_B's subsequent "loading" assignment at their non-yielding call boundaries.

Failure behavior:
- T_A's load fails (playerState → "failed"): T_B's wait loop exits (`playerState != "loading"`); T_B sees non-nil state → kicked with retry message. After D-21 cleanup clears state, T_B retries and succeeds.
- Timeout: if T_A's load never completes within `LOAD_WAIT_TIMEOUT`, T_B is kicked with retry message. No state left behind.

**Option B — per-attempt generation tokens (rejected):** Each `loadPlayer` invocation registers a generation counter per userId. T_A's completion checks the generation and skips activation if T_B has superseded it.

Rejected for three reasons:
1. **Fundamental DataStore constraint:** A generation counter only supersedes T_A's in-memory state. T_B still cannot acquire the DataStore session (T_A's lock is live) until T_A releases it. T_B's UpdateAsync would be blocked by T_A's live token regardless of any in-memory generation state. The generation tracking therefore adds no latency benefit.
2. **Shared mutable state between concurrent loads:** The generation counter is a new shared mutable table that must be coordinated across T_A's completion handler and T_B's start. It introduces additional state to reason about and clear correctly.
3. **No correctness benefit over Option A:** Option A's nil check is a clean, existing state-machine guard. T_B starts only after T_A is entirely done. The cooperative scheduler's non-yielding boundary guarantees the sequencing. No cross-operation coordination is needed.

**Limitation acknowledged:** When T_A's load fails (playerState → "failed"), T_B is kicked once and must reconnect. This is acceptable: DataStore failure means subsequent loads are likely to fail too, so retry guidance is correct. See Timeline SS-3 in architecture §10.4.

See architecture §5.1 (Option A guard pseudocode and two-check ordering invariant), §5.6 (post-acquisition check), §13 (`LOAD_WAIT_TIMEOUT` constant), Timelines M, M-B, SS-3, SS-4, SS-5 (Revision 15).

---

### D-23: Stale `§6.5 disconnectSave` precondition comment (NIT)

**File:** `architecture.md`, `§6.5 disconnectSave` interface pseudocode

**Root cause:** The precondition comment states `"token is the value captured from sessionTokens before it was cleared"`. With the D-20 fix, `sessionTokens[userId]` is explicitly NOT cleared before the disconnect save — it is preserved through `disconnectPlayer` step 2 for the §6.3 Step 2 identity check. The comment implies the pre-D-20 behavior and contradicts the current design.

**Fix:** Updated comment to: `"token is the value captured from sessionTokens[userId] in disconnectPlayer step 2 (sessionTokens[userId] is NOT cleared in step 2 — it is preserved for §6.3 Step-2 identity check; it is cleared in step 7 or by §6.3 Step 4)"`.

No runtime impact. Documentation accuracy only.

See architecture §6.5 (Revision 14).

---

## Revised Requirements (Revision 10 additions)

| ID | Requirement | Source defect | Architecture section |
|---|---|---|---|
| R28 | `savePlayer`'s §6.3 completion handler must apply a dual identity check (`sessionTokens[userId] == token`, the captured value) before modifying any per-player state. If the check fails (new session T_B active, or state fully cleaned up), the completion must return false without modifying `playerState`, `invalidated`, or calling `Kick`. The decrement (Step 1) is still performed unconditionally before the check. | D-20 | §6.3 |
| R29 | `savePlayer`'s `confirmedSessionLoss` branch must check `playerState[userId]` before invalidating: (a) if `playerState == "active"`, apply invalidation and kick as before; (b) if `playerState == "abandoned"` or `"disconnecting"`, log a warning and fall through to drain-timeout cleanup without setting `"invalidated"`. Drain-timeout cleanup (playerState == "abandoned" AND inFlightSaves == 0 after decrement) clears `sessionTokens[userId] = nil` and `playerState[userId] = nil`. | D-20 | §6.3 |
| R30 | `disconnectPlayer` step 2 must NOT clear `sessionTokens[userId] = nil`. `sessionTokens` must remain set to the session token until step 7 cleanup (normal / save-failed paths) or until §6.3 Step 4 (drain-timeout path). This preserves the dual identity check in §6.3 for the full period that in-flight saves from the old session may complete. | D-20 | §10.1 step 2, §10.1 step 7 |

---

## Summary of Changes from Revision 9 (c10bd86)

| Issue | Revision 9 problem | Revision 10 fix |
|---|---|---|
| D-20 — §6.3 `confirmedSessionLoss` unconditionally sets "invalidated" | No dual identity check on save completion; `confirmedSessionLoss` fired regardless of playerState; "abandoned" → "invalidated" blocked rejoin permanently | Dual identity check (sessionTokens==capturedToken) added as Step 2; Step 3 applies invalidation only when state=="active"; Step 4 drain-timeout cleanup clears sessionTokens+playerState when abandoned+counter==0 |
| D-20 — `sessionTokens` cleared in step 2 prevented §6.3 identity check | `disconnectPlayer` cleared `sessionTokens[userId]=nil` before drain wait; §6.3 saw nil, identity check always failed, state never cleared → permanent block | Step 2 no longer clears sessionTokens; Step 7 cleanup and §6.3 Step 4 clear it at the correct point |
| D-20 — `player:Kick()` called without nil check | §6.3 used the outer `player` parameter, which may be nil if the player left before the save completed | Changed to `Players:GetPlayerByUserId(tonumber(userId))` with nil check before kick |

---

## D-20 Deep Code-Level Review (Revision 10, commit 52ab58f)

**Review objective:** Adversarial validation that D-20 completely resolves the §6.3 session-invalidation and drain-timeout race conditions without introducing regressions. All 11 adversarial scenarios from the review request were traced.

**Method:** Each claim in §6.3, §10.1, Timelines E/G/H/I/K/L, and DT-1–DT-6 was validated independently. The cooperative Roblox scheduler (single coroutine at a time between yields) was used to bound race windows. All paths through §6.3 were traced with and without `confirmedSessionLoss`, with and without each state value.

**Verdict: PASS WITH RISKS**

| Severity | Count | IDs |
|---|---|---|
| Critical | 0 | — |
| High | 0 | — |
| Medium | 3 | M-1, M-2, M-3 |
| Low | 1 | L-1 |

---

### Finding M-1: Timeline L states the scenario is "possible if T_A released normally" — structurally false

**Severity:** Medium — documentation error that misrepresents the safety margin of Step 1

**Location:** `architecture.md` Timeline L note (Revision 10)

**Finding:** The note claimed "possible if T_A released normally (not drain-timeout) and an in-flight save completed very late." This is incorrect. The scenario (T_A save completing while T_B is active) is structurally impossible in both paths:

- **Normal path:** `disconnectPlayer` drain waits until `inFlightSaves=0`; `disconnectSave` completes (counter goes 1→0); step 7 cleanup sets `playerState=nil`. By the time T_B can load, every T_A save has completed and decremented. No save is "very late."
- **Drain-timeout path:** §5.1 blocks T_B until §6.3 Step 4 fires. Step 4 requires `inFlightSaves==0`. It fires in the same call that decremented the last counter slot. T_B cannot start until that exact save finished.

**Safety implication:** If the invariant were violated (scheduler anomaly, future code change), T_A's Step 1 decrement would reduce T_B's `inFlightSaves` counter — Phase-2 could then exit before T_B's save completes. Step 2 blocks further T_A state modifications but cannot undo the decrement.

**Fix applied:** Timeline L note replaced with structural impossibility proof (architecture.md); DT-4 expanded with explicit both-path proof (test-results.md).

---

### Finding M-2: §6.3 Step 4 leaves `inFlightSaves[userId] = 0`, inconsistent with §4 cleanup guarantee

**Severity:** Medium — documentation inconsistency; harmless at runtime

**Location:** `architecture.md` §6.3 Step 4 and §4 cleanup note

**Finding:** §4 states: "After `disconnectPlayer` completes (whether via normal release or any terminal path), all per-player state tables are cleared to nil: ..., `inFlightSaves`, ...". In the drain-timeout path, `disconnectPlayer` exits with `inFlightSaves > 0`. The final cleanup happens in §6.3 Step 4, which (before this review) only cleared `sessionTokens` and `playerState` — leaving `inFlightSaves = 0` (not nil). T_B's first save (`(0 or 0) + 1 = 1`) and all Phase-2 checks (`(0 or 0) = 0`) work correctly, but the §4 "cleared to nil" guarantee was violated.

**Fix applied:** `inFlightSaves[userId] = nil` added to §6.3 Step 4 (architecture.md); protocol table updated.

---

### Finding M-3: DT-6 had no concrete test for §6.3 Step 4 → Phase-2 signal chain

**Severity:** Medium — test-coverage gap for a critical correctness path

**Location:** `test-results.md` Scenario DT-6

**Finding:** DT-6 only referenced BC-2 and BC-5 without providing a concrete step-by-step trace of the specific §6.3 Step 4 → `inFlightSaves=0` → Phase-2 observer exits → `disconnectCount -= 1` signal chain. This chain is the core correctness claim of D-20 (D-17 fix) and had no self-contained verification.

**Fix applied:** DT-6 replaced with a concrete signal chain test (test-results.md). DT-7 and DT-8 add counter-guard and idempotency tests.

---

### Finding L-1: Risk 8 unaffected by D-20; remains accepted and unresolved

**Severity:** Low — documented limitation, no regression

**Location:** `architecture.md` §15 Risk 8; §7.5

**Finding:** An in-flight `refreshSession` task that completes after `activeLocks[userId]` is cleared can write `_session.since = os.time()` to DataStore, extending the TTL anchor in the abandoned path. D-20's preservation of `sessionTokens` through `disconnectPlayer` step 2 does not affect this risk — the refresh task captured its token before `disconnectPlayer` ran, and `sessionTokens` preservation only changes what the §6.3 Step 2 identity check reads, not what the refresh callback captures or writes. The dual identity check in §7.2 correctly prevents local state corruption, but cannot prevent the DataStore write that already occurred inside the callback.

**D-20 interaction:** Confirmed none. Risk 8 is unchanged by D-20.

**Status:** Accepted. No minimal fix is feasible without reading shared mutable state inside the refresh callback (against §7.1 design constraint) or adding a DataStore write in the drain-timeout path (not feasible when DataStore is unavailable). Worst-case delay is ~20 s beyond expected TTL expiry. See §15 Risk 8 for the updated mitigation note.

**Fix applied:** §15 Risk 8 updated with explicit D-20 interaction analysis (architecture.md). DT-9 added as a concrete Risk 8 scenario (test-results.md).

---

### Additional correctness checks (all passed)

| Scenario | Result |
|---|---|
| Step 1 ordering: decrement before identity check | Correct — if Step 2 returned false before Step 1, inFlightSaves would stay > 0 → Phase-2 deadlock. Ordering rationale added to protocol table. |
| Step 3 + Step 4 ordering: confirmedSessionLoss fall-through then drain-timeout cleanup | Correct — Step 3 "abandoned" path falls through to Step 4; Step 4 fires when counter==0 regardless. |
| `confirmedSessionLoss` and `saveSucceeded` mutual exclusivity | Correct — the for loop breaks on the first `ok==true` outcome; both cannot be true simultaneously. |
| §6.3 Step 4 ordering safety (sessionTokens → inFlightSaves → playerState) | Safe — cooperative scheduler ensures the three assignments execute atomically before another coroutine runs. No observable intermediate window. |
| §6.3 Step 4 second execution blocked | Correct — Step 2 catches it: `sessionTokens==nil ≠ capturedToken` → return false. |
| Phase-2 exit after Step 4 sets inFlightSaves=nil | Correct — `(nil or 0) = 0 → 0 > 0 is false` → Phase-2 exits. |
| `disconnectSave` token passed explicitly | Correct — token captured in step 2 (`local token = sessionTokens[userId]`) before sessionTokens is cleared; passed as parameter to disconnectSave and releaseSession. |
| Cleanup invariant: all tables nil after normal path | Confirmed — step 7 clears all seven tables including sessionTokens (now explicitly preserved until step 7). |
| Cleanup invariant: drain-timeout path | Confirmed — §6.3 Step 4 now clears sessionTokens, inFlightSaves, playerState; loadedData cleared by disconnectPlayer timeout block; activeLocks cleared in step 2. |

---

## D-21 Safety Proof (Revision 15)

The following proofs establish that D-21 terminal cleanup cannot interfere with a newer session. Each proof uses explicit timelines and identifies every identity check. See architecture §10.4 Timelines P–S for the full traces.

**Proof 1 — Failed-state cleanup cannot clear a newer load:**

The §5.1 guard rejects any `loadPlayer` call when `playerState[userId]` is non-nil. `"failed"` is non-nil and non-`"loading"` → the else branch applies → T_B blocked (warn + return nil). Therefore T_B cannot have set `playerState = "loading"` while state is `"failed"`. When D-21 cleanup fires and clears `playerState = nil`, T_B has not yet started — there is no T_B session to clear. Identity check not needed: `"failed"` state has no session token (§5.6 never ran) and no async operations are outstanding.

**Proof 2 — Invalidated-state deferred cleanup cannot clear a newer session:**

§6.3 Step 4 fires only when `playerState == "abandoned"` and `inFlightSaves == 0`. T_B's session uses `"loading"` or `"active"` state. `"abandoned"` is non-nil and non-`"loading"` → §5.1 blocks T_B while state is `"abandoned"`. After Step 4 sets `playerState = nil`, T_B can start. Step 4 fires exactly once per abandoned session. T_B's state is never `"abandoned"`, so Step 4 cannot fire against T_B's session.

**Proof 3 — In-flight save decrements cannot corrupt T_B session counters:**

Structural invariant: in the normal path, `disconnectPlayer` drain waits for `inFlightSaves == 0` before step 7 cleanup sets `playerState = nil`; in the drain-timeout path, §6.3 Step 4 sets `playerState = nil` in the same non-yielding call that decrements the last slot. In both paths, T_B's load starts only after the last T_A decrement has already executed. No T_A decrement event can occur while T_B's `inFlightSaves` counter is active. If this structural invariant were violated, §6.3 Step 2 (identity check: `sessionTokens[userId] == token`) would block further T_A state modifications — but cannot undo the decrement. The structural guarantee must hold.

**Proof 4 — In-flight refresh cannot cause local-state corruption:**

A refresh task completing while `playerState` is `"invalidated"` or `"abandoned"` is blocked by §7.2's first identity check (`playerState == "active"` fails). A stale T_A refresh completing while T_B is `"active"` is blocked by §7.2's second identity check (`sessionTokens[userId] == T_B ≠ capturedToken(T_A)` fails). D-21 terminal cleanup clears `activeLocks[userId]` in all paths (immediate and deferred), stopping new refresh scheduling. Any in-flight refresh at the time of cleanup completes with the dual identity check.

**Proof 5 — Deferred cleanup (§6.3 Step 4) cannot execute against a newer session:**

Step 4's guard (`playerState == "abandoned"`) is a strict filter. T_B's session state is `"loading"` or `"active"`, never `"abandoned"`. Step 4 cannot match a T_B session. After Step 4 fires for T_A's session and sets `playerState = nil`, T_B's subsequent `playerState = "loading"` is a new state machine transition — no Step 4 event is registered or pending for T_B's generation.

---

## Summary of Changes from Revision 13 (940520c)

| Issue | Revision 13 problem | Revision 14 fix |
|---|---|---|
| D-21 — `playerState` persists as `"failed"` or `"invalidated"` after `PlayerRemoving` | `disconnectPlayer` returned immediately for these terminal states without cleanup; `playerState` stayed non-nil permanently, blocking same-server rejoin until server restart | Added terminal state cleanup block in `disconnectPlayer` before the `"active"` guard: `"failed"` → immediate clear; `"invalidated"` → immediate clear if `inFlightSaves==0`, or `→ "abandoned"` if `inFlightSaves>0` (reuses §6.3 Step 4 deferred cleanup protocol) |
| D-22 — Ghost session when `PlayerRemoving` fires during `loadPlayer` yield | `loadPlayer`'s §5.6 activated the session even if the player left while `UpdateAsync` was in progress; no one would subsequently run disconnect; session blocked other servers for `LOCK_TTL` | Added presence check (`player.Parent == nil`) in §5.6 after confirmed acquisition but before session activation; if absent: inline best-effort release, `playerState = nil`, return nil |
| D-23 — Stale `§6.5` precondition comment | Comment said "token captured from sessionTokens before it was cleared" — contradicted D-20 fix which preserves `sessionTokens` in step 2 | Updated comment to accurately reflect that `sessionTokens[userId]` is NOT cleared in step 2 and is preserved for §6.3 Step-2 identity check |
| Risk 1 — `UpdateAsync` nil behavior (was UNRESOLVED) | Described as unresolved platform behavior | RESOLVED by official Roblox documentation: "If the callback returns nil, the write operation is cancelled and the value remains unchanged." Design correctness unaffected; both return-value behaviors handled. |
| Risk 3 — `GenerateGUID` HTTP premise (was documented risk) | Stated that `HttpService:GenerateGUID` requires HTTP requests enabled in Studio | DOWNGRADED to non-issue: official docs confirm no `Network` capability required; function is a local operation. |
| BindToClose 30s limit (was undocumented) | 25s deadline explained without reference to Roblox's actual limit | Added confirmed 30s Roblox shutdown window; documented 5s buffer rationale and remaining limitation. |

## Summary of Changes from Revision 14

| Issue | Revision 14 problem | Revision 15 fix |
|---|---|---|
| D-22 — same-server rejoin kick-and-reconnect loop | T_B kicked immediately on seeing "loading" state; T_B had to reconnect; if T_A's presence check hadn't yet cleared state, T_B was kicked again (loop) | Option A: T_B waits in §5.1 (up to `LOAD_WAIT_TIMEOUT` = 30 s) for `playerState` to become nil; then pre-load presence check; then fresh load — no kick during normal wait; loop eliminated |
| D-22 — missing pre-load presence check | §5.6 (post-acquisition) check existed but no check for T_B leaving during the §5.1 wait period | Pre-load presence check added after wait exits with nil, before `playerState = "loading"` is set; covers all yielding windows |
| D-22 — Option B analysis absent | No documented rationale for not using per-attempt generation tokens | Full Option A vs Option B analysis added to §5.1 and implementation report; Option B rejected (DataStore lock cannot be superseded by in-memory generation) |
| D-21 — no safety proofs | Terminal cleanup safety stated but not proven with explicit timelines | Five safety proofs added (Timelines P–S in §10.4): failed-state cannot clear newer load; deferred cleanup cannot fire against T_B; in-flight save decrements cannot corrupt T_B; refresh operations blocked by dual identity check; Step 4 guard prevents firing against T_B |
| `LOAD_WAIT_TIMEOUT` constant | No constant defined for the §5.1 wait timeout | `LOAD_WAIT_TIMEOUT = 30 s` added to §13 Constants |

---

## Adversarial Review Findings — Revision 16

**Scope:** Focused adversarial review of Option A (§5.1 wait-then-start) load serialization invariant, timeout correctness, failed-state cleanup ownership, and inline release failure safety. All findings were derived by exhaustive timeline analysis. No runtime tests have been executed.

---

### Finding R16-F1 (Medium — Design Fix Applied): §5.6 inline release does not break early on `ok=true, result=nil`

**Problem (pre-Revision-16):** When T_A's post-acquisition presence check fails and inline release runs, the callback returns `nil` if another server has already acquired the session (token mismatch in DataStore). This produces `ok=true, result=nil`. The original loop did not handle this case: the success `break` check failed (`result == nil`), and the `not ok` retry-wait check was also false (`ok=true`), so the loop advanced to the next attempt and called `UpdateAsync` again. All `RELEASE_RETRIES` were spent even though the first `nil` result already proved the session was held by another server and could not be released.

**§8.2 `releaseSession`** already has the correct early-exit pattern for this case ("Another server holds this session; treat as effectively released"). §5.6 inline release was inconsistent with it.

**Fix (Revision 16):** Added an explicit `break` after the success check that fires when `ok=true` and either `result == nil` or `result._session.token ~= token`. This aligns §5.6 with §8.2 behavior and prevents wasting the remaining RELEASE_RETRIES.

**Correctness classification:** Pre-fix behavior was **not a correctness bug** — the loop exited after all retries and `playerState = nil` was set regardless, allowing T_B to start normally. The fix is an **efficiency correction**: inline release now exits as fast as possible, reducing the window where `playerState = "loading"` blocks T_B unnecessarily.

**Proof that T_B is not incorrectly activated after inline release failure:** The DataStore lock is still live with T_A's token (TTL not expired). T_B starts acquisition after `playerState = nil`. T_B's callback (§5.3) sees `current._session.token == T_A ≠ T_B`; session not expired; not released → callback returns `nil` → §5.5 "confirmed session loss" path → `playerState = "failed"`, T_B kicked ("active on another server"). T_B is **NOT activated**. This is **PROVEN BY CONTROL FLOW** (the DataStore is the enforcing mechanism; in-memory state is irrelevant to activation blocking).

---

### Finding R16-F2 (Medium — Documentation): Ghost DataStore session risk after F-1 path (all acquisition retries `ok=false`) is undocumented

**Problem:** When all `LOAD_RETRIES` return `ok=false` (DataStore service errors), `playerState = "failed"` and the player is kicked. D-21 "failed" cleanup correctly clears in-memory state but cannot release the DataStore session, because no confirmed token is available. If any acquisition attempt's callback executed and wrote T_A's token before the error, the session is ghost-acquired for up to `LOCK_TTL` (60 s). Same behavior as the abandoned path (Risk 7), but was not documented.

**Fix (Revision 16):** Added Timeline O-B in §10.4 (explicit ghost-session timeline) and Risk 9 in §15 (ghost DataStore session after F-1 path). No design change required; accepted as a known limitation consistent with existing Risk 7 behavior.

**Classification:** Ghost-session risk is **INFERRED** — requires runtime testing to confirm whether Roblox DataStore at-least-once semantics produce a committed-write-with-lost-ack outcome under `ok=false` conditions. TTL expiry is **PROVEN SUFFICIENT** as a safety net once a ghost session is assumed.

---

### Finding R16-F3 (Low — Documentation): Cross-player PlayerRemoving cleanup ordering undocumented

**Problem:** When T_B is in the §5.1 wait loop and T_A's load fails (Timeline O scenario), T_A sets `playerState = "failed"` and kicks both T_A and T_B. T_B's `PlayerRemoving` may fire before T_A's. T_B's D-21 "failed" cleanup clears `playerState = nil`. When T_A's `PlayerRemoving` fires, `disconnectPlayer` sees `playerState = nil` → guard (`playerState ~= "active"`) → returns immediately. This cleanup ordering was not documented and the correctness of the cross-ownership case was not proven.

**Fix (Revision 16):** Updated Timeline O in §10.4 to show the full two-PlayerRemoving sequence and explicitly prove that cross-cleanup ordering is benign. No design change required.

**Why it is safe:** "failed" state has no session token (`sessionTokens` was never set), no active saves (`inFlightSaves` was never set), and no data (`loadedData` was never set). D-21 "failed" cleanup is unconditional (`playerState = nil; invalidated = nil`) and idempotent: regardless of which PlayerRemoving fires first, the final state is identical (both nil). **PROVEN BY CONTROL FLOW.**

---

### Finding R16-F4 (Low — Documentation): Non-yielding serialization boundary between wait-loop exit and `playerState = "loading"` not explicitly documented

**Problem:** The correctness of the load serialization invariant (no two `loadPlayer` invocations simultaneously own the loading lifecycle) depends on the fact that the sequence from "wait loop exits" to `playerState[userId] = "loading"` is entirely non-yielding and therefore atomic from the cooperative scheduler's perspective. This guarantee was implicit in the design but not documented. Without an explicit note, the invariant proof cannot be verified without knowledge of Lua scheduler semantics.

**Fix (Revision 16):** Added explicit point 5 to the §5.1 "Two-check ordering invariant" block: names the specific non-yielding operations, states the cooperative-scheduler guarantee, and concludes both sub-properties: (a) no two waiters pass the guard simultaneously, and (b) T_B cannot be incorrectly rejected after T_A's nil-clear. No design change required.

**Classification:** Proof status upgraded from **IMPLICIT** to **PROVEN BY CONTROL FLOW** (documented).

---

### Full adversarial review summary

| Claim | Classification | Finding |
|---|---|---|
| Load serialization invariant: no two `loadPlayer` calls simultaneously own the lifecycle | **PROVEN BY CONTROL FLOW** | Non-yielding boundary documented (R16-F4). §5.1 guard structurally prevents simultaneous ownership. |
| Timeout correctness: T_B cannot be incorrectly rejected after T_A clears state | **PROVEN BY CONTROL FLOW** | Loop exit and nil check are non-yielding; no race possible at cooperative-scheduler boundaries. |
| Failed-state cleanup cannot clear a newer load | **PROVEN BY CONTROL FLOW** | §5.1 blocks all new loads while `playerState` is non-nil; T_B starts only after cleanup. Cross-cleanup ordering (R16-F3) is benign. |
| Inline release failure cannot allow T_B to be incorrectly activated | **PROVEN BY CONTROL FLOW** | DataStore lock with T_A's token is live; T_B's callback correctly blocks; T_B kicked ("active on another server"). |
| `LOCK_TTL` = 60 s is sufficient after inline release failure | **INFERRED SUFFICIENT** | T_A acquired at t=0; inline release exits by ~t=10 s; T_B starts acquisition at ~t=10 s; session is 10 s old, well inside LOCK_TTL. Requires runtime verification for exact timing. |
| Ghost DataStore session risk (F-1 path) | **INFERRED RISK** | Requires runtime confirmation of at-least-once DataStore semantics under `ok=false` conditions. TTL safety net is proven. See R16-F2 and §15 Risk 9. |

---

---

## Revision 17 Review Findings

### Finding R17-F5 (Critical — Design Fix Applied): `disconnectPlayer` lacks player-object identity check at active-session boundary

**The bug:** A stale `PlayerRemoving` for a player that never owned the current session can reach `disconnectPlayer`'s active-session code and incorrectly disconnect a newer active session.

**Concrete sequence:**
1. T_A starts loading → `playerState = "loading"`
2. T_B joins → §5.1 wait loop (or §5.1 else branch if state is "failed")
3. T_A's load fails → `playerState = "failed"` → T_A kicked; T_B kicked
4. T_A's `PlayerRemoving` fires → D-21 cleanup → `playerState = nil`
5. T_C connects, loads, activates → `playerState = "active"` (T_C's session; `sessionTokens[userId] = T_C_token`)
6. T_B's `PlayerRemoving` fires (delayed — plausible at second-level timing)
7. `disconnectPlayer(userId, T_B_player)`:
   - `shuttingDown` is false → skip two-phase wait
   - `playerState == "active"` → NOT "failed" or "invalidated"
   - `playerState ~= "active"` check → FALSE → **does not early-return**
   - `shuttingDown[userId] = true`; captures `sessionTokens[userId]` = T_C's token
   - Drains T_C's saves; writes T_C's data with T_C's token (DataStore agrees → save succeeds)
   - Releases T_C's DataStore session; step-7 cleanup sets `playerState = nil`
   - **T_C is data-less while still on the server.**

**Why the timing is realistic:** `kick()` sends a network message; `PlayerRemoving` fires when the server receives the disconnect notification. T_C's `UpdateAsync` may complete (activating T_C) faster than T_B's network round-trip back to the server. This race is plausible at second-level timing in production.

**Fix (Revision 17):** Add `activePlayers[userId] = player` to session activation (§5.6, same non-yielding block as `playerState = "active"`). Add an identity guard in `disconnectPlayer` after the terminal-state guards:
```
if activePlayers[userId] ~= player then
    return   -- stale PlayerRemoving; this player did not activate the current session
end
```
Clear `activePlayers[userId] = nil` in every cleanup path: D-21 "invalidated" cleanup, drain-timeout path, save-failed path, and step-7 cleanup.

**Why this does not affect correct callers:**
- T_C's own `PlayerRemoving`: `activePlayers[userId] == T_C_player == player` → identity check passes → normal disconnect. ✅
- BindToClose calling `disconnectPlayer(userId, T_C_player)`: same player object → passes. ✅
- Two-phase wait observer (BindToClose or PlayerRemoving racing): `shuttingDown` guard fires first; identity check never reached. ✅
- After step-7 cleanup, `activePlayers = nil`; next session sets it fresh. ✅

**Does D-21 "failed" cleanup need an identity guard?** No. The "failed" branch (`if playerState == "failed"` → `playerState = nil; invalidated = nil; return`) exits before reaching the active-session code and cannot touch `sessionTokens`, `loadedData`, or any active-session state. The identity issue is at the active-session boundary only.

**Classification:** PROVEN BY CONTROL FLOW after fix. The bug without the fix is PROVEN BY CONTROL FLOW.

---

### Revision 17 — Risk 9 TTL anchor and recovery correction

The Revision 16 adversarial review stated "TTL is INFERRED SUFFICIENT" with an estimated 10-second loop duration. This estimate was not a correctness proof.

**Correct analysis (Revision 17):**

**TTL anchor:** `_session.since` = `os.time()` written by the acquisition callback. Because `activeLocks[userId]` is never set during inline release (or during a failed load), no `refreshSession` task can run. The TTL anchor is fixed at callback execution time and cannot be extended.

**No guaranteed maximum recovery time from `loadPlayer` start:** `pcall(UpdateAsync, ...)` yields until DataStore responds. Roblox does not publish a maximum per-call latency. The inline release loop, the LOAD_RETRIES loop, and their backoff waits all depend on DataStore latency. The total time from `loadPlayer` start to `playerState = nil` is unbounded. There is no guaranteed maximum recovery time measured from `loadPlayer` start.

The 60-second guarantee is from `_session.since` only. If the loop takes longer than 60 s (possible under severe DataStore slowness), the session may already be expired when `playerState = nil` is set, allowing immediate recovery.

**Case C + Case D interaction:** Under standard read-your-writes DataStore consistency, if attempt 1 commits T_A's token, attempt 2's callback reads it back and load succeeds (no "failed" state, no ghost session). F-1 ghost sessions require eventual-consistency lag where committed writes are not immediately visible to subsequent callbacks. This is PLATFORM-BEHAVIOR-DEPENDENT and cannot be proven from the design alone.

---

### Revision 17 — DataStore ambiguous outcomes (Cases A through D)

| Case | Trigger | DataStore state | Local playerState | Ghost session | Recovery | Stale completion risk |
|---|---|---|---|---|---|---|
| A: Callback never executes | DataStore rejects before callback | Unchanged | "loading" → "failed" | None | D-21 cleanup; immediate rejoin | None |
| B: Callback executes, write does not commit | Roblox DataStore engine fails to commit | Unchanged | "loading" → "failed" | None | Same as A | None |
| C: Write commits, ack lost | Write committed; network error before pcall receives ok=true | T_A's session live (token+since) | "loading" → "failed" | Yes — blocked for LOCK_TTL from `_session.since` | D-21 clears local state; ghost blocks other loads until TTL expires | None — `sessionTokens` never set; activeLocks never set; no saves/refreshes possible |
| D: Callback retried by Roblox | Roblox internally retries UpdateAsync callback | Same as first execution (idempotent check: token match → return current; since NOT updated) | Depends on first execution outcome | Same as first execution | Same as first execution | §6.3 Step 2 (capturedToken ≠ sessionTokens for newer session); §7.2 dual identity check |

**Cases A and B** are observationally identical to the caller — both yield `ok=false`. The design handles them identically and correctly.

**Case C probability:** Under read-your-writes consistency, attempt 2's callback would see attempt 1's committed write (`token == token` → `pcall` returns `ok=true` → load succeeds). F-1 ghost sessions in practice require consistency lag. PLATFORM-BEHAVIOR-DEPENDENT.

**Case D idempotency proof:** The acquisition callback checks `current._session.token == token`. On a retry, this evaluates as: (a) first attempt committed → `token == token` → returns `current` as-is → `_session.since` unchanged → no TTL extension → `pcall` returns ok=true → load succeeds (not a "failed" case); (b) first attempt did not commit → `token` not found → fresh acquisition write → standard path. All save and release callbacks use the same captured-token pattern; retried callbacks see the same state as the first execution or a state consistent with it.

---

### Revision 17 — Failed-state cleanup event independence

**PlayerRemoving delay:** If `PlayerRemoving` is delayed for T_A (failed load), `playerState = "failed"` persists. Any same-server rejoin attempt by the same user during this window: Roblox does not fire `PlayerAdded` for a userId already in `Players`. Same-server rejoin is structurally impossible while the original player object is still present. §5.1's non-nil guard provides redundant protection. No correctness issue.

**Cleanup not executed before rejoin:** Cannot occur for same-server rejoin (Roblox engine prevents PlayerAdded while PlayerRemoving has not fired). Can occur cross-server: a different server has its own `playerState` table (all nil); that server's load sees the DataStore state (possible ghost session via Risk 9). No local state interaction.

**Another player object's removal cleaning failed-state:** T_B's `PlayerRemoving` can fire when `playerState == "failed"` (T_B saw "failed" and was kicked). D-21 "failed" cleanup correctly sets `playerState = nil` and `invalidated = nil`. This is safe — the cleanup is idempotent; "failed" state has no token, data, or in-flight operations. T_A's subsequent `PlayerRemoving` sees nil → early return.

**However:** T_B's `PlayerRemoving` can ALSO fire when `playerState == "active"` (T_C activated between T_A's cleanup and T_B's disconnect). This was the R17-F5 bug. After the fix, the `activePlayers` guard prevents T_B from proceeding to the active-session disconnect code.

**Can D-21 "failed" cleanup clear a newer "loading" session?** No. If T_C is loading, `playerState == "loading"`. The "failed" check is false; the "invalidated" check is false; `playerState ~= "active"` → early return. "loading" state is unreachable by the "failed" cleanup path.

**Can D-21 "failed" cleanup clear a newer "active" session?** Pre-Revision-17: yes (the R17-F5 bug). Post-Revision-17: no (`activePlayers` identity guard prevents it).

**Does failed-state cleanup need an attempt identity guard?** The D-21 "failed" branch itself does not. It only clears `playerState` and `invalidated` and always exits before the active-session code. The required identity guard is at the active-session boundary of `disconnectPlayer` (the `activePlayers` check added in R17-F5).

### Finding R18-F6 (Medium — Design Fix Applied): `disconnectPlayer` "invalidated" cleanup branch lacks player-object identity guard

**The gap:** The D-21 "invalidated" cleanup branch in `disconnectPlayer` executed before the D-23 `activePlayers` guard (line 924 vs. line 965 in Revision 17). A stale `PlayerRemoving` from an older Player object T_A could enter the "invalidated" branch when T_C held `playerState = "invalidated"` and execute the full cleanup — including clearing `loadedData`, `sessionTokens`, `activePlayers`, `activeLocks`, `lastRefresh` — without any ownership check.

**Root cause:** D-23 (Revision 17) was placed after the terminal-state cleanup branches, protecting only the active-session path. The "failed" branch was correctly analyzed as identity-independent (activePlayers is nil for failed sessions). The "invalidated" branch was not analyzed separately and received no guard.

**Transition audit:** `playerState = "invalidated"` can only be set via §6.3 Step 3 (autosave session loss), §7.2 (refresh result), or §7.3 (refresh TTL expiry). All three paths require `playerState == "active"` as a precondition (dual identity check). `activePlayers[userId]` is set in §5.6's activation block in the same non-yielding sequence as `playerState = "active"`. Therefore `activePlayers[userId]` is non-nil when `playerState[userId]` is first set to `"invalidated"`, and remains non-nil in `"invalidated"` state until the authorized D-24 cleanup executes. The precise invariant is: `activePlayers[userId]` is non-nil in `"active"` and `"disconnecting"` states, and remains non-nil in `"invalidated"` until the matching Player object passes D-24 and performs cleanup; it is nil in `"failed"` and `"abandoned"` states, subject to the documented transition paths. These invariants describe stable coroutine boundaries. Cleanup may temporarily update the two tables in sequence, but those updates occur within non-yielding blocks, preventing another coroutine from observing an intermediate state.

**Proof that `activePlayers` cannot be cleared while `playerState` remains `"invalidated"`:** Every path that clears `activePlayers` is in `disconnectPlayer` and also transitions `playerState` away from "invalidated" (to nil or "abandoned") atomically in the same non-yielding block. No intermediate state where `activePlayers == nil` and `playerState == "invalidated"` can be observed by any coroutine.

**Functional correctness in Revision 17:** T_A's unauthorized "invalidated" cleanup produced the same end state as T_C's authorized cleanup in all cases, because the cooperative scheduler's atomicity of non-yielding blocks, combined with §6.3's token-based Step 4 completion, prevented any data corruption. The gap was an ownership violation, not a data-corruption bug.

**Why it still required a fix:** The ownership violation would become a correctness risk if any future path assumes exclusive cleanup ownership for the "invalidated" branch (e.g., per-attempt generation tokens, reconnect grace window, or any path that takes different action depending on who cleared the state). Fixing it now closes the gap before any such dependency can be introduced.

**Fix (Revision 18 — D-24):** Add an inline identity guard at the start of the "invalidated" cleanup branch, before any state mutation:

```lua
if playerState[userId] == "invalidated" then
    if activePlayers[userId] ~= player then
        return   -- stale PlayerRemoving; this player did not own the invalidated session
    end
    -- Existing cleanup unchanged
end
```

The "failed" cleanup correctly remains identity-independent. The D-23 active-session guard is unchanged.

**§6.3 Step 4 is unaffected:** Both paths to "abandoned" (D-21 "invalidated" Case B, drain-timeout) clear `activePlayers` before or in the same non-yielding block as the `playerState → "abandoned"` transition. By the time Step 4 fires, `activePlayers` is already nil. Step 4 does not need to clear `activePlayers`. Proven by control flow.

**State-by-state safety with D-24 guard:**

| T_C's state | Guard that stops T_A | Mutations by T_A | Safe? |
|---|---|---|---|
| loading | `~= "active"` guard | none | ✅ Proven |
| active | D-23 guard | none | ✅ Proven (R17-F5) |
| disconnecting | Single-owner wait → return | none | ✅ Proven |
| failed | "failed" branch executes; `activePlayers` nil; T_A clears T_C's failed state | playerState, invalidated | ✅ Proven safe; identity-independent by design |
| invalidated | **D-24 guard (new)** | none | ✅ Proven |
| abandoned | `~= "active"` guard | none | ✅ Proven |
| released | `~= "active"` guard | none | ✅ Proven |

---

## Summary of Changes from Revision 17

| Issue | Revision 17 problem | Revision 18 fix |
|---|---|---|
| "invalidated" cleanup lacks ownership check | D-21 "invalidated" branch executed before D-23 guard; stale PlayerRemoving could clear T_C's session data without identity verification | D-24: added `activePlayers ~= player` guard at start of "invalidated" branch; proven safe by transition audit (activePlayers non-nil when "invalidated" is reached; no path clears it while playerState remains "invalidated") |

---

## Summary of Changes from Revision 16

| Issue | Revision 16 problem | Revision 17 fix |
|---|---|---|
| Stale PlayerRemoving disconnects newer active session | `disconnectPlayer` had no guard preventing T_B's late PlayerRemoving from proceeding to T_C's active-session disconnect code when `playerState == "active"` | Added `activePlayers[userId] = player` at session activation (§5.6); added `activePlayers ~= player` guard in `disconnectPlayer` before active-session code; cleared `activePlayers` in all cleanup paths |
| Risk 9 — 10s timing estimate presented as proof | "loop exits at approximately 10 seconds" used to infer TTL sufficiency — DataStore latency is unbounded; no guaranteed maximum from loadPlayer start | Corrected: 60s guarantee is from `_session.since` only; no guaranteed maximum from loadPlayer start; DataStore latency not bounded; clarified that Case C + Case D interaction may prevent ghost sessions under standard consistency |
| DataStore ambiguous outcomes undocumented | Cases A–D not analyzed separately | Cases A–D analysis added to implementation report |
| Failed-state cleanup event independence not fully analyzed | T_B's late-firing PlayerRemoving when T_C is "active" not covered | Added explicit analysis of event independence; documented R17-F5 as the fix for the cross-player scenario |

---

## Source-Code Review Against Revision 18 Architecture (2026-11-25)

> **Scope:** Independent static review of the working-tree source on branch `claude-review/phase-1`
> (Initial Commit `22a5bb9`). Findings use SR-nnn identifiers distinct from the D-nn defects that
> covered commit `b05aa20`. See `source-review.md` for the full report.

**Branch topology note:** The `claude-review/phase-1` branch contains the **original pre-b05aa20
source** (Initial Commit). `b05aa20` (session-locking rewrite) is on a parallel branch and is NOT
present in the working tree. Neither the initial-commit source nor b05aa20 meets the Revision 18
architecture; a fresh implementation is required.

### Findings Summary

| ID | Severity | File | Description |
|---|---|---|---|
| SR-001 | Critical | `PlayerDataManager.lua:39–63` | Failed DataStore load indistinguishable from new player; default data saved on error |
| SR-002 | Critical | `PlayerDataManager.lua:71` | No session ownership; `SetAsync` with no token; last-writer-wins across server instances |
| SR-003 | Critical | `PlayerDataManager.lua:65–77` | `savePlayer` guard (`if not data`) does not block saves after a load error |
| SR-004 | Critical | `PlayerDataManager.lua:120–124` | BindToClose saves are sequential with no timeout; late saves cut off at ~30 s |
| SR-005 | High | `PlayerDataManager.lua:71,104–113` | Autosave uses `SetAsync` without ownership check |
| SR-006 | High | `PlayerDataManager.lua` (absent) | No session refresh mechanism |
| SR-007 | High | `TycoonManager.server.lua:574` / `MapBuilder.server.lua:299` | No MapBuilder readiness signal; `WaitForChild("MapReady")` absent |
| SR-008 | High | `TycoonManager.server.lua:557–590` | PlayerAdded handler continues with default data after a silent load failure |
| SR-009 | Medium | `TycoonManager.server.lua:595` | Pending vault cash cleared without crediting to `data.Cash` on disconnect |
| SR-010 | Medium | `ShopHandler.lua:50–100` | `ProcessReceipt` not idempotent; duplicate grant possible on Roblox retry |
| SR-011 | Low | `PlayerDataManager.lua:100–102` | Dead Heartbeat handler registered (empty no-op, ~60 calls/s) |
| SR-012 | Low | `LeaderboardServer.server.lua:20–29` | Leaderboard writes incorrect zeros for players with failed DataStore loads |

### Critical Findings Detail

**SR-001** — `PlayerDataManager.loadPlayer` has a two-branch `if/else` where both "DataStore
error" and "new player" land in the same `else` clause, writing `deepCopy(DEFAULT_DATA)` to
`loadedData[userId]`. After a DataStore error, the player gets default data loaded, then `savePlayer`
runs on disconnect (and in autosave), overwriting the real DataStore record.

**SR-002** — All writes use `SetAsync(userId, data)` with no atomic read-modify-write, no GUID
fencing token, and no `_session` metadata in the stored record. In any multi-server or
crash-and-rejoin scenario, a server holding a stale snapshot can overwrite the current authoritative
server's data silently.

**SR-003** — `savePlayer`'s only guard is `if not data then return end`. After SR-001 fires,
`data = deepCopy(DEFAULT_DATA)` (not nil), so the guard does not trigger. The autosave loop
(line 108), `PlayerRemoving` handler (line 116), and `BindToClose` (line 122) all call `savePlayer`
without a load-failure check, giving three additional paths to overwrite real data with defaults.

**SR-004** — `BindToClose` iterates players and calls `savePlayer` sequentially. Each `SetAsync`
yields on the network. Roblox allows ~30 s for `BindToClose` before killing the server process.
At one save per second, a server with more than ~25 players will have the last players' saves
silently truncated. No warning is issued.

### Architecture–Implementation Gap (abbreviated)

All session-ownership, lifecycle state-machine, and failure-safety structures from Revision 18
are absent from the current source. The complete gap table is in `source-review.md §Architecture–
Implementation Gap Table`.

---

## Summary of Changes from Revision 15

| Issue | Revision 15 problem | Revision 16 fix |
|---|---|---|
| §5.6 inline release wastes all retries on token mismatch | Loop continued on `ok=true, result=nil`; called `UpdateAsync` RELEASE_RETRIES times even when first `nil` result proved another server holds the session | Added `break` on `ok=true` with `result=nil` or token mismatch; aligns §5.6 with §8.2 `releaseSession` behavior |
| Non-yielding serialization boundary undocumented | The serialization invariant proof depended on implicit cooperative-scheduler knowledge | Explicit point 5 added to §5.1 invariant block; names non-yielding operations and states the scheduler guarantee |
| Cross-player PlayerRemoving cleanup ordering unanalyzed | Timeline O showed single-PlayerRemoving case only; cross-cleanup correctness not proven | Timeline O expanded to show T_B's PlayerRemoving firing before T_A's; correctness proven (benign, idempotent cleanup) |
| Ghost DataStore session risk undocumented | F-1 path (all LOAD_RETRIES `ok=false`) mentioned `playerState = "failed"` but did not document possible ghost-acquired DataStore session | Timeline O-B added; Risk 9 added to §15 |

---

## Candidate Review — commit b05aa20 (`feature/phase-1-data-foundation`) (2026-11-25)

> **Scope:** Independent static review of commit `b05aa20e3bdb82a4b842e4d1131cd11a16b37170`
> read exclusively via `git show b05aa20:<path>`. Working tree not modified. No runtime tests
> executed. Full report in `candidate-b05aa20-review.md`.

### Context

b05aa20 is a rewrite of `PlayerDataManager.lua` and targeted fixes to `TycoonManager.server.lua`
and `MapBuilder.server.lua`. It addresses seven of the twelve findings from the 22a5bb9 source
review. It is the Phase 1 implementation candidate on branch `feature/phase-1-data-foundation`.

### Defects Fixed in b05aa20

| Prior ID | Description | Fixed |
|---|---|---|
| SR-001 | Failed load → default data saved | ✅ Three-case distinction present |
| SR-003 | `savePlayer` guard does not block after error | ✅ `loadFailed[userId]` guard added |
| SR-004 | BindToClose sequential, no timeout | ✅ Concurrent saves, 25 s deadline |
| SR-007 | No MapBuilder readiness signal | ✅ `MapReady` BoolValue + `WaitForChild` |
| SR-008 | PlayerAdded continues after failed load | ✅ `if not data then return end` |
| SR-011 | Dead Heartbeat handler | ✅ Removed |
| SR-012 | Leaderboard zeros for failed-load players | ✅ `loadedData` not set on error |

### Open Findings in b05aa20

| ID | Severity | Description | Prior D-nn |
|---|---|---|---|
| B-C-01 | Critical | Two-DataStore architecture; non-atomic lock+data operations | D-1 |
| B-C-02 | Critical | Save callback ignores `_current`; unconditional write | D-2 |
| B-C-03 | Critical | Lock theft silently ignored; session continues after ownership loss | NEW |
| B-C-04 | Critical | No `_session` token in DataStore record; no per-session GUID | NEW |
| B-C-05 | Critical | No lifecycle state machine; no activePlayers/sessionTokens/inFlightSaves | D-6–D-24 |
| B-H-01 | High | No `disconnectPlayer`; no drain loop, state guards, or final-snapshot | D-8/D-13–D-19 |
| B-H-02 | High | BindToClose `savingCount` excludes pre-existing in-flight autosaves | D-7 |
| B-H-03 | High | Post-release write window; autosave fires after lock released | NEW |
| B-H-04 | High | Double-save race between PlayerRemoving and BindToClose; no `shuttingDown` guard | D-17/D-18 |
| B-H-05 | High | No load retries; single transient `GetAsync` error permanently kicks player | NEW |
| B-M-01 | Medium | Autosave writes live data reference, not snapshot | D-4 |
| B-M-02 | Medium | Pending vault cash lost on disconnect (unchanged) | SR-009 |
| B-M-03 | Medium | `ProcessReceipt` not idempotent (unchanged) | SR-010 |
| B-M-04 | Medium | Studio `JOB_ID` 1-second collision window | NEW |
| B-D-03 | Medium | Closure mutation + stale timestamp in `acquireLock` callback | D-3 |

### Verdict

b05aa20 is **not approved** against Revision 18. The two-DataStore architecture (D-1) makes
it impossible to implement token-verified saves (D-2), atomic lock+data operations, session-loss
detection (B-C-03), or the full lifecycle state machine (D-23, D-24, §6.3 Step 4). Five Critical
and five High findings remain open. A fresh implementation following the single-key architecture
is required.
