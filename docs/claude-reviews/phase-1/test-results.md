# Phase 1 Test Results — Cash Empire Tycoon (Revision 18)

**Date:** 2026-11-25
**Commit under review:** b05aa20 (`feature/phase-1-data-foundation`)
**Review revision:** 18
**Status:** Test plan revised — runtime tests not yet executed

> **Note:** All test results in this document are design-level analysis. No runtime tests have been executed. Test scenarios marked PASS/FAIL reflect whether the revised design is expected to handle them correctly, not observed runtime behaviour.

---

## Acceptance Criteria Verification

| Criterion | Expected result with revised design | Requires runtime verification |
|---|---|---|
| New player gets DEFAULT_DATA | Load path: no matching DataStore record → `rawData` empty → data = deepCopy(DEFAULT_DATA) | Yes |
| Existing player data loaded correctly | Returned record fields merged over DEFAULT_DATA; `_session` stripped | Yes |
| Load failure does not initialize default profile | `ok=false` or `result==nil` after all retries → `playerState="failed"`, kick; `loadedData` not populated | Yes |
| Session lock prevents duplicate writes | Save callback: `current._session.token ~= token` → return nil → no write | Yes |
| Stale lock (TTL expired) allows new server to acquire | Acquisition callback: `(now - sess.since) >= LOCK_TTL` → available for acquisition | Yes |
| `addCash`/`spendCash` blocked after session loss | `invalidated[userId]=true` → `getData` returns nil → operations return false/nil | Yes |
| Duplicate disconnect ownership rejected | `shuttingDown[userId]` guard: first caller owns lifecycle; second (observing) caller performs two-phase wait: (1) until `shuttingDown` clears, (2) until `inFlightSaves == 0` — `disconnectCount` decremented only after both phases (R26) | Yes |
| BindToClose completes within 25 s deadline | Each player gets a concurrent `task.spawn(disconnectPlayer)`; observers use two-phase wait; counter reflects actual save completion; 25 s outer deadline provides exit if saves never complete (logs warning, allows shutdown) | Yes |
| Player can rejoin same server after disconnect | `playerState[userId]` is cleared to nil after all async ops complete; `loadPlayer` accepts nil state (R24); stale refresh from old session cannot invalidate new session (R23); stale autosave from old session cannot invalidate new session via §6.3 dual identity check (R28/R29/R30) | Yes |
| Legacy records (no `_session`) load correctly | Acquisition callback: `current._session == nil` → treated as available; all existing fields preserved | Yes |
| `_session` never in `getData` return value | `loadedData[userId]` populated without `_session` at load time; `getData` returns that table | Yes |

---

## Scenario Tests

### Callback Retry After Ownership Change (NEW — Issue 1)

**Scenario CR-1: Save callback retried after session theft**

```
Setup:    Server A holds session, token T_A. Server B acquires session (token T_B in DataStore).
          Server A's UpdateAsync save yields during write; Roblox retries callback.
Step 1:   Callback call 1: current._session.token == T_A → match → returns newRecord
Step 2:   Write ack lost (partition). DataStore has T_A record from call 1.
Step 3:   Server B: loadPlayer → UpdateAsync → sees T_A, TTL not met → waits.
          (Assume T_A TTL expires; Server B acquires with T_B.)
Step 4:   Roblox retries Server A callback: current._session.token == T_B ≠ T_A → return nil
Step 5:   UpdateAsync returns nil (ok=true, result=nil).
Step 6:   Outer code: result == nil → confirmedSessionLoss = true (set outside callback) → break
Step 7:   playerState = "invalidated"; invalidated[userId] = true; player kicked.
Expected: Server A's stale data is NOT written. Server B's session intact. DESIGN: PASS
```

**Scenario CR-2: Acquisition callback retried after own write (idempotent)**

```
Setup:    Server A: loadPlayer, token T_A. First callback call writes T_A to DataStore. Ack lost.
Step 1:   Roblox retries acquisition callback.
Step 2:   current._session.token == T_A == token (ourRetry = true) → callback re-writes same record.
Step 3:   UpdateAsync returns record with T_A.
Step 4:   Verification: result._session.token == T_A == token → acquisition confirmed.
Expected: Idempotent retry succeeds. Data loaded normally. DESIGN: PASS
```

**Scenario CR-3: Acquisition callback retried — another server intervened between calls**

```
Setup:    Server A: loadPlayer, token T_A. Call 1: sess absent → callback writes T_A. Ack lost.
          Server B: loadPlayer, token T_B. UpdateAsync runs; sees T_A (live); T_A TTL not expired.
          Server B callback: sess.jobId ≠ JOB_ID_B → Server B aborts → Server B kicks its player.
Step 1:   Roblox retries Server A callback: current._session.token == T_A == token → ourRetry = true
Step 2:   re-writes same record; UpdateAsync returns T_A record.
Step 3:   Server A: verification passes; session acquired.
Expected: Server A retains session. Server B correctly aborted. DESIGN: PASS
```

---

### Duplicate Same-Server Load (NEW — Issue 2)

**Scenario DS-1: Two concurrent loadPlayer calls for the same player**

```
Setup:    Server: playerState[X] = nil.
Thread 1: loadPlayer(X) → token T_A generated → playerState[X] = "loading" → UpdateAsync yields
Thread 2: loadPlayer(X) → playerState[X] == "loading" → warn + return nil immediately
Step 1:   Thread 1 UpdateAsync completes; session acquired with T_A.
Step 2:   playerState[X] = "active"; sessionTokens[X] = T_A.
Step 3:   Thread 2 returns nil — no session acquired, no data loaded, no token stored.
Expected: Exactly one session acquired. Thread 2 is a safe no-op. DESIGN: PASS
```

**Scenario DS-2: Live same-server session with different token is blocked**

```
Setup:    DataStore has {_session: {jobId: JOB_ID, token: T_OLD, since: 10s ago}}.
          LOCK_TTL = 60s. New loadPlayer: token T_NEW generated.
Step 1:   Callback: sess.since = 10s ago; (now - sess.since) = 10 < 60 → session live.
Step 2:   sess.token == T_OLD ≠ T_NEW → live session, token mismatch → return nil.
Step 3:   UpdateAsync returns nil (or existing record with T_OLD).
          ok=true, (result==nil OR result._session.token==T_OLD≠T_NEW) → confirmed failure → kick.
Expected: Player kicked. DESIGN: PASS
Note:     This is the same-server guard from §5.1 (concurrent load) acting as defence-in-depth.
          Under normal operation the concurrent-load guard would prevent two loadPlayer calls
          from reaching the callback simultaneously. This covers Studio restarts within LOCK_TTL.
```

**Scenario DS-3: Expired same-server session (any jobId) is available for acquisition**

```
Setup:    DataStore has {_session: {jobId: JOB_ID, token: T_OLD, since: 100s ago}}.
          LOCK_TTL = 60s. New loadPlayer: token T_NEW.
Step 1:   Callback: (now - sess.since) = 100 >= 60 → session expired → available.
          (jobId check is NOT performed; TTL is the only gate.)
Step 2:   Fall through to write: newRecord._session = {T_NEW, now, released:false}.
Step 3:   UpdateAsync returns newRecord; result._session.token == T_NEW → acquisition confirmed.
Expected: Session acquired normally. DESIGN: PASS
Note:     Consistent with §5.3 Revision 4. The same-server guard in DS-2 applies only when
          TTL is live. An expired session is reclaimed regardless of jobId.
```

---

### Mutation After Ownership Loss (NEW — Issue 3)

**Scenario ML-1: `addCash` called after session theft detected during refresh**

```
Setup:    Server A holds session. 3 refresh failures; os.time()-lastRefresh[X] > LOCK_TTL.
Step 1:   refreshSession detects expiry; invalidated[X] = true; playerState[X] = "invalidated".
          player:Kick() called (kick delivery takes a few yields).
Step 2:   Income tick fires between invalidation and kick delivery:
          addCash(X, 100) → getData(X) → invalidated[X]==true → return nil
          addCash: data == nil → early return; no mutation. PASS
Step 3:   spendCash(X, 50) → getData(X) → nil → return false. PASS
Step 4:   Player is kicked. Income ticks stop.
Expected: No mutation to stale in-memory profile after ownership loss. DESIGN: PASS
```

**Scenario ML-2: `addCash` called after `loadPlayer` returned nil (failed load)**

```
Setup:    loadPlayer fails all retries; playerState[X]="failed"; invalidated[X]=true; loadedData[X]=nil.
          Game code calls addCash before kick is delivered.
Step 1:   addCash(X, 100) → getData(X) → invalidated[X]=true → return nil → addCash: no-op. PASS
Expected: No mutation. DESIGN: PASS
```

**Scenario ML-3: `getData` called in state "disconnecting" (blocked)**

The "releasing" state was removed in Revision 5; the lifecycle transition is "active" → "disconnecting". `getData` accepts "active" only.

```
Setup:    PlayerRemoving fires; disconnectPlayer sets state→"disconnecting".
          Some code calls getData (e.g., a final balance check or income tick).
Step 1:   getData: playerState[X] == "disconnecting" ≠ "active" → return nil.
Step 2:   addCash/spendCash → getData returns nil → no-op / return false. PASS
Expected: getData is blocked during disconnect lifecycle. Game logic cannot mutate data
          while disconnectPlayer owns the lifecycle.
Note:     disconnectSave reads loadedData directly (via the snapshot parameter from
          disconnectPlayer), not through getData. This block does not affect the save path.
DESIGN: PASS
```

---

### Save Snapshot Correctness (NEW — Revision 4, D-6)

**Scenario SS-1: disconnectPlayer clears loadedData while autosave callback is mid-retry (drain-timeout path)**

```
Setup:    Server A: autosave (savePlayer) starts for Player X.
          token=T_A, snapshot=deepCopy(loadedData[X]) captured before UpdateAsync.
          loadedData[X] = {Cash:500}.
Step 1:   savePlayer UpdateAsync yields (callback in progress).
Step 2:   PlayerRemoving fires. disconnectPlayer(X): shuttingDown[X]=true; drain wait.
          Drain deadline exceeded (autosave stalled). state→"abandoned".
          Cleanup: loadedData[X]=nil (cleared by disconnectPlayer, not releaseSession).
Step 3:   Roblox retries autosave callback (ack lost on first attempt).
          Callback reads: snapshot (local variable, deepCopy) → {Cash:500} ✓
                          token (local variable) → T_A ✓
          Neither reads loadedData[X] (which is now nil).
Step 4:   current._session.token == T_A → callback writes {Cash:500, _session:{T_A}}.
Step 5:   result._session.token == T_A → save confirmed ✅
Expected: Correct data written even after disconnectPlayer cleared loadedData. DESIGN: PASS

Broken (Revision 3) behaviour at Step 3:
          Callback reads: loadedData[X] → nil → deepCopy(nil) → error or empty record ← WRONG
```

**Scenario SS-2: Autosave drains first; disconnect save takes fresher snapshot (current design)**

```
Current design (Revision 5+): saves are serialized by disconnectPlayer.

Setup:    Autosave (time T0) captures snapshot_T0 = {Cash:100}.
          addCash(50) runs: loadedData[X].Cash = 150.
          PlayerRemoving fires.
Step 1:   disconnectPlayer: drain wait; inFlightSaves[X]==1 → loops.
Step 2:   Autosave UpdateAsync completes; inFlightSaves[X]=0.
          DataStore: {Cash:100, _session:{T_A}}.
Step 3:   Drain passes. snapshot_T1=deepCopy(loadedData[X])={Cash:150}.
          disconnectSave(X, player, T_A, snapshot_T1); UpdateAsync.
Step 4:   disconnectSave callback: T_A matches → writes {Cash:150, _session:{T_A}}.
          inFlightSaves[X]=0; return true.
Step 5:   releaseSession → released=true.
Expected: Final DataStore = {Cash:150} (fresh snapshot). No two saves in-flight. DESIGN: PASS
```

Historical (Revision 4 — D-12 defect, fixed in Revision 5):

```
Both PlayerRemoving save and autosave in-flight simultaneously:
Step 1:   releaseSession waits for inFlightSaves[X] == 2 → loops.
Step 2:   DataStore serializes: PlayerRemoving save (snapshot_T1={Cash:150}) commits first.
Step 3:   Autosave (snapshot_T0={Cash:100}) commits last → overwrites disconnect save.
          Final DataStore: {Cash:100} ← DATA STALE (worst ordering).
Note:     This is Risk 6 in §15 of architecture.md. The current design eliminates
          this risk by draining autosaves before the disconnect save starts.
```

### Refresh Non-Nil Wrong-Token Result (NEW — Revision 4, D-8)

**Scenario RV-1: refreshSession — UpdateAsync returns existing record with wrong token**

```
Setup:    Server A holds session, token T_A. Server B acquires session (T_B in DataStore).
          Server A refresh callback: current._session.token == T_B ≠ T_A → callback returns nil.
Step 1:   UpdateAsync returns (Behaviour B) current record {_session:{T_B, ...}}.
          ok=true, result != nil, result._session.token == T_B ≠ T_A.
Step 2:   Revision 3 code: only checked `if ok and result == nil` → did NOT reach ownership-loss path.
          Server A believed refresh succeeded ← WRONG (Revision 3 defect).
Step 3:   Revision 4 code: else branch catches `result._session.token ~= T_A` → ownership loss path.
          invalidated[X]=true; player kicked. ✅
Expected: Revision 4 correctly handles both Behaviour A (nil) and Behaviour B (wrong-token non-nil).
DESIGN: PASS (Revision 4)
```

**Scenario RV-2: refreshSession — UpdateAsync returns nil (Behaviour A)**

```
Step 1:   Server B acquires; Server A refresh callback returns nil.
          UpdateAsync returns nil.
Step 2:   ok=true, result==nil → else branch → ownership loss → invalidated; kick ✅
Expected: Same outcome regardless of nil vs non-nil behaviour. DESIGN: PASS
```

### In-Flight Save Wait (NEW — Revision 4, D-9)

**Scenario IW-1: Revision 4 drain-timeout proceeded with release — accurate risk description**

(This corrects the IW-1 scenario from Revision 4, which incorrectly claimed the late save would re-write `released=false`.)

```
Revision 4 actual behaviour when drain timeout is exceeded and release proceeds:
Step 1:   Autosave in-flight (inFlightSaves[X]=1). Drain deadline exceeded.
Step 2:   releaseSession proceeds: release UpdateAsync → {data_at_release, _session:{T_A, released:true}}.
Step 3:   Autosave eventually completes. Callback receives current = {data_at_release, _session:{T_A, released:true}}.
          current._session.token == T_A → match.
          newRecord = deepCopy(autosave_snapshot); newRecord._session = current._session.
          → newRecord._session.released = true  (copied from current, NOT overwritten to false)
          → writes {autosave_snapshot, _session:{T_A, released:true}}

Actual risks in Revision 4:
- released=true IS preserved: the late save does NOT re-open the session. ✓
- Stale snapshot: autosave_snapshot may be older than data_at_release, overwriting newer values.
- Delayed acquisition by other servers: while autosave is running, any server calling
  loadPlayer sees `current._session.token == T_A`, released=true (from step 2). It treats
  the session as released and acquires normally. But then autosave commits step 3, overwriting
  with autosave_snapshot. The other server's subsequent saves start from autosave_snapshot
  (the stale data). This is data loss, not a session-opening violation.

Revision 5 fix: When drain deadline exceeded, do NOT proceed with release (TTL path).
Autosave eventually commits its snapshot. No other server can acquire until TTL expires.
No stale snapshot race; no data written after release. DESIGN: PASS (Revision 5)
```

**Scenario IW-2: disconnectPlayer — drain deadline exceeded (TTL path)**

```
Setup:    Autosave in flight (inFlightSaves[X]=1). DataStore stalled.
Step 1:   disconnectPlayer: drain wait; DRAIN_DEADLINE (5s) exceeded; inFlightSaves[X] still 1.
Step 2:   state→"abandoned"; loadedData[X]=nil; lastRefresh[X]=nil; shuttingDown[X]=nil.
          activeLocks[X]=nil (already cleared in step 2 of disconnectPlayer lifecycle).
          sessionTokens[X]=T_A preserved (D-20 fix; cleared by §6.3 Step 4 after autosave completes).
          inFlightSaves[X] NOT cleared (autosave owns its slot).
Step 3:   disconnectPlayer returns. No disconnect save. No release UpdateAsync.
Step 4:   Autosave eventually completes: inFlightSaves[X] decremented → 0.
          Callback: T_A matches DataStore → data written ✅
Step 5:   No refresh fires (activeLocks cleared at step 1). After LOCK_TTL seconds
          from last refresh, session expires. Another server acquires normally.
Expected: Session expires by TTL. Autosave snapshot preserved. No cleanup race. DESIGN: PASS
```

**Scenario IW-3: disconnectPlayer — disconnectSave all retries exhausted (TTL path)**

`disconnectSave` handles its own retries internally. When all retries are exhausted, it sets `inFlightSaves[userId] = 0` (always decremented), sets state to "disconnecting" (unchanged — disconnectPlayer checks return value and transitions to "abandoned"), and returns `false`. There is no external wait loop.

```
Setup:    Drain passes (inFlightSaves[X]=0). disconnectPlayer calls disconnectSave.
          disconnectSave: inFlightSaves[X]=1; UpdateAsync stalls. All SAVE_RETRIES fail.
Step 1:   disconnectSave: all attempts return !ok (DataStore error).
Step 2:   disconnectSave: inFlightSaves[X]=0 (unconditional decrement). return false.
Step 3:   disconnectPlayer: saveOk==false; playerState[X] not "abandoned" → set "abandoned".
          loadedData[X]=nil; inFlightSaves[X]=nil (already 0 — cleanup); shuttingDown[X]=nil.
          No release UpdateAsync.
Step 4:   Session expires by TTL (LOCK_TTL seconds from last _session.since write in DataStore,
          see §7.5 for in-flight refresh note).
Expected: inFlightSaves is 0 when disconnectPlayer cleans up (no nil-decrement risk).
          inFlightSaves cleared safely since disconnectSave already decremented to 0.
DESIGN: PASS
```

### Single-Owner Disconnect and Save Serialization (NEW — Revision 5, D-12)

**Scenario SO-1: PlayerRemoving fires first; BindToClose observes ownership (updated — Revision 9, D-19)**

```
Setup:    Server shutdown: PlayerRemoving fires for Player X.
Step 1:   PlayerRemoving: disconnectPlayer(X) → shuttingDown[X]=true; full lifecycle starts.
Step 2:   BindToClose fires. Iterates Players; Player X is in list.
          disconnectPlayer(X) → shuttingDown[X]==true → two-phase wait begins.
          Phase-1: while shuttingDown[X] do task.wait(0.05) end → loops (does NOT decrement disconnectCount).
Step 3:   PlayerRemoving lifecycle: drain→save→release→cleanup completes; shuttingDown[X]=nil.
Step 4:   BindToClose observer: Phase-1 exits. Phase-2: inFlightSaves[X]==nil → exits immediately.
          disconnectPlayer returns → disconnectCount -= 1 ✅ (after all operations complete).
Expected: Exactly one save, one release. No competing saves. DESIGN: PASS
```

**Scenario SO-2: BindToClose fires first; PlayerRemoving observes ownership (updated — Revision 9, D-19)**

```
Setup:    BindToClose fires before PlayerRemoving has called disconnectPlayer.
Step 1:   BindToClose: task.spawn → disconnectPlayer(X) → shuttingDown[X]=true; full lifecycle.
Step 2:   PlayerRemoving fires.
          disconnectPlayer(X) → shuttingDown[X]==true → two-phase wait begins.
          Phase-1: loops on shuttingDown; Phase-2: loops on inFlightSaves.
Step 3:   BindToClose lifecycle: drain→save→release→cleanup completes; shuttingDown[X]=nil.
Step 4:   PlayerRemoving observer: both phases exit; disconnectPlayer returns. ✅
Expected: Exactly one save, one release. No competing saves. DESIGN: PASS
```

**Scenario SO-3: Cooperative-scheduler guarantee prevents shuttingDown race (updated — Revision 9, D-19)**

```
Setup:    Race: BindToClose task.spawn fires at the exact moment PlayerRemoving starts disconnectPlayer.
          Roblox cooperative scheduler: only one coroutine runs at a time between yields.
Step 1:   PlayerRemoving (runs first): disconnectPlayer(X) → sets shuttingDown[X]=true; yields at drain wait.
Step 2:   BindToClose spawn resumes: disconnectPlayer(X) → shuttingDown[X]==true → two-phase wait begins.
          (Cooperative scheduler means shuttingDown is set before any yield, so no actual race on the flag.)
Step 3:   PlayerRemoving lifecycle completes; BindToClose observer's two-phase wait exits. ✅
Expected: shuttingDown assignment is atomic at coroutine boundaries. No race. DESIGN: PASS
```

**Scenario SO-4: Serialised saves — autosave drains before disconnect save (Revision 5)**

```
Setup:    Autosave captures snapshot_T0={Cash:100}. addCash(50) runs: loadedData[X].Cash=150.
          Autosave UpdateAsync yields. PlayerRemoving fires.
Step 1:   disconnectPlayer(X): drain wait; inFlightSaves[X]==1 > 0 → loops.
Step 2:   Autosave UpdateAsync completes; inFlightSaves[X]=0.
          DataStore: {Cash:100, _session:{T_A}}.
Step 3:   Drain passes. disconnectPlayer takes snapshot_T1=deepCopy(loadedData[X])={Cash:150}.
Step 4:   disconnectSave(X, player, T_A, snapshot_T1); inFlightSaves[X]=1; UpdateAsync.
Step 5:   Disconnect save completes: result._session.token==T_A → ✅
          inFlightSaves[X]=0; return true. DataStore={Cash:150, _session:{T_A}}.
Step 6:   releaseSession → released=true. DataStore={Cash:150, _session:{T_A, released:true}} ✅
Expected: Final DataStore value is snapshot_T1={Cash:150}, the more recent snapshot.
          No two saves ever in-flight simultaneously. DESIGN: PASS

Contrast with Revision 4 (D-12):
Step 1:   PlayerRemoving savePlayer + BindToClose savePlayer both start; inFlightSaves[X]=2.
Step 3:   DataStore serializes: autosave (Cash:100) runs last → overwrites disconnect (Cash:150).
          Final DataStore: {Cash:100} ← DATA STALE (Revision 4 unfixed)
```

### Save/Release Concurrency (now handled by disconnectPlayer)

**Scenario SO-5: Autosave fires while in "disconnecting" state — rejected by savePlayer (NEW — Revision 6)**

```
Setup:    disconnectPlayer(X) has started; playerState[X]="disconnecting"; sessionTokens[X]=T_A (preserved — D-20 fix).
          A coroutine (autosave loop) calls savePlayer(X).
Step 1:   savePlayer: playerState[X] == "disconnecting" ≠ "active" → return false immediately.
          No DataStore call. No inFlightSaves increment. PASS
Step 2:   disconnectPlayer proceeds normally (drain already 0 or in progress; this call is a no-op).
Expected: Autosave in "disconnecting" state is a silent no-op. DESIGN: PASS
```

---

**Scenario IW-4: In-flight refresh at disconnect — TTL anchor analysis (NEW — Revision 6)**

```
Setup:    Server A: refreshSession task running (UpdateAsync in progress; token T_A captured).
          disconnectPlayer fires concurrently.
Step 1:   disconnectPlayer: activeLocks[X]=nil. (sessionTokens[X]=T_A preserved — D-20 fix.)
          Refresh loop will not start another refresh for X on next tick.
          But the currently-running refresh task continues with its captured token T_A.
Step 2:   In-flight refresh completes: current._session.token == T_A == captured token.
          Writes _session.since = T2 to DataStore.

Normal path:
Step 3:   disconnectPlayer: drain (inFlightSaves==0; refresh does not use inFlightSaves),
          snapshot taken, disconnectSave called.
Step 4:   disconnectSave commits: DataStore = {snapshot, _session:{T_A, since=T3}}.
          (Note: disconnect save writes new _session from current, updating since=T3.)
Step 5:   releaseSession → released=true in DataStore.
          In-flight refresh at T2 has no effect: released=true allows immediate acquisition.
DESIGN: PASS (normal path unaffected by in-flight refresh)

Abandoned path (if drain timeout):
Step 3:   disconnectPlayer: DRAIN_DEADLINE exceeded → state→"abandoned"; return.
Step 4:   DataStore has _session.since = T2 (from in-flight refresh at step 2).
          TTL countdown: another server can acquire at T2 + LOCK_TTL, NOT at T1 + LOCK_TTL.
          Worst case: T2 is LOCK_REFRESH (~20s) after T1 → another server waits up to
          LOCK_REFRESH + LOCK_TTL seconds from T1.
DESIGN: PASS with Risk 8 documented (TTL anchor is T2, not T1).
```

**Scenario IW-5: Refresh callback retry during disconnect — captured token prevents false ownership loss (NEW — Revision 7, D-15; updated — Revision 11)**

```
Setup:    Server A: refreshSession starts; local token = sessionTokens[X] = T_A captured.
          disconnectPlayer fires: activeLocks[X]=nil; state→"disconnecting".
          (sessionTokens[X]=T_A preserved — D-20 fix; not cleared in step 2.)
          Roblox retries refresh callback (network ack lost).
Step 1:   Refresh callback: current._session.token vs captured token T_A.
          captured T_A is a read-only local; it is unaffected by any change to sessionTokens[X].
          current._session.token == T_A → callback writes updated _session.since ✅
Step 2:   Refresh result handler: result._session.token == T_A → lastRefresh[X] updated.
          No ownership loss. No invalidation. No kick.
Step 3:   disconnectPlayer proceeds: drain (refresh does not use inFlightSaves).
          disconnectSave called; state still "disconnecting" ✅
Expected: Captured token prevents false ownership loss. disconnectSave unblocked. DESIGN: PASS

Broken (Revision 6) behaviour (historical):
          Revision 6: callback read live sessionTokens[X] instead of a captured local.
          disconnectPlayer (Revision 6) cleared sessionTokens[X]=nil in step 2.
          Callback: current._session.token ~= sessionTokens[X] (nil) → return nil.
          Result handler: result==nil → playerState[X]="invalidated".
          disconnectSave: playerState[X] ≠ "disconnecting" → return false. Final save skipped ← D-15
          Both root causes fixed: D-15 (captured token), D-20 (sessionTokens preserved).
```

**Scenario IW-6: Refresh completes while state is "disconnecting" — state guard prevents interference (NEW — Revision 7, D-15)**

```
Setup:    refreshSession is in-flight (UpdateAsync yielded). disconnectPlayer starts;
          state→"disconnecting". (sessionTokens[X]=T_A preserved — D-20 fix.)
          Refresh UpdateAsync eventually returns.
Case A:   result._session.token == T_A (refresh committed).
          Result handler: playerState[X] == "disconnecting" ≠ "active" → return false.
          No invalidation. No kick. ✅
Case B:   result._session.token ≠ T_A or result==nil (another server took over or nil).
          Result handler: playerState[X] == "disconnecting" ≠ "active" → return false.
          No invalidation overwrite. ✅ (disconnect lifecycle owns state)
Step next: disconnectSave proceeds; playerState[X] still "disconnecting" ✅
Expected: Refresh result cannot overwrite "disconnecting" state. disconnectSave unblocked. DESIGN: PASS
```

**Scenario IW-7: Refresh completes after releaseSession — state guard prevents interference (NEW — Revision 7, D-15)**

```
Setup:    refreshSession UpdateAsync is in-flight. disconnectPlayer completes:
          state→"released"; loadedData[X]=nil; sessionTokens[X]=nil.
          Delayed refresh result finally returns.
Step 1:   Refresh result handler: playerState[X] == "released" ≠ "active" → return false.
          No invalidation. No kick. ✅
Step 2:   If persistent-failure handler also fires (e.g., multiple errors after release):
          TTL check: playerState[X] ≠ "active" → return false. No kick. ✅
Expected: Post-release refresh completion is a silent no-op. DESIGN: PASS
```

### Rejoin Race Scenarios (NEW — Revision 8, D-16)

**Scenario RJ-1: Old T_A refresh completes with failure after T_B is active — dual check blocks invalidation**

```
Setup:    T_A disconnects; disconnectPlayer completes; playerState[X]=nil (cleanup).
          Player rejoins: loadPlayer → T_B active; playerState[X]="active"; sessionTokens[X]=T_B.
          Old T_A refreshSession UpdateAsync (captured T_A) finally returns nil.
Step 1:   §7.2 else branch: result==nil.
          First check: playerState[X]=="active" → passes.
          Second check: sessionTokens[X]==T_B ≠ T_A (captured) → FAILS → return false. ✅
Expected: T_B session unaffected. No invalidation. No kick. DESIGN: PASS

Broken (Revision 7) behaviour:
          Only first check ran: playerState=="active" → passed → playerState="invalidated"; T_B kicked ← D-16
```

**Scenario RJ-2: Old T_A refresh succeeds after T_B is active — identity check prevents lastRefresh update**

```
Setup:    T_A disconnects (DataStore still has T_A — T_B not yet written).
          Player rejoins: loadPlayer for T_B in progress (state="loading").
          T_A refresh UpdateAsync: current._session.token==T_A → callback matches → writes since=T2.
          result._session.token==T_A.
Step 1:   Success path dual check: playerState[X]=="loading" ≠ "active" → first check FAILS → return false. ✅
          lastRefresh[X] NOT updated.
Variant:  T_B fully active (state="active"; sessionTokens[X]=T_B) when T_A refresh returns.
          First check: playerState=="active" → passes.
          Second check: sessionTokens[X]==T_B ≠ T_A → FAILS → return false. ✅
          lastRefresh[X] NOT updated to stale T_A's time.
Expected: Stale successful refresh silently ignored; T_B's lastRefresh unaffected. DESIGN: PASS
```

**Scenario RJ-3: Persistent refresh failure from T_A after T_B is active — dual check prevents kick**

```
Setup:    T_A disconnects; T_B active (state="active"; sessionTokens[X]=T_B).
          T_A refresh has been failing; now os.time()-lastRefresh[X] > LOCK_TTL (§7.3 TTL path).
Step 1:   §7.3: first check: playerState[X]=="active" → passes.
          Second check: sessionTokens[X]==T_B ≠ T_A (captured by T_A refresh) → FAILS → return false. ✅
Expected: T_A's expired lock does not invalidate or kick T_B session. DESIGN: PASS
```

**Scenario BC-1: BindToClose with PlayerRemoving owning lifecycle; normal completion — two-phase wait (Revision 9)**

See Timeline C for detailed step-by-step. Summary:

```
PlayerRemoving owns lifecycle (drain+save+release).
BindToClose observer: Phase-1 wait on shuttingDown; Phase-2 wait on inFlightSaves.
Normal path: Phase-2 immediate (inFlightSaves nil after step-7 cleanup).
Observer returns → disconnectCount -= 1 ✅ (after all operations complete).
DESIGN: PASS
```

**Scenario BC-2: PlayerRemoving owns; drain times out; autosave in flight; BindToClose must not report false completion (NEW — Revision 9, D-17)**

See Timeline G for detailed step-by-step. Summary:

```
PlayerRemoving: drain timeout → shuttingDown[X]=nil; inFlightSaves[X]=1 still.
BindToClose observer: Phase-1 exits (shuttingDown nil). Phase-2: inFlightSaves=1 → loops.
disconnectCount NOT decremented until autosave completes (inFlightSaves→0). ✅

Broken (Revision 8): Phase-1 only → observer returned immediately after Phase-1 →
disconnectCount -= 1 while autosave still in flight ← D-17
DESIGN: PASS (Revision 9)
```

**Scenario BC-3: BindToClose owns; drain times out; PlayerRemoving observes; same two-phase wait (NEW — Revision 9, D-17)**

See Timeline H for detailed step-by-step. Summary:

```
BindToClose: drain timeout → shuttingDown[X]=nil; inFlightSaves[X]=1 still.
PlayerRemoving observer: same two-phase wait; Phase-2 loops until autosave completes. ✅
DESIGN: PASS
```

**Scenario BC-4: Autosave completes after drain timeout; playerState cleared; same-server rejoin enabled (NEW — Revision 9, D-17)**

See Timeline I for detailed step-by-step. Summary:

```
Drain timeout: playerState[X]="abandoned"; inFlightSaves[X]=1; shuttingDown[X]=nil.
Autosave eventually commits: inFlightSaves[X]→0; §6.3 clears playerState[X]=nil.
Player rejoins: loadPlayer → playerState[X]==nil → allowed; new session T_B starts. ✅
DESIGN: PASS
```

**Scenario BC-5: BindToClose 25-second deadline reached with saves still outstanding (NEW — Revision 9, D-17)**

See Timeline J for detailed step-by-step. Summary:

```
Two players; both stalled autosaves in drain-timeout path.
BindToClose observers in Phase-2 wait; autosaves never complete within 25s.
Outer loop: os.clock()-deadline >= 25s → exits. disconnectCount=2 > 0.
warn("[DataManager] BindToClose: 25s deadline reached with 2 player(s) with
      outstanding saves or disconnect in progress.")
BindToClose returns. Stalled saves abandoned when server shuts down.
Data loss documented as degraded-path outcome.
DESIGN: PASS (degraded path with correct logging)
```

**Scenario DT-1: T_A autosave succeeds after drain timeout; old session cleaned up; T_B rejoin succeeds (NEW — Revision 10, D-20)**

See Timeline I (updated) for detailed step-by-step. Summary:

```
Drain timeout: playerState[X]="abandoned"; inFlightSaves[X]=1; sessionTokens[X]=T_A (preserved).
Autosave completes; callback: current._session.token==T_A → data written.
§6.3 Step 1: inFlightSaves→0. Step 2: sessionTokens==T_A==capturedToken → passes.
Step 3: confirmedSessionLoss=false → skip. Step 4: abandoned AND counter==0
→ sessionTokens=nil; playerState=nil. ✅ T_B rejoin: loadPlayer → playerState==nil → allowed. ✅
DESIGN: PASS
```

**Scenario DT-2: T_A autosave detects token mismatch after drain timeout; T_B not invalidated or kicked (NEW — Revision 10, D-20)**

See Timeline K for detailed step-by-step. Summary:

```
Drain timeout: playerState[X]="abandoned"; sessionTokens[X]=T_A.
Autosave confirms session loss (DataStore has another token).
§6.3 Step 1: inFlightSaves→0. Step 2: sessionTokens==T_A==capturedToken → passes.
Step 3: confirmedSessionLoss=true; playerState=="abandoned" (NOT "active")
→ warn log; skip invalidation; skip kick. Step 4: abandoned AND counter==0
→ sessionTokens=nil; playerState=nil. ✅

Broken (Revision 9): confirmedSessionLoss fired → playerState="invalidated" →
drain-timeout cleanup skipped → playerState stayed "invalidated" forever → rejoin blocked. ← D-20
DESIGN: PASS (Revision 10)
```

**Scenario DT-3: T_A autosave exhausts DataStore retries after drain timeout; T_B not affected (NEW — Revision 10, D-20)**

```
Drain timeout: playerState[X]="abandoned"; inFlightSaves[X]=1; sessionTokens[X]=T_A.
Autosave: all SAVE_RETRIES fail (DataStore errors only). saveSucceeded=false; confirmedSessionLoss=false.
§6.3 Step 1: inFlightSaves→0. Step 2: sessionTokens==T_A → passes.
Step 3: confirmedSessionLoss=false → skip. Step 4: abandoned AND counter==0
→ sessionTokens=nil; playerState=nil. warn "all retries exhausted". ✅
T_B rejoin proceeds; session expires by TTL.
DESIGN: PASS
```

**Scenario DT-4: T_A completion races with T_B load; T_B cannot start until T_A safely relinquishes state (NEW — Revision 10, D-20; expanded — D-20 deep review)**

```
Structural proof (both paths):

Normal path:
  §10.1 drain waits until inFlightSaves[X]=0 — all T_A autosaves complete before proceeding.
  disconnectSave runs: inFlightSaves[X]=1→0 on completion (synchronous).
  Step 7 cleanup: playerState[X]=nil (enables T_B load); inFlightSaves[X]=nil.
  By the time playerState=nil, every T_A save has completed and decremented.
  T_B starts with inFlightSaves=nil. No T_A save is ever "very late" after a normal release.

Drain-timeout path:
  §5.1: loadPlayer rejects if playerState[X] ~= nil.
  playerState[X]="abandoned" (non-nil) until §6.3 Step 4 clears it.
  §6.3 Step 4 fires only when inFlightSaves[X]==0 — AFTER Step 1 decremented the last counter slot.
  Step 4 sets playerState[X]=nil in the same call that decremented the last counter.
  T_B can only load AFTER that final save completed and decremented.
  No other T_A save is in flight (Step 4 requires counter==0 to fire).

Invariant: "T_B never starts while T_A's inFlightSaves slot is live."
In both paths this is structurally guaranteed — not merely prevented, but impossible.

Safety implication: If this invariant were violated (scheduler anomaly, future code change),
T_A's Step 1 decrement would reduce T_B's counter, potentially allowing Phase-2 to exit
before T_B's save completes. Step 2 identity check blocks further T_A state modifications,
but cannot undo the decrement. The structural guarantee must hold.

DESIGN: PASS (structural impossibility proven for both normal and drain-timeout paths)
```

**Scenario DT-5: Stale T_A save completion after T_B is fully active; Step-2 identity check blocks T_A (NEW — Revision 10, D-20)**

See Timeline L for detailed step-by-step. Summary:

```
T_B active: playerState[X]="active"; sessionTokens[X]=T_B.
T_A's very-late save fires (structural impossibility per DT-4 — documented as defence-in-depth only).
§6.3 Step 1: inFlightSaves[X] decremented.
§6.3 Step 2: sessionTokens[X]==T_B ≠ capturedToken(T_A) → stale completion → return false. ✅
T_B state untouched; no invalidation, no kick.
DESIGN: PASS (defence-in-depth; §5.1+two-phase-wait prevent this in practice)
```

**Scenario DT-6: §6.3 Step 4 → Phase-2 signal chain; BindToClose observer exits after save completes (REVISED — D-20 deep review, M-3)**

```
Preconditions:
  T_A autosave in flight: inFlightSaves[X]=1; playerState[X]="abandoned"; sessionTokens[X]=T_A.
  disconnectPlayer owner has exited (shuttingDown[X]=nil).
  BindToClose observer in Phase-2: while (inFlightSaves[X] or 0) > 0 do task.wait(0.05) end.

Signal chain when T_A autosave completes:
  §6.3 Step 1: inFlightSaves[X] = math.max(0, 1 - 1) = 0.
  §6.3 Step 2: sessionTokens[X]==T_A==capturedToken → identity check passes.
  §6.3 Step 3: confirmedSessionLoss=false → skip.
  §6.3 Step 4: playerState[X]=="abandoned" AND inFlightSaves[X]==0
               → sessionTokens[X]=nil; inFlightSaves[X]=nil; playerState[X]=nil.

Phase-2 observer next iteration:
  (inFlightSaves[X] or 0) = (nil or 0) = 0 → 0 > 0 is false → Phase-2 loop exits.
  disconnectPlayer observer returns → disconnectCount -= 1 ✅

Ordering guarantee:
  §6.3 Step 4 fires before Phase-2 exits. Rejoin eligibility (playerState=nil) and
  BindToClose count decrement are both correct.

DESIGN: PASS (concrete signal chain: §6.3 Step 1 → Step 4 → Phase-2 exit → counter decrement)
```

**Scenario DT-7: §6.3 Step 4 counter guard — only last save triggers cleanup (NEW — D-20 deep review)**

```
Precondition (theoretical — single autosave loop serialises saves, but validates protocol):
  Two saves in flight: inFlightSaves[X]=2; playerState[X]="abandoned"; sessionTokens[X]=T_A.
  Both saves captured capturedToken=T_A.

Save #1 completes first:
  Step 1: inFlightSaves[X] = 2 - 1 = 1.
  Step 2: sessionTokens[X]==T_A → passes.
  Step 3: confirmedSessionLoss=false → skip.
  Step 4: inFlightSaves[X]==1 ≠ 0 → condition false → Step 4 NOT triggered.
  Step 5: returns saveSucceeded. playerState unchanged ("abandoned").

Save #2 completes last:
  Step 1: inFlightSaves[X] = 1 - 1 = 0.
  Step 2: sessionTokens[X]==T_A → passes.
  Step 3: skip.
  Step 4: inFlightSaves[X]==0 AND playerState=="abandoned"
          → sessionTokens[X]=nil; inFlightSaves[X]=nil; playerState[X]=nil. ✅

Result: Cleanup fires exactly once; only after all saves complete. No premature state clearing.
Note:   The current design has at most one autosave in flight per player (autosave loop is
        sequential; disconnectSave runs after drain). This test validates the protocol's
        correctness under multiple concurrent saves for future multi-call scenarios.
DESIGN: PASS (protocol handles N in-flight saves; only the last triggers drain-timeout cleanup)
```

**Scenario DT-8: §6.3 Step 4 idempotency — second execution blocked by Step 2 (NEW — D-20 deep review)**

```
Setup: Two save coroutines both in drain-timeout path; playerState[X]="abandoned"; inFlightSaves[X]=2.

Coroutine A fires first:
  Step 1: inFlightSaves[X] = 2 - 1 = 1.
  Step 4: inFlightSaves==1 ≠ 0 → not triggered. Returns.

Coroutine B fires second (last save):
  Step 1: inFlightSaves[X] = 1 - 1 = 0.
  Step 2: sessionTokens[X]==T_A → passes.
  Step 4: abandoned AND counter==0 → sessionTokens[X]=nil; inFlightSaves[X]=nil; playerState[X]=nil.

Hypothetical third execution (e.g., stale callback, scheduler anomaly) after Step 4 cleared state:
  Step 2: sessionTokens[X]==nil ≠ capturedToken(T_A) → stale → return false immediately.
  Step 4 not reached; state unchanged (already nil or T_B's).

Result: Step 4 is idempotent — a second execution is blocked by Step 2 before it can clear T_B's state.
DESIGN: PASS (Step 2 identity check protects Step 4 idempotency)
```

**Scenario DT-9: Risk 8 — in-flight refresh extends TTL after disconnect; local state unaffected (NEW — D-20 deep review, L-1)**

```
Preconditions:
  T_A active; refresh task starts: local capturedToken=T_A; UpdateAsync yields inside callback.
  disconnectPlayer fires: activeLocks[X]=nil; drain timeout; playerState[X]="abandoned".
  sessionTokens[X]=T_A preserved (D-20 fix).

Refresh callback completes while UpdateAsync is still in flight:
  callback: current._session.token==T_A==capturedToken → match.
  callback writes: newRecord._session.since = os.time() → DataStore updated. ← Risk 8

§7.2 result handler fires:
  First check: playerState[X]=="abandoned" ≠ "active" → return false. ✅
  Local state: playerState, lastRefresh, invalidated — all untouched. ✅

DataStore state:
  _session.since = now (time of refresh write, NOT time of disconnect start).
  TTL countdown: another server must wait LOCK_TTL (60s) from this refresh write.
  Worst case: refresh completed immediately after disconnect → up to ~20s extra TTL delay.

D-20 interaction: D-20 preserves sessionTokens in memory but does not change the refresh
  callback's captured token or its DataStore write behaviour. Risk 8 is unaffected by D-20.

Result: Local state correctly protected. DataStore TTL extended (accepted risk — see §15 Risk 8).
DESIGN: PASS (local state) / ACCEPTED RISK (DataStore TTL delay, unmitigated by D-20)
```

---

**Scenario SR-1: Autosave in-flight when PlayerRemoving fires (updated for Revision 6)**

```
Setup:    Autosave in flight (inFlightSaves[X]=1; snapshot_T0 captured). PlayerRemoving fires.
Step 1:   disconnectPlayer(X): shuttingDown[X]=true; activeLocks[X]=nil; drain wait.
          (sessionTokens[X] NOT cleared in step 2 — D-20 fix.)
Step 2:   Autosave completes; inFlightSaves[X]=0 → drain passes.
Step 3:   snapshot_T1=deepCopy(loadedData[X]) taken (most recent data after drain).
          disconnectSave(X, player, T_A, snapshot_T1); inFlightSaves[X]=1; UpdateAsync.
Step 4:   Disconnect save completes: result._session.token==T_A → ✅; inFlightSaves[X]=0; return true.
Step 5:   releaseSession → released=true ✅.
Expected: One save at a time. Final state = snapshot_T1 ≥ snapshot_T0. DESIGN: PASS
```

**Scenario SR-2: Autosave attempt while in "disconnecting" state**

```
Setup:    disconnectPlayer in progress; state[X]="disconnecting"; sessionTokens[X]=T_A (preserved — D-20 fix).
          An autosave coroutine calls savePlayer(X).
Step 1:   savePlayer: playerState[X] == "disconnecting" ≠ "active" → return false immediately. PASS
          (token capture not reached; state check is sufficient.)
Expected: Autosave rejected before any DataStore call. DESIGN: PASS
Note:     The state guard alone blocks savePlayer in "disconnecting" state. sessionTokens preservation
          (D-20 fix) is not needed to block autosaves; it serves the §6.3 Step 2 identity check
          in the drain-timeout path.
```

**Scenario SR-3: Both PlayerRemoving and BindToClose call disconnectPlayer**

```
Setup:    Server shutdown: PlayerRemoving and BindToClose both fire for Player X.
Step 1:   Thread A (PlayerRemoving): disconnectPlayer(X) → shuttingDown[X]=true; full lifecycle.
Step 2:   Thread B (BindToClose): disconnectPlayer(X) → shuttingDown[X]==true → two-phase wait begins.
          Phase-1: loops on shuttingDown. Phase-2: loops on inFlightSaves.
Step 3:   Thread A lifecycle: drain→disconnectSave→releaseSession→cleanup → shuttingDown[X]=nil.
Step 4:   Thread B observer: both phases exit → disconnectPlayer returns → disconnectCount -= 1 ✅
Expected: Exactly one save, one release. No competing saves or releases. DESIGN: PASS
Note:     See SO-1/SO-2/BC-1 for detailed timelines. "return immediately" (Revision 8) replaced by
          two-phase wait (Revision 9, D-17/D-19).
```

**Scenario SR-4: Release UpdateAsync fails all retries**

```
Setup:    PlayerRemoving fires; disconnectSave succeeds; releaseSession starts;
          all 3 release UpdateAsync attempts fail (DataStore errors only).
Step 1:   released = false after loop.
Step 2:   warn("Release failed for userId=X. Lock will expire after ~60s.").
Step 3:   playerState[X] = "abandoned" (all retries exhausted → TTL path).
Step 4:   activeLocks[X] was cleared by disconnectPlayer — refresh loop no longer refreshes X.
Step 5:   DataStore: X's session TTL counts down from last successful _session.since write.
Step 6:   After LOCK_TTL=60s from that write, session expires → available for acquisition on rejoin.
Expected: Session expires via TTL. No permanent lock. DESIGN: PASS (with up to 60s delay before rejoin)
```

**Scenario SR-5: `savePlayer` called after state is "released"**

```
Setup:    PlayerRemoving has completed; state = "released"; loadedData[X] = nil.
          BindToClose fires and tries savePlayer(X).
Step 1:   savePlayer: playerState[X] == "released" → not "active" → return false. PASS
Expected: No DataStore call. DESIGN: PASS
```

---

### Concurrency Scenarios (from previous revision, updated)

**Scenario C-1: Normal acquire → save → release**

```
Expected: acquisition confirmed by token match; autosave confirmed by token match;
          disconnectPlayer: drain→disconnectSave→releaseSession → released=true.
State transitions: nil→loading→active→disconnecting→released. DESIGN: PASS
```

**Scenario C-2: Two servers attempt simultaneous acquisition**

```
Server A: token T_A. Server B: token T_B.
DataStore serializes. Server A wins: writes T_A. Server B callback: T_A ≠ T_B, TTL live → return nil.
Server B: result==nil → kick. Server A: result._session.token==T_A → acquired.
DESIGN: PASS
```

**Scenario C-3: Server B acquires after Server A disconnects (TTL expiry)**

```
Server A disconnects without releasing. After 60s, T_A's `since` is > LOCK_TTL.
Server B: acquisition callback: (now - sess.since) >= LOCK_TTL → available → writes T_B.
Server B: result._session.token == T_B → acquired.
DESIGN: PASS
```

**Scenario C-4: Server A refresh races with Server B acquisition**

```
Server A: refreshSession UpdateAsync yields. Server B: loadPlayer UpdateAsync yields.
Case 1: Server A refresh wins. Server B sees T_A with fresh `since` → TTL live → Server B aborts.
Case 2: Server B acquires first (T_B in DataStore). Server A refresh callback: captured T_A ≠ T_B → nil.
        Server A: state=="active" → invalidated[X]=true → Server A kicks its player.
DESIGN: PASS (both orderings handled)
```

---

### Refresh Failure Scenarios

**Scenario R-1: Single transient refresh failure**

```
Refresh attempt fails (DataStore error). os.time()-lastRefresh[X] = 15s < LOCK_TTL(60s).
→ log warning; no invalidation. Next scheduled refresh in 20s will retry.
DESIGN: PASS
```

**Scenario R-2: Three consecutive refresh failures — TTL not yet expired**

```
3 refresh errors over 60s. lastRefresh[X] updated from last SUCCESS (prior cycle).
If (now - lastRefresh[X]) < LOCK_TTL → warn but no invalidation yet.
If (now - lastRefresh[X]) >= LOCK_TTL → invalidated; kick.
DESIGN: PASS
```

**Scenario R-3: Refresh detects stolen session (token mismatch)**

```
Callback: captured token T_A; current._session.token == T_B ≠ T_A → return nil.
Outer: result == nil; playerState[X]=="active" → state guard passes →
       invalidated[X]=true; playerState="invalidated"; player kicked.
DESIGN: PASS
```

---

### Duplicate Save Scenarios

**Scenario D-1: Autosave then PlayerRemoving (serialized by disconnectPlayer)**

```
Autosave runs while state=="active"; token T_A captured; UpdateAsync completes.
PlayerRemoving fires: disconnectPlayer starts; state→"disconnecting".
drain wait: inFlightSaves[X]==0 (autosave already done) → pass immediately.
snapshot taken; disconnectSave called with T_A.
One save at a time — no two saves in-flight simultaneously. DESIGN: PASS
```
Note: The old model (two saves both in-flight, serialized by DataStore) was fixed in Revision 5
(D-12). The current design serializes saves: autosave first, disconnect save only after drain.

**Scenario D-2: Autosave after session invalidated**

```
Session loss detected; invalidated[X]=true; state="invalidated".
Autosave: savePlayer → state check: "invalidated" ≠ "active" → return false. PASS
```

---

### Shutdown Scenarios

**Scenario S-1: Normal shutdown (PlayerRemoving completes before BindToClose)**

```
PlayerRemoving: disconnectPlayer(X) → shuttingDown[X]=true; drain→disconnectSave→releaseSession.
               state→"released"; loadedData[X]=nil; shuttingDown[X]=nil.
BindToClose: disconnectPlayer(X) → shuttingDown[X]==true → two-phase wait; both phases exit
             immediately (normal path). disconnectCount -= 1 ✅ (after all operations confirmed done).
DESIGN: PASS

Historical (pre-Revision 5): PlayerRemoving called savePlayer+releaseSession directly;
BindToClose called savePlayer independently. Replaced by disconnectPlayer in Revision 5.
```

**Scenario S-2: Rapid shutdown (BindToClose fires before PlayerRemoving completes)**

```
Both fire: disconnectPlayer with shuttingDown guard ensures single-owner lifecycle.
See SO-1 (PlayerRemoving first) and SO-2 (BindToClose first) for the two orderings.
The old model (BindToClose calls savePlayer, PlayerRemoving calls releaseSession independently)
is replaced by disconnectPlayer in Revision 5. No competing saves or releases are possible.
DESIGN: PASS (via disconnectPlayer)
```

---

## Manual Test Plan (Pre-Implementation Checklist)

The following tests must be executed in Roblox Studio after implementation. None have been run against the current codebase.

| # | Test | Setup | Expected | Fail indicator |
|---|---|---|---|---|
| T-01 | New player load | Player with no prior data joins | DEFAULT_DATA returned; `_session` not in getData result | Error or nil from loadPlayer |
| T-02 | Returning player load | Player with saved data joins | Saved values loaded; new default fields added | Missing fields or wrong values |
| T-03 | DataStore unavailable on load | Disable Studio network | Player kicked; loadedData not populated | Player initialized with defaults |
| T-04 | Concurrent sessions (two Studio instances) | Two servers, same userId | Second server kicked on acquisition attempt | Both servers show player active |
| T-05 | TTL expiry allows rejoin | Kill first server without release; wait 60s | Second server acquires session normally | Second server kicked ("active on another server") |
| T-06 | Save preserves correct data | addCash(100); savePlayer; reload | Cash == 100 after reload | Cash == 0 or wrong value |
| T-07 | Save blocked after session loss | Simulate stolen session; trigger autosave | savePlayer returns false; player kicked | Save succeeds after session loss |
| T-08 | addCash blocked after session loss | Simulate stolen session; call addCash | addCash is a no-op; Cash unchanged | Cash increases after session loss |
| T-09 | spendCash blocked after session loss | Simulate stolen session; call spendCash | spendCash returns false | spendCash returns true |
| T-10 | Duplicate loadPlayer call | Call loadPlayer twice quickly (same player) | Second call returns nil with warning | Second call acquires session / overwrites first |
| T-11 | Release on PlayerRemoving | Player leaves normally | Session marked released=true in DataStore | Session not released (requires Studio DataStore viewer) |
| T-12 | Release idempotency | PlayerRemoving + BindToClose both fire | Exactly one release write; no duplicate token mismatch error | Error from second release or corrupted state |
| T-13 | BindToClose 25s deadline | 2+ players; slow DataStore | All saves attempted; server shuts down within 25s | Server hangs indefinitely |
| T-14 | Legacy data backward compat | Existing player record (no `_session` field) | Record loaded; all fields preserved; `_session` added | Data loss or load failure |
| T-15 | `_session` isolation | Inspect getData return value | No `_session` key in returned table | `_session` present in getData result |
| T-16 | Callback retry idempotency | Inject artificial Roblox retry (Studio debug) | Acquisition succeeds if token matches; aborts if token differs | Incorrect session state after retry |
| T-17 | Refresh detects stolen session | While player is active, manually write another token to DataStore | Player kicked on next refresh cycle | Player continues playing with stale session |
| T-18 | TTL-expired same-server session | Studio: same JobId; write old session with `since` > 60s ago | New load acquires session | Kicked as "active on another server" |

---

## Tests Added for Revision 10 (Architecture Issue D-20)

| Test | Issue covered | Scenario reference |
|---|---|---|
| T_A autosave succeeds after drain timeout; session cleaned up; T_B rejoin succeeds | D-20 — §6.3 Step 4 drain-timeout cleanup | DT-1 (new), Timeline I (updated) |
| T_A autosave confirms session loss (token mismatch) after drain timeout; no invalidation; no kick; rejoin enabled | D-20 — §6.3 Step 3 state-conditional; Step 4 cleanup | DT-2 (new), Timeline K |
| T_A autosave exhausts retries after drain timeout; confirmedSessionLoss=false; cleanup clears state | D-20 | DT-3 (new) |
| §5.1 ordering invariant proves T_B cannot start while T_A's inFlightSaves slot is live | D-20 — counter ownership proof | DT-4 (new) |
| Stale T_A save completion after T_B active; Step-2 identity check blocks T_A (defence-in-depth) | D-20 — §6.3 Step 2 dual identity check | DT-5 (new), Timeline L |
| BindToClose §6.3 Step 4 → Phase-2 signal chain; concrete step-by-step (revised from references-only) | D-20 deep review (M-3) | DT-6 (revised) |
| §6.3 Step 4 counter guard — only last save triggers cleanup; Step 4 not triggered prematurely | D-20 deep review | DT-7 (new) |
| §6.3 Step 4 idempotency — second execution blocked by Step 2 identity check | D-20 deep review | DT-8 (new) |
| Risk 8 concrete scenario — in-flight refresh extends TTL; local state protected; D-20 no-interaction confirmed | D-20 deep review (L-1) | DT-9 (new) |
| DT-4 expanded with both-path structural impossibility proof | D-20 deep review (M-1) | DT-4 (expanded) |
| Timeline L note corrected to state structural impossibility | D-20 deep review (M-1) | Timeline L (updated) |
| §6.3 Step 4 adds inFlightSaves[userId]=nil for consistency with step-7 cleanup | D-20 deep review (M-2) | §6.3 Step 4 (updated) |
| SR-1 updated: sessionTokens NOT cleared in disconnectPlayer step 2 (D-20 fix) | D-20 | SR-1 (updated) |
| All timelines (A/B/C/D/E/F/G/H/I) updated: sessionTokens cleared in step 7 / §6.3, not step 2 | D-20 | Timelines A–L (updated) |

## Tests Added for Revision 9 (Architecture Issues D-17, D-18, D-19)

| Test | Issue covered | Scenario reference |
|---|---|---|
| PlayerRemoving owns; BindToClose observes; two-phase wait; normal completion | D-19 — SO-1 "return immediately" corrected | BC-1, SO-1 (updated) |
| PlayerRemoving owns; drain times out; autosave in flight; BindToClose Phase-2 blocks until save completes | D-17 — premature disconnectCount decrement in drain-timeout path | BC-2 (new), Timeline G |
| BindToClose owns; drain times out; PlayerRemoving observes; same two-phase wait | D-17 | BC-3 (new), Timeline H |
| Autosave completes after drain timeout; §6.3 clears playerState=nil; same-server rejoin enabled | D-17 | BC-4 (new), Timeline I |
| BindToClose 25s deadline reached with saves outstanding; warn logged; degraded-path documented | D-17 | BC-5 (new), Timeline J |
| Old refresh completes after T_B active; dual identity check blocks T_B state modification | D-18 — refresh task exempted from drain (dual check safety) | RJ-1/RJ-2/RJ-3 (preserved from R8) |
| Explicit categorization: saves tracked (must drain); refresh tasks not tracked (safe to outlive) | D-18 | §10.1 D-18 async operations table |
| SO-1/SO-2/SO-3/SR-3/S-1 updated: "return immediately" → two-phase wait | D-19 — contradictory shutdown documentation | SO-1, SO-2, SO-3, SR-3, S-1 (updated) |

## Tests Added for Revision 8 (Architecture Issues D-16)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Old T_A refresh failure after T_B active — dual check blocks invalidation/kick | D-16 — stale refresh invalidates new session | RJ-1 |
| Old T_A refresh success after T_B active — identity check blocks lastRefresh update | D-16 | RJ-2 |
| Persistent T_A refresh failure after T_B active — dual TTL-expiry check blocks kick | D-16 | RJ-3 |
| BindToClose observe-and-wait: second disconnectPlayer caller waits for owner before returning | D-16 — premature disconnectCount decrement | BC-1 |
| Timeline C/D updated: observing caller waits on shuttingDown before returning | D-16 | Timeline C, D (updated) |
| Rejoin acceptance criterion added: playerState cleared to nil enables same-server rejoin | D-16 — cleanup contradiction | Acceptance criteria (updated) |

## Tests Added for Revision 7 (Architecture Issue D-15)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Refresh callback retry after sessionTokens cleared — captured token prevents false ownership loss | D-15 — live sessionTokens read in callback | IW-5 |
| Refresh completion during "disconnecting" state — state guard prevents invalidation | D-15 — invalidated overwrites disconnect state | IW-6 |
| Refresh completion after releaseSession (state "released") — state guard no-op | D-15 | IW-7 |
| R-3 updated: callback uses captured T_A, not live sessionTokens | D-15 | R-3 (updated) |
| SS-1 updated: loadedData cleared by disconnectPlayer, not releaseSession | D-15 / correctness | SS-1 (updated) |
| SS-2 updated: current serialized design replaces Revision 4 dual-save | D-15 / D-12 historical | SS-2 (updated) |
| S-1 updated: disconnectPlayer replaces direct savePlayer+releaseSession | D-15 / Revision 5 | S-1 (updated) |
| D-1 updated: single serialized save path, no dual-save model | D-15 / D-12 historical | D-1 (updated) |

## Tests Added for Revision 6 (Architecture Issues D-14, Risk 8)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Autosave rejected in "disconnecting" state by savePlayer state guard | D-14 — savePlayer rejects disconnect save | SO-5 |
| disconnectSave called with explicit token+snapshot after drain | D-14 | SO-4 (updated), SR-1 (updated) |
| In-flight refresh can extend TTL anchor in abandoned path | Risk 8 — in-flight refresh TTL extension | IW-4 |
| getData blocked in "disconnecting" state (not "releasing") | D-14 / "releasing" state removed | ML-3 (updated) |
| SR-4: release failure transitions to "abandoned" (not "released") | D-14 / state machine consistency | SR-4 (updated) |
| IW-3 (save failure): disconnectSave decrements inFlightSaves before returning | D-14 / no nil-decrement risk | IW-3 (updated) |

## Tests Added for Revision 5 (Architecture Issues D-10 through D-13)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Drain timeout: release NOT issued; session expires by TTL | D-10 — release after drain timeout | IW-2 |
| Save deadline exceeded: state→abandoned; inFlightSaves not cleared (drain path) | D-11 — cleanup race | IW-2 |
| Save deadline exceeded: state→abandoned; inFlightSaves deliberately cleared (save-stuck path) | D-11 | IW-3 |
| PlayerRemoving fires first; BindToClose observes shuttingDown | D-12 — single-owner disconnect | SO-1 |
| BindToClose fires first; PlayerRemoving observes shuttingDown | D-12 | SO-2 |
| Cooperative-scheduler guarantee prevents shuttingDown race | D-12 | SO-3 |
| Serialised saves — autosave drains before disconnect save; disconnect snapshot is freshest | D-12, overlapping saves | SO-4 |
| SR-1 updated: single save in flight; disconnect snapshot ≥ autosave snapshot | D-12 | SR-1 (Revision 5) |
| IW-1 corrected: late save preserves released=true; actual risk is stale snapshot | D-13 — IW-1 inaccuracy | IW-1 (corrected) |

## Tests Added for Revision 4 (Architecture Issues D-6 through D-9)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Save callback retried after loadedData cleared by disconnectPlayer (drain-timeout path) | D-6 — save snapshot | SS-1 (updated) |
| Two overlapping saves with different snapshots — ordering and staleness | D-6 | SS-2 |
| refreshSession — non-nil wrong-token result treated as ownership loss | D-8 — refresh verification | RV-1 |
| refreshSession — nil result treated as ownership loss | D-8 | RV-2 |
| releaseSession would have committed before in-flight save (Revision 3 defect) | D-9 — in-flight save wait | IW-1 |
| inFlightSaves deadline exceeded — degraded path | D-9 | IW-2 |
| Live same-server different-token blocked by TTL rule | D-7 — acquisition contradiction | DS-2 (revised) |
| Expired same-server session acquirable by TTL rule | D-7 | DS-3 (revised) |

## Tests Added for the Four Issues (Architecture Revision 3)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Callback retried after ownership change | Issue 1 — no closure mutation | CR-1 |
| Acquisition callback retried — idempotent | Issue 1 | CR-2 |
| Acquisition callback retried — another server intervened | Issue 1 | CR-3 |
| Duplicate same-server loadPlayer call | Issue 2 — same-server idempotency | DS-1 |
| Same-server different-token (live TTL) | Issue 2 | DS-2 |
| Same-server different-token (expired TTL) | Issue 2 | DS-3 |
| addCash blocked after refresh detects session loss | Issue 3 — mutation after ownership loss | ML-1 |
| addCash blocked after failed load | Issue 3 | ML-2 |
| getData blocked in "disconnecting" state (historical: "releasing" state; renamed in Revision 5) | Issue 3 | ML-3 (updated) |
| In-flight save + concurrent release | Issue 4 — save/release coordination | SR-1 |
| New save attempt after sessionTokens cleared | Issue 4 | SR-2 |
| Duplicate releaseSession from PlayerRemoving + BindToClose | Issue 4 | SR-3 |
| Release UpdateAsync fails all retries — TTL safety net | Issue 4 | SR-4 |
| savePlayer called after "released" state | Issue 4 | SR-5 |
| T-10 (manual) | Issue 2 | DS-1 |
| T-16 (manual) | Issue 1 | CR-1, CR-2 |
| T-17 (manual) | Issue 3 | ML-1 |
| T-18 (manual) | Issue 2 | DS-3 |

## Tests Added for Revision 14 (D-21, D-22, D-23 and Platform Semantics)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Failed load followed by same-server rejoin: `playerState` cleared by terminal cleanup; rejoin succeeds | D-21 — `"failed"` state persists forever | FR-1 (new), Timeline O |
| Invalidated session, `inFlightSaves==0` at PlayerRemoving: immediate full cleanup; same-server rejoin enabled | D-21 — `"invalidated"` state immediate path | FR-2 (new), Timeline N |
| Invalidated session, `inFlightSaves>0` at PlayerRemoving: `→ "abandoned"` deferred path; §6.3 Step 4 fires; same-server rejoin enabled | D-21 — `"invalidated"` state deferred path | FR-3 (new), Timeline N-B |
| Player leaves during loadPlayer yield; presence check prevents ghost "active" session; inline release issued; playerState cleared | D-22 — ghost session on player-left-during-load | PL-1 (new), Timeline M |
| Player leaves during load and rejoins before old load completes; §5.1 blocks T_B; caller kicks with retry message; T_A releases; next join succeeds | D-22 — leave-and-rejoin during load | PL-2 (new), Timeline M-B |
| Old load completion after newer session started: T_A's presence check correctly identifies T_A's player object (not T_B); releases correctly | D-22 — `player.Parent` specificity | PL-3 (new) |
| Old autosave completion after `"invalidated" → "abandoned"` terminal cleanup: §6.3 Step 2 identity check blocks T_A from modifying any state | D-21 deferred path + D-20 §6.3 defence-in-depth | PL-4 (new), Timeline N-B |
| `§6.5` comment no longer implies `sessionTokens` was cleared before disconnect save | D-23 — stale comment corrected | Comment audit |
| Risk 1 (`UpdateAsync` nil) confirmed by official docs: write cancelled, value unchanged | Platform semantics — no longer unresolved | §15 Risk 1 (resolved) |
| Risk 3 (`GenerateGUID` HTTP) confirmed non-issue: local operation, no Network capability | Platform semantics — downgraded | §15 Risk 3 (non-issue) |
| BindToClose 30s limit confirmed; 25s internal deadline correct with 5s buffer | Platform semantics — documented | §10.3 (updated) |

### Scenario FR-1: Failed load followed by same-server rejoin (D-21)

```
Setup:    DataStore unavailable; loadPlayer exhausts all LOAD_RETRIES.
Step 1:   playerState[X]="failed"; invalidated[X]=true; player kicked.
          (sessionTokens, loadedData, activeLocks, inFlightSaves: all nil)
Step 2:   PlayerRemoving fires. disconnectPlayer(X): playerState=="failed" → D-21 cleanup.
          playerState[X]=nil; invalidated[X]=nil. Return.
Step 3:   DataStore recovers. Player rejoins same server.
Step 4:   loadPlayer(X): playerState[X]==nil → allowed. ✅
Expected: playerState cleared by disconnectPlayer terminal cleanup;
         same-server rejoin enabled. DESIGN: PASS
```

### Scenario FR-2: Invalidated session, `inFlightSaves==0` at PlayerRemoving (D-21 immediate path)

```
Setup:    Session stolen while player active; one autosave detected the loss.
Step 1:   §6.3 Step 3: playerState="invalidated"; player kicked. inFlightSaves[X]=0.
Step 2:   PlayerRemoving fires. disconnectPlayer(X): playerState=="invalidated".
          inFlightSaves==0 → immediate full cleanup.
          All tables → nil. Return.
Step 3:   Player rejoins same server. loadPlayer(X): playerState==nil → allowed. ✅
Expected: Immediate terminal cleanup; same-server rejoin enabled. DESIGN: PASS
```

### Scenario FR-3: Invalidated session, `inFlightSaves>0` at PlayerRemoving (D-21 deferred path)

```
Setup:    Two autosaves in flight; autosave 1 detects session loss (inFlightSaves still 1 after Step 1).
Step 1:   §6.3 Step 3: playerState="invalidated"; player kicked.
Step 2:   PlayerRemoving fires. disconnectPlayer(X): playerState=="invalidated".
          inFlightSaves[X]==1 > 0 → partial cleanup:
          loadedData, invalidated, activeLocks, lastRefresh → nil.
          playerState[X]="abandoned".
Step 3:   Autosave 2 completes. §6.3 Step 4: playerState=="abandoned" AND inFlightSaves==0
          → sessionTokens=nil; inFlightSaves=nil; playerState=nil. ✅
Step 4:   Player rejoins same server. loadPlayer(X): playerState==nil → allowed. ✅
Expected: Deferred cleanup via §6.3 Step 4; same-server rejoin enabled after last save. DESIGN: PASS
```

### Scenario PL-1: Player leaves during `loadPlayer` yield; no ghost session (D-22)

```
Setup:    Player connects; PlayerRemoving fires before UpdateAsync returns.
Step 1:   loadPlayer: playerState="loading". UpdateAsync yields.
Step 2:   PlayerRemoving: disconnectPlayer → "loading" ≠ "failed" ≠ "invalidated" ≠ "active" → returns.
Step 3:   UpdateAsync returns: acquisition confirmed.
          §5.6 presence check: player.Parent==nil → player has left.
Step 4:   Inline release: writes _session.released=true to DataStore. playerState=nil.
          Returns nil to PlayerAdded handler.
Expected: No ghost "active" session. Session released promptly. playerState cleared. DESIGN: PASS
Fail indicator: Session remains live in DataStore without released=true; playerState stays "loading".
```

### Scenario PL-2: Player leaves during load and rejoins same server before old load completes (D-22)

```
Setup:    T_A's UpdateAsync in progress; T_A leaves; T_B (same userId) joins same server.
Step 1:   loadPlayer(T_A): playerState="loading". UpdateAsync yields.
Step 2:   PlayerRemoving for T_A. disconnectPlayer: "loading" → returns.
Step 3:   PlayerAdded for T_B. loadPlayer(T_B): playerState=="loading" ≠ nil → §5.1 rejects. Returns nil.
          Caller responsibility: T_B present but loadPlayer returned nil →
          kick T_B with "Data still loading from previous session. Please wait and rejoin."
Step 4:   T_A's UpdateAsync returns. §5.6 presence check: T_A's player.Parent==nil → releases session.
          playerState=nil.
Step 5:   T_B joins any server on next connection. loadPlayer: playerState==nil → allowed. ✅
Expected: T_B blocked during T_A's load; kicked with guidance; T_A releases; next join succeeds. DESIGN: PASS
Caller responsibility: PlayerAdded handler must check if player present when loadPlayer returns nil
                      and kick with retry message.
Fail indicator: T_A activates session for absent player (ghost session) OR T_B gets stuck with no data
               and no guidance to rejoin.
```

### Scenario PL-3: Old load completion after `player.Parent` already nil; `player.Parent` is object-specific (D-22)

```
Setup:    T_A left and T_B joined. T_A's UpdateAsync returns after T_B is present.
          T_A's loadPlayer holds the original T_A player object.
Step 1:   T_A's UpdateAsync returns: acquisition confirmed.
Step 2:   §5.6 presence check: T_A.player.Parent==nil (T_A's player object is removed).
          T_B is a different player object; its presence does not affect T_A's check.
Step 3:   Inline release issued for T_A's token. playerState=nil. Returns nil.
          (T_B is blocked anyway by playerState≠nil during this window.)
Expected: T_A's presence check correctly identifies T_A's player object departure.
         T_B's presence does not falsely satisfy T_A's check. DESIGN: PASS
```

### Scenario PL-4: Old autosave completion after `"invalidated" → "abandoned"` cleanup; identity check blocks (D-21 + D-20 defence)

```
Setup:    Session invalidated (stolen); inFlightSaves[X]=2 at PlayerRemoving.
          disconnectPlayer terminal cleanup: playerState="abandoned".
Step 1:   Autosave 2 §6.3 Step 1: inFlightSaves[X] → 1.
          Step 2: sessionTokens[X]==T_A==capturedToken → identity passes.
          Step 3: confirmedSessionLoss=true; playerState=="abandoned" (NOT "active") →
          skip invalidation; log warning.
          Step 4: inFlightSaves==1 ≠ 0 → skip. (Not the last save.)
Step 2:   Later autosave 3 (if any), or autosave 2 is the last:
          Step 4: playerState=="abandoned" AND inFlightSaves==0 → full deferred cleanup. ✅
Expected: Stale saves after terminal cleanup do not invalidate or kick any player.
         Deferred cleanup fires when last save completes. DESIGN: PASS
```

### Manual Test Plan additions (Revision 14)

| # | Test | Setup | Expected | Fail indicator |
|---|---|---|---|---|
| T-19 | Failed load followed by same-server rejoin | Disable DataStore; exhaust load retries; re-enable; player rejoins same Studio session | playerState cleared after kick; rejoin loads data normally | Rejoin returns nil with "already loading/loaded" warning; stuck until server restart |
| T-20 | Invalidated session followed by same-server rejoin | Inject foreign token to DataStore while player active; trigger autosave; deliver kick; player rejoins | playerState cleared (immediate if 0 saves in flight; deferred if >0); rejoin succeeds | playerState stays "invalidated" or "abandoned"; rejoin blocked |
| T-21 | Player leaves during `loadPlayer` yield | Studio: add artificial delay in `loadPlayer` before UpdateAsync; disconnect player during delay | Presence check detects departure; inline release written; playerState cleared; no "active" session | playerState="active" for absent player; ghost session in DataStore |
| T-22 | Player leaves during load and rejoins before old load completes | Studio: same as T-21; reconnect before old load returns | T_B kicked with retry message; T_A releases; next T_B join succeeds | T_B gets stuck (no data, no kick); OR T_A activates for wrong player |
| T-23 | Old load release when DataStore unavailable | Same as T-21 but DataStore down during inline release | Release fails all retries; session expires by TTL (60s); playerState still cleared to nil | playerState stays "loading"; same-server rejoin blocked |
| T-24 | Old autosave completion after terminal cleanup transition to "abandoned" | Same as FR-3 (two in-flight saves at invalidation); drive autosave 2 to complete after disconnect | §6.3 Step 4 fires; all tables cleared; no invalidation or kick from stale save; rejoin enabled | Stale autosave triggers kick or invalidation of a new session |

---

## Tests Added for Revision 15 (D-22 Option A redesign and D-21 safety proofs)

| Test | Issue covered | Scenario reference |
|---|---|---|
| Same-server rejoin while original load is yielding: T_B waits in §5.1; T_A releases; T_B loads without disconnecting | D-22 Option A (Revision 15) | SS-1 (new), Timeline M-B (updated) |
| T_A's load completes before T_B joins: §5.6 presence check clears state; T_B sees nil immediately | D-22 baseline path unchanged | SS-2 (new), Timeline M |
| T_A's load fails during T_B's wait: T_B kicked with retry message; can rejoin after D-21 cleanup | D-22 Option A limitation — load failure during wait | SS-3 (new), Timeline SS-3 |
| T_B leaves during §5.1 wait period: pre-load presence check catches departure; no state left behind | D-22 pre-load presence check | SS-4 (new), Timeline SS-4 |
| T_B leaves during acquisition after wait exits: §5.6 post-acquisition check catches departure | D-22 two-check coverage | SS-5 (new), Timeline SS-5 |
| Old operation (T_A) completes after newer session (T_B) is active: §6.3 Step 2 identity check blocks T_A; T_B unaffected | D-20 defence-in-depth, D-21 Proof 3 | SS-6 (new), Timeline L |
| Invalidated session cleanup with inFlightSaves==0: immediate cleanup; Step 4 cannot fire against T_B | D-21 Proof 2 | SS-7 (new), Timeline N |
| Invalidated session cleanup with inFlightSaves>0: deferred cleanup; Step 4 guard ("abandoned") prevents firing against T_B | D-21 Proof 2 | SS-8 (new), Timeline N-B, Timeline Q |

> **Note:** All Revision 15 tests are design scenarios. No runtime tests have been executed. Test scenarios marked PASS reflect whether the revised design is expected to handle them correctly, not observed runtime behaviour.

### Scenario SS-1: Same-server rejoin while original load is yielding; T_B waits (D-22 Option A)

```
Setup:    T_A starts loadPlayer. UpdateAsync yields. T_A disconnects. T_B (same userId)
          joins same server before T_A's UpdateAsync returns.
Step 1:   loadPlayer(T_A): playerState[X]="loading". UpdateAsync yields.
Step 2:   PlayerRemoving for T_A. disconnectPlayer: "loading" → returns immediately.
Step 3:   PlayerAdded for T_B. loadPlayer(T_B): playerState[X]=="loading".
          Option A: wait loop starts. T_B does NOT set playerState. Loops on task.wait(0.1).
Step 4:   T_A's UpdateAsync returns. §5.6 presence check: T_A's player.Parent==nil.
          Inline release: _session.released=true. playerState[X]=nil. Returns nil.
Step 5:   T_B's wait loop exits: playerState[X]==nil.
          Pre-load presence check: T_B's player.Parent==nil? NO. Proceed.
          T_B sets playerState[X]="loading". Token T_B generated. UpdateAsync yields.
Step 6:   T_B's UpdateAsync returns. T_A's session released=true → T_B acquires.
          §5.6 presence check: T_B still present. Session activated: playerState[X]="active". ✅
Expected: T_B waits without disconnecting; loads on same server; no kick; no ghost session. DESIGN: PASS
Fail indicator: T_B kicked; OR playerState left "loading" or "active" for absent T_A;
               OR T_B starts load before T_A releases (would acquire against T_A's live DataStore lock).
```

### Scenario SS-2: T_A load completes (releases) before T_B joins — no wait needed

```
Setup:    T_A starts loadPlayer. T_A disconnects during acquisition. T_A's load completes
          and clears state. T_B joins AFTER state is nil.
Step 1:   loadPlayer(T_A): playerState[X]="loading". UpdateAsync yields.
Step 2:   PlayerRemoving for T_A. disconnectPlayer: "loading" → returns.
Step 3:   T_A's UpdateAsync returns. §5.6 presence check: T_A gone. Inline release. playerState[X]=nil.
Step 4:   PlayerAdded for T_B. loadPlayer(T_B): playerState[X]==nil → §5.1 guard passes.
          Normal load. No wait. ✅
Expected: T_B does not enter wait loop; loads immediately after T_A's presence check clears state. DESIGN: PASS
Fail indicator: T_B blocked when it should see nil and load normally.
```

### Scenario SS-3: T_A's load fails during T_B's wait — T_B kicked; retries after D-21 cleanup

```
Setup:    T_A starts loadPlayer. UpdateAsync fails (DataStore unavailable). T_B joins while
          T_A's retries are running.
Step 1:   loadPlayer(T_A): playerState[X]="loading". UpdateAsync fails (all LOAD_RETRIES).
Step 2:   PlayerAdded for T_B. loadPlayer(T_B): playerState[X]=="loading". Option A wait starts.
Step 3:   T_A's last retry fails. §5.5: playerState[X]="failed". T_A kicked.
Step 4:   T_B's wait loop: playerState[X]=="failed" (not "loading") → loop exits.
          playerState[X] != nil ("failed") → T_B kicked with "data still loading" message. No state left.
Step 5:   PlayerRemoving for T_A. D-21 cleanup: playerState[X]=nil; invalidated[X]=nil.
Step 6:   PlayerRemoving for T_B. No cleanup (T_B never set state). No-op.
Step 7:   T_B retries join → playerState[X]==nil → load starts normally.
Expected: T_B kicked once when T_A fails; can retry after D-21 cleanup. DESIGN: PASS
Limitation: T_B must reconnect once. Acceptable (DataStore failure is a degraded path; informing T_B is correct).
Fail indicator: T_B blocked indefinitely; OR T_B loads with stale/nil data while DataStore is down.
```

### Scenario SS-4: T_B leaves during §5.1 wait period — pre-load presence check catches it

```
Setup:    T_A's UpdateAsync in progress. T_B joins, enters Option A wait. T_B disconnects
          during the wait.
Step 1:   loadPlayer(T_B): playerState=="loading". Option A wait loop starts. T_B sets NO state.
Step 2:   T_B disconnects. PlayerRemoving for T_B. disconnectPlayer: "loading" → returns. No cleanup.
Step 3:   T_A's load completes. Presence check clears playerState[X]=nil.
Step 4:   T_B's wait loop exits: playerState==nil.
          Pre-load presence check: T_B's player.Parent==nil → YES. return nil. No state set. ✅
Expected: T_B leaves during wait; pre-load check catches it; no state corruption; no ghost session. DESIGN: PASS
Fail indicator: playerState="loading" set for absent T_B; ghost "loading" state blocks future loads.
```

### Scenario SS-5: T_B leaves during acquisition after wait exits — §5.6 post-acquisition check

```
Setup:    T_A releases. T_B exits wait. Pre-load check passes. T_B starts acquisition.
          T_B disconnects during T_B's UpdateAsync.
Step 1:   T_B's wait exits. Pre-load check passes. playerState[X]="loading". T_B's UpdateAsync yields.
Step 2:   T_B disconnects. PlayerRemoving for T_B. disconnectPlayer: "loading" → returns.
Step 3:   T_B's UpdateAsync returns. §5.6 presence check: T_B's player.Parent==nil.
          Inline release: T_B's token written as released=true. playerState[X]=nil.
Expected: §5.6 presence check covers the acquisition yielding window. No ghost session. DESIGN: PASS
Fail indicator: T_B's session activated for absent player; ghost "active" state.
```

### Scenario SS-6: Old operation (T_A) completes after T_B is active — §6.3 Step 2 identity check

```
Setup:    T_A's session disconnected normally. T_B is now "active". A very late T_A autosave
          or save-completion event fires.
          (Note: Structurally impossible per Timeline L invariant — provided as defence-in-depth.)
Step 1:   T_A's save completion fires. §6.3 Step 1: inFlightSaves[X] decremented.
Step 2:   §6.3 Step 2: sessionTokens[X]==T_B ≠ capturedToken(T_A) → stale completion. return false. ✅
          T_B's playerState, inFlightSaves, invalidated, sessionTokens untouched.
Expected: T_A's stale completion cannot modify T_B session state. DESIGN: PASS
Caveat: Step 1 decrement cannot be undone if it fires against T_B's counter. The structural invariant
        (Timeline L note) must hold. If violated, Phase-2 could exit before T_B's save completes.
```

### Scenario SS-7: Invalidated session, inFlightSaves==0 at PlayerRemoving — Step 4 cannot fire against T_B (D-21 Proof 2)

```
Setup:    Session invalidated; inFlightSaves[X]=0 at PlayerRemoving. Immediate full cleanup.
Step 1:   playerState[X]="invalidated". PlayerRemoving fires. D-21 immediate cleanup:
          all tables → nil. playerState[X]=nil.
Step 2:   T_B joins same server. playerState==nil → §5.1 allows. T_B loads normally.
          T_B sets playerState[X]="active".
Step 3:   No §6.3 Step 4 event is pending (no in-flight saves existed at cleanup time).
          No deferred cleanup can fire against T_B.
Expected: Immediate cleanup; T_B loads; no deferred cleanup event exists for T_B. DESIGN: PASS
Identity check: §5.1 blocks T_B while playerState is non-nil. §6.3 Step 4 guard ("abandoned") cannot
                match T_B's "active" state. No identity check needed.
```

### Scenario SS-8: Invalidated session, inFlightSaves>0 at PlayerRemoving — Step 4 guard prevents firing against T_B

```
Setup:    Session invalidated; inFlightSaves[X]=1 at PlayerRemoving. Deferred cleanup.
Step 1:   D-21 partial cleanup: playerState[X]="abandoned". §5.1 blocks T_B.
Step 2:   In-flight save completes. §6.3 Step 4: playerState=="abandoned" AND inFlightSaves==0
          → sessionTokens=nil; playerState=nil. T_B now allowed.
Step 3:   T_B joins. playerState==nil → §5.1 allows. T_B loads. playerState[X]="active".
Step 4:   No further Step 4 event: Step 4's condition is "playerState=='abandoned'".
          T_B's state is "active". The condition cannot match. ✅
Expected: Deferred cleanup fires once for T_A's abandoned session; T_B state ("active") never matches
         the Step 4 guard; no Step 4 event fires against T_B. DESIGN: PASS
```

### Manual Test Plan additions (Revision 15)

| # | Test | Setup | Expected | Fail indicator |
|---|---|---|---|---|
| T-25 | Same-server rejoin during active load — Option A wait succeeds | Studio: add delay in loadPlayer; T_A loads and disconnects mid-load; T_B joins same server before load returns | T_B waits in §5.1; T_A releases; T_B loads without being kicked | T_B kicked; OR playerState left in non-nil state blocking T_B; OR T_B gets ghost session |
| T-26 | Same-server rejoin during active load — T_B leaves during wait | Same as T-25 but T_B also disconnects while waiting | Pre-load presence check returns nil; no state left; subsequent T_C join unblocked | playerState="loading" ghost for absent T_B; subsequent loads rejected |
| T-27 | Same-server rejoin during active load — T_A's load fails | Same as T-25 but DataStore returns session held by another server | T_B kicked with retry message after T_A sets "failed"; T_B retries on same server after D-21 cleanup | T_B stuck in wait loop indefinitely; OR T_B loads with inconsistent data |
| T-28 | LOAD_WAIT_TIMEOUT fires: prior load takes >30s | Studio: stall DataStore responses; T_B joins during stall | T_B kicked with timeout message after 30s; no state set for T_B | T_B waits forever; server memory leak from accumulated waiting coroutines |
| T-29 | Stale refresh completes after "invalidated" terminal cleanup | Trigger session invalidation; ensure refresh was in-flight; let refresh complete after D-21 cleanup | §7.2 first identity check fails (playerState != "active"); no state modification; no kick for new session | Stale refresh invalidates or kicks a new session started after cleanup |

---

## Revision 16 Regression Tests — Adversarial Review Findings (R16-F1 through R16-F4)

> All tests below are design-level scenarios. No runtime tests have been executed. Expected results reflect the Revision 16 architecture.

### R16-T1: Inline release — token mismatch detected on first attempt (R16-F1 fix validation)

| Field | Detail |
|---|---|
| ID | R16-T1 |
| Finding | R16-F1: §5.6 inline release early-exit on `ok=true, result=nil` |
| Precondition | T_A acquires DataStore session. T_A's presence check fails (player left). Another server S_B acquires T_A's session between T_A's acquisition and T_A's inline release (edge case: T_A's session was near-TTL when acquired). |
| Setup | Simulate: T_A's inline release callback reads `current._session.token == S_B` (not T_A). Callback returns nil. `ok=true, result=nil`. |
| Expected result | Loop breaks on first attempt (Revision 16 fix). No second `UpdateAsync` call. `playerState[userId] = nil`. Warn logged. T_B starts acquisition. T_B sees S_B's live session → T_B kicked ("active on another server"). **Loop breaks early: DESIGN PASS. T_B not incorrectly activated: DESIGN PASS.** |
| Failure modes to watch | Loop does NOT break on `ok=true, result=nil`; all RELEASE_RETRIES wasted; T_B waits unnecessarily while `playerState` remains "loading". |
| Classification | Efficiency fix — not a correctness regression test. Confirm loop exits on first attempt via logging. Requires runtime verification. |

### R16-T2: Inline release — all retries return `ok=false` (DataStore errors)

| Field | Detail |
|---|---|
| ID | R16-T2 |
| Finding | R16-F1: §5.6 inline release failure path; R16-F2: ghost session interaction |
| Precondition | T_A acquires DataStore session. T_A's presence check fails. All RELEASE_RETRIES return `ok=false`. |
| Setup | Simulate persistent DataStore errors during inline release (Studio: mock DataStore to throw on all calls). |
| Expected result | Loop exhausts all RELEASE_RETRIES (no early break — `ok=false` path, not `ok=true, result=nil`). `playerState[userId] = nil`. T_B starts acquisition. T_B's callback sees T_A's live session (TTL not expired) → returns nil → T_B kicked. **T_B not activated: DESIGN PASS.** After LOCK_TTL (60 s): session expires; next load succeeds normally. |
| Failure modes to watch | T_B incorrectly activates before LOCK_TTL expires. `playerState` NOT cleared after all retries (should always be cleared). |
| Classification | Requires runtime verification for exact timing and DataStore retry behavior. Ghost-session risk (§15 Risk 9) is separately confirmed by T-30 below. |

### R16-T3: Serialization invariant — two waiters, first wakes after T_A's nil-clear (R16-F4 validation)

| Field | Detail |
|---|---|
| ID | R16-T3 |
| Finding | R16-F4: non-yielding serialization boundary |
| Precondition | T_A is loading. T_B and T_C are both in §5.1 wait loop. T_A's load completes (presence check passes, session activated). T_B wakes first. |
| Setup | Studio: use task.spawn to create concurrent T_B and T_C load attempts while T_A's UpdateAsync is in progress. |
| Expected result | T_A sets `playerState = "active"`. T_B's wait loop sees `playerState == "active"` (non-"loading") → exits. T_B checks `playerState ~= nil` → "active" is non-nil → T_B kicked. T_C's wait loop also exits on "active" → T_C kicked. Neither T_B nor T_C sets `playerState` or starts DataStore acquisition. **Exactly one load in progress at all times: DESIGN PASS.** |
| Failure modes to watch | Two waiters both pass the guard simultaneously (both see nil on exit); both set `playerState = "loading"`; two concurrent DataStore acquisitions. |
| Classification | Requires runtime verification. The cooperative scheduler guarantee prevents this by design, but multi-coroutine scheduling order should be confirmed in Studio. |

### R16-T4: Serialization invariant — timeout fires at the same instant T_A clears state (R16-F4, timeout correctness)

| Field | Detail |
|---|---|
| ID | R16-T4 |
| Finding | R16-F4: timeout correctness under cooperative scheduling |
| Precondition | T_B's LOAD_WAIT_TIMEOUT is about to expire. T_A clears `playerState = nil` within the same scheduler turn. |
| Setup | Studio: instrument T_B's wait loop to log each iteration and log T_A's `playerState` assignment. Arrange T_B's last `task.wait(0.1)` to resume in the same frame as T_A's nil assignment. |
| Expected result | Either: (a) T_A sets nil BEFORE T_B's loop check → T_B sees nil → not kicked → T_B loads normally; OR (b) T_B's loop check runs BEFORE T_A's nil → T_B sees "loading" (timeout expired) → T_B kicked. In both cases, exactly one outcome. No scenario where T_B is simultaneously kicked AND T_A's load is complete (causing an unnecessary kick after the fact). **One deterministic outcome per scheduler order: DESIGN PASS.** |
| Failure modes to watch | T_B proceeds past guard AND starts acquisition while T_A's state is still "loading" (scheduler anomaly). |
| Classification | Requires runtime verification. The cooperative scheduler guarantee is proven by design; this test confirms the guarantee holds in Roblox's runtime. |

### T-30: Ghost DataStore session after F-1 path (all acquisition retries `ok=false`) (R16-F2)

| Field | Detail |
|---|---|
| ID | T-30 |
| Finding | R16-F2: ghost DataStore session risk (§15 Risk 9) |
| Precondition | T_A's load fails with all LOAD_RETRIES returning `ok=false`. DataStore had a transient error on each attempt. |
| Setup | Studio: mock DataStore to: (1) first call — callback runs and writes T_A's session token (simulating a committed write), then `pcall` returns `ok=false`; (2) subsequent calls — callback does not run; `pcall` returns `ok=false`. Check DataStore state manually after the calls. |
| Expected result | `playerState[userId] = "failed"`. `sessionTokens[userId] = nil`. D-21 cleanup clears state. Next load on same server starts, but T_B's acquisition callback sees T_A's ghost session (live for LOCK_TTL) → T_B kicked. After LOCK_TTL: T_B loads successfully. **In-memory state correctly cleared: DESIGN PASS. Ghost session expires by TTL: DESIGN PASS (after runtime confirmation of Roblox at-least-once DataStore behavior).** |
| Failure modes to watch | Ghost session blocks rejoin indefinitely (TTL not enforced). D-21 cleanup fails to clear `playerState`. |
| Classification | Requires runtime verification. Ghost-session risk is INFERRED; the TTL safety net is PROVEN. This test confirms whether Roblox at-least-once semantics produce a ghost in practice. |

### T-31: Cross-player PlayerRemoving cleanup ordering — T_B's cleanup fires before T_A's (R16-F3)

| Field | Detail |
|---|---|
| ID | T-31 |
| Finding | R16-F3: cross-player PlayerRemoving cleanup ordering |
| Precondition | T_A's load fails (all retries `ok=false`). T_B was in §5.1 wait loop, saw "failed", was kicked. T_B's `PlayerRemoving` fires before T_A's. |
| Setup | Studio: instrument `disconnectPlayer` to log which userId's PlayerRemoving is being processed and in what order. Confirm T_B's cleanup fires first. |
| Expected result | T_B's `PlayerRemoving`: `disconnectPlayer(userId)` → `playerState == "failed"` → D-21 cleanup → `playerState = nil`. T_A's `PlayerRemoving`: `disconnectPlayer(userId)` → `playerState == nil` → guard (`playerState ~= "active"`) → returns immediately. Final state: `playerState = nil`. **Benign cross-cleanup ordering: DESIGN PASS.** |
| Failure modes to watch | T_A's PlayerRemoving sees nil and incorrectly attempts a save or release. T_B's cleanup clears T_A's state prematurely, causing data loss if T_A had any pending state (not applicable here — session was never activated). |
| Classification | Requires runtime verification. Correctness is PROVEN BY CONTROL FLOW; this test confirms firing order in Roblox's runtime. |

---

## Revision 17 Regression Tests — R17-F5 and TTL anchor corrections

> All tests below are design-level scenarios. No runtime tests have been executed. Expected results reflect the Revision 17 architecture.

### T-32: Stale PlayerRemoving disconnects newer active session — R17-F5 fix validation (critical path)

| Field | Detail |
|---|---|
| ID | T-32 |
| Finding | R17-F5: stale PlayerRemoving reaches active-session disconnect code |
| Precondition | T_A fails → `playerState = "failed"` → T_A kicked. T_B in §5.1 wait, sees "failed" → T_B kicked. T_A's PlayerRemoving fires → D-21 cleanup → `playerState = nil`. T_C connects → loads → activates (`playerState = "active"`, `activePlayers[userId] = T_C_player`). T_B's PlayerRemoving fires (delayed). |
| Setup | Studio: use `task.delay` to simulate T_B's disconnect arriving after T_C's load completes. Instrument `disconnectPlayer` to log whether the identity guard fires. |
| Expected result | `disconnectPlayer(userId, T_B_player)` → `playerState == "active"` → `activePlayers[userId] == T_C_player ~= T_B_player` → identity guard fires → returns immediately. T_C's session is **not** disconnected. T_C's data, `sessionTokens`, `loadedData`, `playerState` all intact. **R17-F5 guard prevents incorrect disconnect: DESIGN PASS.** |
| Failure modes to watch | Identity guard does not fire (e.g., `activePlayers[userId]` is nil or was incorrectly cleared). T_C's session is disconnected; T_C is data-less. |
| Pre-fix failure mode | Without R17-F5 fix: `disconnectPlayer` proceeds using T_C's token; drains, saves, releases, and clears T_C's session. T_C receives future `getData` calls that return nil or error. |
| Classification | Critical regression test. Requires runtime verification with controlled timing. The correctness of the guard is PROVEN BY CONTROL FLOW; the timing scenario that triggers it requires runtime confirmation. |

### T-33: `activePlayers` cleared in all disconnect paths — coverage test

| Field | Detail |
|---|---|
| ID | T-33 |
| Finding | R17-F5: `activePlayers` must be nil after every disconnect path |
| Paths to test | (a) Normal disconnect (step 7 cleanup). (b) Drain-timeout path (autosave never completes). (c) Save-failed path (all disconnectSave retries fail). (d) D-21 "invalidated" cleanup. |
| Setup | Studio: after each path completes, assert `activePlayers[userId] == nil`. |
| Expected result | `activePlayers[userId] == nil` after every path. Any same-server rejoin that subsequently activates T_B sets `activePlayers[userId] = T_B_player`; a stale PlayerRemoving from before T_B would not match. **activePlayers correctly cleared in all paths: DESIGN PASS.** |
| Failure modes to watch | Any path that leaves `activePlayers[userId]` non-nil after the session ends. This would cause the NEXT session's legitimate disconnect to be incorrectly blocked if `player` happens to be a different object. |
| Classification | Requires runtime verification for each path. |

### T-34: Normal disconnect not blocked by `activePlayers` guard — guard does not over-reject

| Field | Detail |
|---|---|
| ID | T-34 |
| Finding | R17-F5: guard must pass for the session owner's own PlayerRemoving |
| Precondition | T_A's session is "active"; `activePlayers[userId] = T_A_player`. T_A disconnects normally. |
| Setup | Studio: T_A joins, loads successfully, disconnects normally. Assert full disconnect completes (data saved and released). |
| Expected result | `disconnectPlayer(userId, T_A_player)` → `activePlayers[userId] == T_A_player == player` → guard passes → normal disconnect lifecycle (drain, save, release, cleanup). **Guard does not over-reject: DESIGN PASS.** |
| Failure modes to watch | Guard incorrectly fires (`activePlayers` nil or wrong value at time of T_A's disconnect). T_A's data not saved. |
| Classification | Regression test for the fix. Must pass before any other R17-F5 scenarios are considered valid. |

### T-35: Ghost DataStore session TTL anchor — confirm anchor is from callback, not from loadPlayer start

| Field | Detail |
|---|---|
| ID | T-35 |
| Finding | Revision 17 Risk 9 TTL anchor correction |
| Precondition | T_A's load fails with all retries `ok=false`. DataStore simulated to have committed T_A's session on the first callback (write committed; subsequent retries return ok=false). |
| Setup | Studio: mock DataStore; instrument `os.time()` calls inside the callback; record exact `_session.since` written to DataStore. After D-21 cleanup, attempt T_B's load at t < `_session.since + LOCK_TTL` and at t > `_session.since + LOCK_TTL`. |
| Expected result | At t < `_session.since + LOCK_TTL`: T_B's callback sees live session → T_B blocked ("active on another server"). At t > `_session.since + LOCK_TTL`: T_B's callback sees expired session → T_B acquires successfully. The boundary is `_session.since + LOCK_TTL`, not `loadPlayer_start + LOCK_TTL`. **TTL anchor confirmed: DESIGN PASS.** |
| Failure modes to watch | T_B blocked past `_session.since + LOCK_TTL` (would indicate TTL calculation error). T_B unblocked before `_session.since + LOCK_TTL` (session not expired as expected). |
| Classification | Requires runtime mock. Confirms that the 60-second guarantee is from `_session.since`, not from `loadPlayer` start, as stated in §15 Risk 9 (Revision 17). |

### T-36: DataStore Case C + Case D interaction — ghost session under retry semantics

| Field | Detail |
|---|---|
| ID | T-36 |
| Finding | Revision 17 DataStore Cases C and D |
| Precondition | Attempt 1's callback commits T_A's token. Attempt 1's pcall returns `ok=false` (ack lost). Attempt 2 runs. |
| Setup | Studio: mock UpdateAsync to: (1) execute callback (commit write to mock store); (2) return `ok=false`. On attempt 2: execute callback against the mock store (which has T_A's token from attempt 1); return `ok=true` with the existing record. |
| Expected result | Attempt 2's callback sees `current._session.token == T_A == token` → returns `current` (idempotent) → pcall returns `ok=true, result.token == token` → load **succeeds**. No "failed" state. No ghost session. **Case D interaction prevents ghost session under standard consistency: DESIGN PASS.** |
| Failure modes to watch | Load fails despite committed write (consistency lag causes attempt 2 to see stale data). Ghost session remains after all retries exhaust. |
| Classification | Requires runtime mock with controlled DataStore state. Confirms the Case C + Case D interaction documented in §15 Risk 9. If this test fails (attempt 2 cannot see attempt 1's write), it confirms that F-1 ghost sessions can occur in practice on Roblox DataStore. |

---

## Revision 18 Regression Tests — R18-F6 "invalidated" cleanup identity guard (D-24)

> All tests below are design-level scenarios. No runtime tests have been executed. Expected results reflect the Revision 18 architecture.

### T-37: Stale T\_A PlayerRemoving when T\_C is "invalidated" (inFlightSaves = 0) — D-24 guard fires

| Field | Detail |
|---|---|
| ID | T-37 |
| Finding | R18-F6: stale PlayerRemoving enters "invalidated" branch without identity check |
| Precondition | T_A's load fails; T_A kicked. T_C later activates and plays. T_C's session is invalidated (another server stole it); `playerState[X] = "invalidated"`, `activePlayers[X] = T_C_player`, `inFlightSaves[X] = 0`. T_A's delayed PlayerRemoving fires. |
| Setup | Studio: instrument `disconnectPlayer`; assert which branch fires and which mutations occur. |
| Expected result | `disconnectPlayer(X, T_A_player)`: `playerState == "invalidated"` branch entered → D-24 guard: `activePlayers[X] == T_C_player ~= T_A_player` → **returns immediately**. T_C's `loadedData`, `sessionTokens`, `activePlayers`, `playerState` all intact. T_C's own `PlayerRemoving` performs cleanup when it fires. **D-24 guard prevents unauthorized cleanup: DESIGN PASS.** |
| Failure modes to watch | Guard does not fire (activePlayers nil or wrong value). T_C's session data is cleared by T_A. |
| Classification | Critical: validates D-24 guard for Case A (inFlightSaves = 0). Must pass before T-38. |

### T-38: Stale T\_A PlayerRemoving when T\_C is "invalidated" (inFlightSaves > 0) — D-24 guard fires

| Field | Detail |
|---|---|
| ID | T-38 |
| Finding | R18-F6: stale PlayerRemoving enters "invalidated" branch; Case B leaves in-flight saves outstanding |
| Precondition | Same as T-37 but `inFlightSaves[X] = 1` (one autosave still in flight). T_A's delayed PlayerRemoving fires before T_C's. |
| Setup | Studio: mock an autosave that holds its UpdateAsync yield; fire T_A's PlayerRemoving; assert state; complete the autosave. |
| Expected result | `disconnectPlayer(X, T_A_player)`: "invalidated" branch → D-24: `activePlayers[X] == T_C_player ~= T_A_player` → returns. T_C's session not modified. Autosave completes; `§6.3 Step 4` does not fire until T_C's own `PlayerRemoving` runs and transitions state. T_C's `PlayerRemoving`: D-24 passes → cleanup executes; `playerState → "abandoned"`. §6.3 Step 4 (if inFlightSaves reaches 0 after cleanup) → `sessionTokens = nil; playerState = nil`. **D-24 guard correct in Case B: DESIGN PASS.** |
| Failure modes to watch | T_A erroneously transitions T_C to "abandoned"; §6.3 Step 4 fires prematurely. |
| Classification | Critical: validates D-24 guard for Case B (inFlightSaves > 0). |

### T-39: T\_C's own PlayerRemoving cleans up "invalidated" state — D-24 does not over-reject

| Field | Detail |
|---|---|
| ID | T-39 |
| Finding | R18-F6: D-24 guard must pass for the session owner's own PlayerRemoving |
| Precondition | T_C is "active"; session stolen by another server; `playerState[X] = "invalidated"`, `activePlayers[X] = T_C_player`. T_C's own `PlayerRemoving` fires. |
| Setup | Studio: T_C joins, activates, session gets invalidated (mock refresh session-loss), T_C is kicked; assert `disconnectPlayer` reaches cleanup. |
| Expected result | `disconnectPlayer(X, T_C_player)`: "invalidated" branch → D-24: `activePlayers[X] == T_C_player == player` → guard passes → cleanup executes correctly. `loadedData`, `sessionTokens`, `activePlayers`, `playerState` all cleared as expected. **D-24 does not over-reject session owner: DESIGN PASS.** |
| Failure modes to watch | Guard incorrectly rejects T_C's own PlayerRemoving (activePlayers nil or mismatched at time of call). "invalidated" state never cleared; userId permanently blocked on this server. |
| Classification | Critical regression test for D-24. Must pass to confirm the guard does not break the authorized path. |

### T-40: Stale T\_A PlayerRemoving when T\_C is "failed" — "failed" cleanup remains identity-independent

| Field | Detail |
|---|---|
| ID | T-40 |
| Finding | R18-F6 analysis: "failed" cleanup correctly has no identity guard; activePlayers is nil for failed sessions |
| Precondition | T_A fails loading; `playerState[X] = "failed"`. T_A's `PlayerRemoving` fires. T_C has NOT yet joined (or T_C also fails and its own failed state is active). |
| Setup | Studio: mock load failure; assert `disconnectPlayer` reaches D-21 "failed" cleanup. |
| Expected result | `disconnectPlayer(X, T_A_player)`: "failed" branch → `activePlayers[X] == nil` (session never activated) → no guard check → cleanup executes: `playerState = nil; invalidated = nil`. State cleared. T_C can now load. **"failed" cleanup identity-independent: DESIGN PASS.** |
| Failure modes to watch | activePlayers is non-nil when "failed" is reached (would indicate an activation path set it despite failure — a separate invariant violation). |
| Classification | Validates that D-24 was correctly scoped to "invalidated" only. Confirms "failed" branch invariant (activePlayers nil). |

### T-41: Stale T\_A PlayerRemoving when T\_C is "disconnecting" — single-owner wait correct

| Field | Detail |
|---|---|
| ID | T-41 |
| Finding | R18-F6 analysis: "disconnecting" state protected by single-owner guard (shuttingDown = true) |
| Precondition | T_C is mid-disconnect (`playerState[X] = "disconnecting"`, `shuttingDown[X] = true`). T_A's delayed `PlayerRemoving` fires. |
| Setup | Studio: T_C joins, activates; pause T_C's disconnect at the drain loop via mock; fire T_A's PlayerRemoving. |
| Expected result | `disconnectPlayer(X, T_A_player)`: `shuttingDown[X] == true` → Phase 1 wait → T_C's disconnect completes → `shuttingDown = nil` → Phase 2 wait → `inFlightSaves == 0` → T_A returns. No state mutations by T_A. T_C's disconnect proceeds to completion unaffected. **Single-owner guard protects "disconnecting" state: DESIGN PASS.** |
| Failure modes to watch | T_A's wait exits before T_C's disconnect completes. T_A proceeds past the guard. |
| Classification | Validates existing single-owner guard for the "disconnecting" state path. |

### T-42: Stale T\_A PlayerRemoving when T\_C is "abandoned" — `~= "active"` guard fires

| Field | Detail |
|---|---|
| ID | T-42 |
| Finding | R18-F6 analysis: "abandoned" state protected by `~= "active"` guard |
| Precondition | T_C's session is "abandoned" (drain timeout or D-21 deferred path); `playerState[X] = "abandoned"`. T_A's delayed `PlayerRemoving` fires. |
| Setup | Studio: T_C joins, activates; simulate drain timeout (mock autosave that never completes within deadline); assert state is "abandoned"; fire T_A's PlayerRemoving. |
| Expected result | `disconnectPlayer(X, T_A_player)`: shuttingDown = nil; "failed"? NO; "invalidated"? NO; `~= "active"` → "abandoned" ~= "active" → TRUE → returns immediately. No mutations. **`~= "active"` guard protects "abandoned" state: DESIGN PASS.** |
| Failure modes to watch | T_A enters active-session code (would indicate playerState incorrectly set to "active" while in "abandoned" path). |
| Classification | Validates existing guard for "abandoned" state. |

---

## Source-Review Implementation Tests (SR-T series)

> Added 2026-11-25 following independent source-code review of the working-tree source (Initial
> Commit `22a5bb9`). These tests target the Critical and High findings from `source-review.md`
> and must pass before any implementation is approved. No runtime tests have been executed; all
> expected results reflect the required behaviour per Revision 18 architecture.

---

### SR-T-01: DataStore error produces kick, not default data (SR-001)

| Field | Detail |
|---|---|
| ID | SR-T-01 |
| Finding | SR-001 — failed load indistinguishable from new player |
| Precondition | `PlayerStore:GetAsync` is configured to throw (mock timeout or service-unavailable error). |
| Setup | Studio: mock `GetAsync` to `error("DataStore unavailable")`. Fire `PlayerAdded`. |
| Expected result | `loadPlayer`: `success == false` → `loadFailed[userId] = true`; player is kicked; `loadedData[userId]` is **nil** (not populated). No save is performed on disconnect. DataStore record is unchanged after the session. **MUST NOT write default data.** |
| Failure modes to watch | `loadedData[userId]` is set to `deepCopy(DEFAULT_DATA)`; autosave or `PlayerRemoving` save fires and overwrites the real DataStore record with zeros. |
| Classification | Critical acceptance test for SR-001 fix. Blocks implementation approval. |

---

### SR-T-02: All save paths blocked after a failed load (SR-003)

| Field | Detail |
|---|---|
| ID | SR-T-02 |
| Finding | SR-003 — `savePlayer` guard does not block after error |
| Precondition | `loadFailed[userId] = true` is set (SR-001 fire path). |
| Setup | Directly invoke `savePlayer(player)`, the autosave loop iteration for this player, the `PlayerRemoving` handler, and the `BindToClose` handler. |
| Expected result | All four paths return early without calling `SetAsync` or `UpdateAsync`. No DataStore write is issued. |
| Failure modes to watch | Any call path reaches a DataStore write despite `loadFailed` being set. |
| Classification | Critical acceptance test for SR-003 fix. Must be tested for all four caller paths independently. |

---

### SR-T-03: Autosave token check rejects stale server write (SR-002, SR-005)

| Field | Detail |
|---|---|
| ID | SR-T-03 |
| Finding | SR-002 / SR-005 — `SetAsync` with no ownership check |
| Precondition | Player X is active on Server B with token T_B. Server A still has `loadedData["X"]` from before it lost the session (simulated). Server A's autosave fires. |
| Setup | Studio two-server simulation: Server A captures token T_A; Server B acquires session (token T_B in DataStore). Server A's `UpdateAsync` callback runs and sees `current._session.token == T_B ≠ T_A`. |
| Expected result | Server A callback returns `nil` (no write). `confirmedSessionLoss = true`. Server A transitions X to `"invalidated"` and kicks X. Server B's DataStore record is unchanged. |
| Failure modes to watch | Server A's `SetAsync`/`UpdateAsync` overwrites Server B's data unconditionally. |
| Classification | Critical acceptance test for SR-002/SR-005 fix. |

---

### SR-T-04: BindToClose completes concurrent saves within 25 s deadline (SR-004)

| Field | Detail |
|---|---|
| ID | SR-T-04 |
| Finding | SR-004 — sequential saves with no timeout |
| Precondition | Server has 20 players; each `UpdateAsync` save takes ~1 s. |
| Setup | Studio with 20 simulated players; call `game:BindToClose` manually or trigger server shutdown. |
| Expected result | All 20 `disconnectPlayer` calls are spawned concurrently. All complete (or time out at 25 s deadline) before `BindToClose` returns. A `warn(...)` is emitted if the deadline is reached with saves outstanding. No silent truncation. |
| Failure modes to watch | Sequential execution; last several players' saves silently dropped; no warning logged. |
| Classification | Critical acceptance test for SR-004 fix. |

---

### SR-T-05: PlayerAdded handler aborts after failed load; no plot assigned (SR-008)

| Field | Detail |
|---|---|
| ID | SR-T-05 |
| Finding | SR-008 — PlayerAdded continues with default data after a load error |
| Precondition | `loadPlayer` signals failure (returns nil or sets `loadFailed`). |
| Setup | Studio: mock `GetAsync` failure; observe PlayerAdded handler behaviour. |
| Expected result | Handler returns early after `loadPlayer` failure. `assignPlot` is NOT called. Player is kicked with an informative message. `ShopHandler.checkGamepasses` is NOT called (would write gamepass flags to default data). |
| Failure modes to watch | Handler continues to `assignPlot(player, data)` with `data == deepCopy(DEFAULT_DATA)`. StarterPack bonus granted to a player who already claimed it. |
| Classification | High acceptance test for SR-008 fix. |

---

### SR-T-06: MapBuilder readiness signal received before first PlayerAdded fires (SR-007)

| Field | Detail |
|---|---|
| ID | SR-T-06 |
| Finding | SR-007 — no MapBuilder readiness synchronization |
| Precondition | Server starts; MapBuilder and TycoonManager are both running. |
| Setup | Studio: instrument `workspace:FindFirstChild("Plots")` inside `assignPlot`; verify it is called only after MapBuilder writes `ServerStorage.MapReady`. Simulate a slow MapBuilder (insert a `task.wait(2)` before the final plot build) to exercise the race. |
| Expected result | TycoonManager's `PlayerAdded` handler blocks at `ServerStorage:WaitForChild("MapReady")` until MapBuilder completes. `assignPlot` always finds a fully-built Plots folder. |
| Failure modes to watch | `workspace:FindFirstChild("Plots")` returns nil during the race window; player has no plot assigned; plot is permanently unassigned for that session. |
| Classification | High acceptance test for SR-007 fix. |

---

### SR-T-07: Session refresh extends `_session.since` before LOCK_TTL expires (SR-006)

| Field | Detail |
|---|---|
| ID | SR-T-07 |
| Finding | SR-006 — no session refresh |
| Precondition | Player X is active with token T. LOCK_REFRESH interval (20 s) elapses. |
| Setup | Studio: instrument `UpdateAsync` refresh call; verify `_session.since` is updated and token matches. Advance clock to near LOCK_TTL (60 s) without a refresh; verify no other server can steal the session before the refresh fires. |
| Expected result | Refresh fires at ≤20 s intervals. `_session.since` is updated. The same token T is maintained. LOCK_TTL (60 s) never elapses between successive refreshes under normal operation. |
| Failure modes to watch | No refresh fires; `_session.since` grows stale; a second server treats the lock as expired and steals the session while the first server believes it still owns it. |
| Classification | High acceptance test for SR-006 fix. |

---

### SR-T-08: Legacy DataStore records (no `_session` field) load correctly after implementation

| Field | Detail |
|---|---|
| ID | SR-T-08 |
| Finding | Backward compatibility — existing player records have no `_session` metadata |
| Precondition | DataStore key for existing player X contains a plain data object without `_session`. |
| Setup | Studio: write a legacy-format record directly to `TycoonPlayerData_v1`; trigger `loadPlayer`. |
| Expected result | Acquisition callback: `current._session == nil` → treated as available (no existing session). All game-data fields are preserved. `_session` is written on first acquisition. `loadedData[userId]` contains game fields with no `_session` exposed. |
| Failure modes to watch | `current._session == nil` treated as a collision (session busy); player kicked incorrectly. Game data fields discarded or overwritten with defaults. |
| Classification | Medium regression test. Existing player data must survive the upgrade. |

---

### Coverage Gaps Identified by Source Review

The following areas have no existing test coverage and require new test definitions before
implementation approval:

| Area | Gap |
|---|---|
| `loadFailed` guard on all four save paths | SR-T-01 and SR-T-02 cover the concept; dedicated test for each save path (autosave loop, PlayerRemoving, BindToClose, explicit call) needed |
| Multi-server write collision | SR-T-03 covers it; requires Studio two-server test harness |
| Sequential vs. concurrent BindToClose | SR-T-04 covers it; requires timing instrumentation |
| Duplicate `ProcessReceipt` (SR-010) | No test defined; `PurchaseId` deduplication test needed before SR-010 is closed |
| Pending cash flush on disconnect (SR-009) | Design decision required before a test can be written |

---

## Candidate b05aa20 Implementation Tests (BT series)

> Added 2026-11-25 following independent review of commit `b05aa20`. These tests target
> findings specific to b05aa20 that are not covered by the SR-T series. No runtime tests
> have been executed; all expected results reflect required behaviour per Revision 18.
> Tests marked Critical must pass before this candidate can be approved for production.

---

### BT-01: Lock theft detected in refresh; player kicked and state invalidated (B-C-03)

| Field | Detail |
|---|---|
| ID | BT-01 |
| Finding | B-C-03 — lock theft silently ignored |
| Precondition | Player X is active on Server A. Server B acquires X's lock (simulated: write `{ jobId = "SERVER_B", timestamp = os.time(), released = false }` directly to `TycoonSessionLocks_v1["X"]`). |
| Setup | Studio: after Server B lock write, wait for Server A's next refresh cycle (≤20 s). |
| Expected result | Server A's `refreshLock` callback: `current.jobId == "SERVER_B" ~= JOB_ID` → returns nil → caller detects session loss → `playerState[X] = "invalidated"` (or equivalent) → player kicked. No further autosaves issued for X. |
| Failure modes to watch | `refreshLock` returns nil; caller ignores it; `activeLocks[X]` remains true; autosave fires at t+60 s and overwrites Server B's data. |
| Classification | Critical. Blocks candidate approval. Requires B-C-03 fix. |

---

### BT-02: Save callback returns nil on token mismatch; no DataStore write occurs (D-2 / B-C-02)

| Field | Detail |
|---|---|
| ID | BT-02 |
| Finding | B-C-02 / D-2 — save callback ignores `_current`; unconditional write |
| Precondition | Player X is on Server A with token T_A. Server B has acquired session with token T_B (embedded in DataStore record). Server A's autosave fires. |
| Setup | Requires single-key design (`_session` in record). Once D-1 fix is applied: instrument the save callback; verify `current._session.token` is compared against captured T_A; verify `nil` is returned when T_A ≠ T_B. |
| Expected result | Callback returns nil. No write committed. `confirmedSessionLoss = true`. Server A transitions X to `"invalidated"` and kicks X. Server B's record unchanged. |
| Failure modes to watch | Callback writes unconditionally despite token mismatch. Server B's data overwritten by Server A's stale snapshot. |
| Classification | Critical. Requires D-1 (single-key) fix before BT-02 can be run. |

---

### BT-03: In-flight autosave counted in BindToClose deadline wait (B-H-02)

| Field | Detail |
|---|---|
| ID | BT-03 |
| Finding | B-H-02 — `savingCount` excludes pre-existing in-flight autosaves |
| Precondition | Autosave loop fires for 20 players at t=59 s. At t=60 s, server shutdown triggered; BindToClose fires. |
| Setup | Studio: instrument the `inFlightSaves` counter (once implemented); assert that all 20 in-flight saves from the autosave loop are reflected in the BindToClose wait condition. |
| Expected result | BindToClose waits until all 20 autosave coroutines complete (or deadline reached). Server does not shut down while any coroutine is mid-UpdateAsync. |
| Failure modes to watch | BindToClose's `savingCount == 0` immediately (autosave spawns not counted); BindToClose returns and server kills the 20 in-flight coroutines. Data loss for all 20 players. |
| Classification | High. Requires B-H-02 (`inFlightSaves`) fix. |

---

### BT-04: Transient `GetAsync` error triggers retry, not immediate kick (B-H-05)

| Field | Detail |
|---|---|
| ID | BT-04 |
| Finding | B-H-05 — single `GetAsync` attempt; first transient error kicks player |
| Precondition | `PlayerStore:GetAsync` fails on first attempt (mock timeout) but would succeed on second attempt. |
| Setup | Studio: mock `GetAsync` to fail once then succeed. Fire `PlayerAdded`. |
| Expected result | `loadPlayer` retries `GetAsync` up to `LOAD_RETRIES` times. Second attempt succeeds → player loaded normally. Player is NOT kicked. |
| Failure modes to watch | `loadFailed[userId] = true` set on first failure; player kicked; `PlayerDataManager.getData` permanently returns nil for this userId on this server session. |
| Classification | High. Requires B-H-05 (load retry) fix. |

---

### BT-05: No autosave fires after `releaseLock` has cleared `activeLocks` (B-H-03)

| Field | Detail |
|---|---|
| ID | BT-05 |
| Finding | B-H-03 — post-release write window |
| Precondition | Player X disconnects. `releaseLock` sets `activeLocks["X"] = nil`. Autosave loop is mid-tick. |
| Setup | Studio: instrument `savePlayer` to log every invocation; assert no invocation occurs after `activeLocks["X"]` is cleared by `releaseLock`. With the single-key architecture fix, the data-write is part of the lock-release operation and is inherently atomic. |
| Expected result | No `savePlayer` call for X after `releaseLock` returns. The write that accompanies disconnect happens inside the lock-verified UpdateAsync callback, not as a separate operation. |
| Failure modes to watch | `savePlayer` fires for X after `activeLocks["X"] = nil`; write is issued with no ownership verification; another server's data is overwritten. |
| Classification | High. Root cause is D-1; fully fixed only by single-key design. |

---

### BT-06: Exactly one save per player on server shutdown; no double-save (B-H-04)

| Field | Detail |
|---|---|
| ID | BT-06 |
| Finding | B-H-04 — double-save race; no `shuttingDown` guard |
| Precondition | Server begins shutdown. Both `PlayerRemoving` and `BindToClose` fire for all connected players. |
| Setup | Studio: instrument `PlayerStore:UpdateAsync` calls; count invocations per userId during shutdown. |
| Expected result | Exactly one UpdateAsync write per player. The `shuttingDown` flag (or equivalent single-owner mechanism) ensures the second caller (PlayerRemoving or BindToClose, whichever fires second) performs a two-phase wait and returns without issuing a save. |
| Failure modes to watch | Two concurrent UpdateAsync calls for the same userId; unpredictable last-write order; wasted DataStore budget; potential race with single-key lock verification. |
| Classification | High. Requires B-H-04 (`shuttingDown`) fix. |

---

### BT-07: Studio `JOB_ID` uniqueness under same-second launch (B-M-04)

| Field | Detail |
|---|---|
| ID | BT-07 |
| Finding | B-M-04 — Studio JOB_ID 1-second collision |
| Precondition | Two Studio sessions started within 1 second of each other. |
| Setup | In both sessions, print `game.JobId` and the generated JOB_ID; verify they differ. Alternatively: use `HttpService:GenerateGUID(false)` for the fallback instead of `os.time()`. |
| Expected result | Each Studio session has a unique JOB_ID. Lock acquisition by Session A is not spuriously granted to Session B due to ID collision. |
| Failure modes to watch | Both sessions have identical `JOB_ID`; both see the other's lock as "own lock"; both acquire and proceed. |
| Classification | Medium. Studio-only risk; production unaffected. |

---

---

## Tests Added for Replacement Implementation (Stage 1 — RP-T-11; Stage 2 — RP-T-13)

> **Note:** All tests in this section are design-level scenarios. No runtime tests have been executed. Expected results reflect the Revision 18 architecture and UDQ-3 failure protocol.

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

### RP-T-13: `GenerateGUID` failure at §5.2 — failed-state slot management and clean rejoin

| Field | Detail |
|---|---|
| ID | RP-T-13 |
| Requirements covered | UDQ-3 failure protocol; Stage 2 §5.2 error path; Requirement #29 (traceability matrix) |
| Precondition | `playerState[X] = nil` before the call. No session in DataStore for userId X. |
| Setup | Mock `HttpService:GenerateGUID` to raise on the first call for userId X. Fire `PlayerAdded` for userId X (triggers `loadPlayer(X)`). |
| Expected state | (a) `playerState[X] = "failed"` (not `"loading"` — slot not stuck indefinitely). (b) `loadedData[X] = nil` (never set; activation never ran). (c) `sessionTokens[X] = nil` (never set). (d) `activePlayers[X] = nil` (activation never ran). |
| DataStore behavior | No `UpdateAsync` call issued for userId X. Token generation failed before callback construction; no acquisition attempt. |
| Kick behavior | Player X is kicked with a load-failure message before or immediately after `playerState = "failed"` is set. |
| Cleanup behavior | `PlayerRemoving` fires for X → `disconnectPlayer(X, player)` → D-21 guard: `playerState == "failed"` → identity-independent cleanup → `playerState[X] = nil`, `invalidated[X] = nil`. Slot cleared. |
| Rejoin behavior | After D-21 cleanup, a fresh `PlayerAdded` for userId X enters `loadPlayer` normally. `playerState[X]` is nil (D-22 guard passes). Assuming `GenerateGUID` now succeeds, load proceeds to full acquisition and activation. |
| Failure modes | (a) `playerState[X] = "loading"` after the error (permanent slot block — subsequent loads wait `LOAD_WAIT_TIMEOUT`, then are kicked; slot never frees for the server process lifetime). (b) `playerState[X]` cleared to nil immediately by error handler (slot vacated before D-21 cleanup — race condition with concurrent load). (c) `UpdateAsync` issued with no token (undefined DataStore behavior). (d) Default data written to DataStore (data corruption). |
| Separation | Covers §5.2 per-player GUID failure only. Module-initialization JOB_ID failure (startup) is a separate path: it propagates as an `error()` before any handler registration, before `PlayerAdded` or `BindToClose` is connected. |
| Classification | High. A "loading" slot that never clears permanently breaks future loads for this userId on this server for the duration of the server process. Must pass before Stage 2 is considered complete. |

---

### Updated Coverage Gap Table (after b05aa20 review)

| Area | Gap | Blocking test |
|---|---|---|
| `loadFailed` guard on all four save paths | SR-T-02 covers it; passes in b05aa20 | SR-T-02 |
| Multi-server write collision | SR-T-03 / BT-02 — not testable until D-1 fix applied | BT-02 |
| Lock theft detection | No test existed; BT-01 added | BT-01 |
| In-flight autosave in BindToClose | No test existed; BT-03 added | BT-03 |
| Load retries | No test existed; BT-04 added | BT-04 |
| Post-release write window | BT-05 added; fully fixed by single-key design | BT-05 |
| Single save on shutdown | BT-06 added | BT-06 |
| Duplicate `ProcessReceipt` (SR-010) | No test defined; deduplication test still needed | Pending |
| Pending cash flush on disconnect (SR-009) | Design decision required | Pending |

---

## Stage 1 Validation Record (2026-11-25)

> **Note:** No runtime validation has been performed for Stage 1. All findings below are based on static source inspection. No Roblox Studio session was started. No Luau interpreter was run. Tests marked NOT EXECUTED have not been run; their expected behavior is confirmed by code analysis only. Runtime execution in Roblox Studio is required before Stage 1 can be considered fully validated.

---

### RP-T-11 — Validation Status

| Field | Detail |
|---|---|
| Status | **NOT EXECUTED — static inspection supports expected behavior** |
| Method | Static trace of `deepCopy` implementation (`PlayerDataManager.lua` lines 51–61) |
| Inspection finding | For each field of the RP-T-11 precondition table, the implementation correctly takes the recursive `deepCopy(v)` path for table values and the value-copy path for non-table values. No shared references exist between `original` and `copy` at any nesting level. Bidirectional independence confirmed: mutating `original` does not affect `copy`; mutating `copy` does not affect `original`. |
| Blocking failure mode | `copy.UnlockedUpgrades` aliased to `original.UnlockedUpgrades` — requires the `type(v) == "table"` branch to assign `copy[k] = v` instead of `copy[k] = deepCopy(v)`. This path is not reachable in the current implementation. |
| Runtime required | Yes. Static analysis cannot substitute for a live execution confirming no aliasing in the actual Roblox Luau environment. |

---

### T-stage1-01 — Validation Status

| Field | Detail |
|---|---|
| Status | **NOT EXECUTED — static inspection only** |
| Method | Static inspection of `PlayerDataManager.lua` lines 1–32 |
| Sub-check: PlayerDataManager loads | All top-level declarations are syntactically valid Luau. No runtime exception is possible in normal conditions. Static: sound. |
| Sub-check: HttpService reference | `game:GetService("HttpService")` always succeeds. `GenerateGUID` confirmed not to require the HTTP requests setting (architecture §3, §15 Risk 3). Static: sound. |
| Sub-check: JOB_ID generated | `game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)`. Production: `game.JobId`. Studio: `GenerateGUID`. No `math.random`. Matches UDQ-3 and architecture §3. Static: sound. |
| Sub-check: All 9 state tables initialized | All 9 tables declared at lines 22–30: `playerState`, `sessionTokens`, `activeLocks`, `lastRefresh`, `loadedData`, `inFlightSaves`, `shuttingDown`, `invalidated`, `activePlayers`. Static: confirmed. |
| Sub-check: PlayerStore only DataStore handle | One `GetDataStore` call, `TycoonPlayerData_v1`. No `LockStore` or second handle present. Static: confirmed. |
| Runtime required | Yes. Actual module load in Studio must be observed to confirm no unexpected Roblox-specific initialization error. |

---

### DataStore Foundation — Static Verification

| Check | Method | Finding |
|---|---|---|
| Only `TycoonPlayerData_v1` in `PlayerDataManager.lua` | Grep: one match at line 6 | Confirmed — one `GetDataStore` call, one store name |
| No second session-lock DataStore | Grep: zero matches for `LockStore`, `TycoonSessionLocks` | Confirmed — absent from entire file |
| No DataStore operations introduced by Stage 1 | Diff inspection: Stage 1 added lines 4 and 8–30 only | Confirmed — existing `GetAsync`/`SetAsync` are pre-Stage-1 code, unmodified |

These are static verifications, not runtime tests. No DataStore API calls were made during validation.

---

### GUID Initialization Failure — Architecture Trade-Off Record

**Failure path:** `HttpService:GenerateGUID(false)` raises at `PlayerDataManager.lua` line 18 during module load.

**Propagation sequence:**

1. `PlayerDataManager` errors at line 18. Module execution stops. Lines 19–150 never execute.
2. `autoSaveLoop`, `Players.PlayerRemoving:Connect`, and `game:BindToClose` (lines 128–148) are never registered.
3. All three consumers call `require(PlayerDataManager)` without a `pcall`:
   - `TycoonManager.server.lua` line 7
   - `LeaderboardServer.server.lua` line 7
   - `ShopHandler.lua` line 7
4. All three consumer scripts abort during initialization. No code after line 7 in any consumer executes.
5. No `PlayerAdded` handler is registered. No session acquisition, save, or BindToClose logic is wired.
6. The server process continues running but cannot serve players. Players who connect receive a broken experience. The server must be shut down externally; Roblox does not recycle it automatically on a script error.

**Correctness-versus-availability trade-off:**

The alternative to this failure mode is catching the error and continuing module load with a degraded `JOB_ID` (a fixed string, an empty string, or `math.random`). This would preserve server availability but break the token-uniqueness invariant: two servers with the same `JOB_ID` could generate matching fencing tokens, defeating session ownership. The correctness invariant — that ownership is unambiguous — is the sole mechanism preventing concurrent cross-server corruption of player data. It cannot hold if `JOB_ID` is non-unique.

The architecture accepts the uncontrolled initialization failure as preferable to silent correctness breakage. The plan comment at lines 19–20 characterizes it as the "correct failure mode." That phrase refers to the correctness of the data-ownership invariant, not to operational safety. The failure is not graceful: the server becomes permanently non-functional for the duration of its process, with no automatic recovery.

Since `GenerateGUID` failure at this call site is not expected in normal operation (§15 Risk 3 downgraded to non-issue), this is classified as a low-probability uncontrolled failure, not an acceptable steady-state degradation. The trade-off is accepted but not operationally safe.

**No fallback is introduced. This record documents the trade-off as accepted architecture.**
