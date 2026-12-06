# §5.3 Idempotency Gap — Architecture Decision Proposal

**Status:** Proposal only. This document does not modify the accepted architecture (Revision 18). No implementation may begin until the architecture review approves one option and architecture.md is updated under explicit authorization.

**Date:** 2026-11-25
**Branch:** claude-review/phase-1
**Related finding:** BT-07a Scenario B (replacement-implementation-plan.md)

---

## 1. The Gap

Architecture Revision 18 §5.3 defines the idempotent-retry check as:

```lua
if sess.token == token then
    -- Idempotent retry: our write succeeded but the ack was lost. Fall through.
else
    return nil  -- session held by another server or invocation
end
```

This check is `sess.token == token` only. `sess.jobId` is not consulted.

**What `token` identifies:** The acquisition attempt. One token is generated per `loadPlayer` call, via `HttpService:GenerateGUID(false)`, before the callback is constructed. It is unique to that invocation on that server at that moment.

**What the idempotent-retry invariant requires:** `sess.token == token` implies "this specific acquisition attempt previously wrote this record" — because two independent acquisition attempts (whether on the same or different servers) cannot generate the same token.

**Assumption the invariant relies on:** The token is globally unique. With `HttpService:GenerateGUID(false)` the probability of two independent calls returning the same value is 2^-122 per pair. This is negligible in practice.

**Gap exposed by BT-07a Scenario B:** If two independent servers are injected with the same token value (deterministic test), Server B passes the `ourRetry` check even though it did not write the record. Both servers activate. The invariant is maintained only while the token-uniqueness assumption holds for every token source — including any fallback, which the previous plan revision established must be removed entirely.

The gap is therefore:

> The architecture's idempotent-retry check provides a probabilistic guarantee (via GenerateGUID) but not a structural one. A deterministic token collision from a different server is indistinguishable from a legitimate retry under the current check.

---

## 2. Identity Components and Their Scopes

Before evaluating alternatives, the scope of each identity component must be defined precisely.

### `token` — acquisition-attempt identity

- Generated once per `loadPlayer` call, via `HttpService:GenerateGUID(false)`.
- Unique to one specific acquisition attempt.
- Changes on every new `loadPlayer` call, even for the same player on the same server.
- Used in the callback to identify: "did this specific acquisition attempt write the current DataStore record?"

### `JOB_ID` — server-process identity

- Set once at module load time (server startup), before any `PlayerAdded` fires.
- In production: `game.JobId` — a Roblox-assigned UUID, stable for the lifetime of the server process.
- In Studio (proposed fallback): `HttpService:GenerateGUID(false)` — called once at startup, stable for the lifetime of that Studio session.
- **Shared by all `loadPlayer` calls within the same server process.** It does not change per player or per retry.
- **Never regenerated per player or per retry.** It identifies the server instance, not any individual acquisition attempt.

These two are distinct and complementary:

| Component | Scope | Changes per… | Identifies |
|---|---|---|---|
| `token` | One acquisition attempt | `loadPlayer` call | This specific acquisition attempt |
| `JOB_ID` | One server process | Server restart | This server instance |

The compound check `sess.token == token AND sess.jobId == JOB_ID` answers: "did this server instance run the acquisition attempt that wrote this record?" It is not equivalent to identifying a specific `loadPlayer` invocation by a single value — it is a two-component check where each component covers a different scope.

---

## 3. Alternatives

### Alternative 1 — Token-only idempotency (current Revision 18)

Keep `ourRetry = (sess.token == token)`. Rely on GenerateGUID's 2^-122 collision probability. Document the probabilistic reliance explicitly.

### Alternative 2 — Token + server-process identity

Require both the acquisition-attempt token and the server-process identity to match: `ourRetry = (sess.token == token AND sess.jobId == JOB_ID)`.

For this to work in Studio (where `game.JobId = ""`), JOB_ID must be generated via `GenerateGUID` once at module load time. This changes the §3 JOB_ID generation from `math.random` fallback to `GenerateGUID`.

### Alternative 3 — Separate acquisition-request identity

Generate a per-`loadPlayer` request ID (RID) distinct from the session fencing token. Write both to DataStore. The idempotent-retry check verifies `(sess.token == token AND sess.requestId == RID)`.

---

## 4. Comparison Table

| Criterion | Alt 1: Token-only | Alt 2: Token + JOB_ID | Alt 3: Token + RID |
|---|---|---|---|
| Prevents deterministic cross-server token collision (Scenario B) | No. `sess.token == token` passes for any server holding the same token value. | Yes, when JOB_IDs differ. If injected tokens match but JOB_IDs differ, `sess.jobId ~= JOB_ID` → `ourRetry = false` → nil returned. | Yes. `sess.requestId ~= RID` → nil returned. |
| Probabilistic or structural overall? | Probabilistic. Relies on 2^-122 token collision probability. | Still probabilistic overall (requires collision on BOTH token AND JOB_ID, 2^-244). But Scenario B — deterministic injection of token only — is structurally rejected because server identities differ. | Still probabilistic. Same reasoning. |
| Production behaviour (`game.JobId` = UUID) | No change. | Idempotent retry requires `sess.jobId == JOB_ID` (same server GUID) AND `sess.token == token`. Both must match. Legitimate retry always passes (same server wrote the record, same `loadPlayer` invocation). | Same guarantee; RID added to schema. |
| Studio behaviour (`game.JobId` = `""`) | No change. With GenerateGUID required, token is 2^-122 collision-resistant. | Requires JOB_ID startup fallback to use `GenerateGUID`. Without the fix, `JOB_ID = ""` for all Studio sessions → jobId check trivially passes → no improvement over Alt 1. With the fix, each Studio session has a unique JOB_ID. | Same Studio concern if RID uses `math.random`. Requires RID to use `GenerateGUID`. |
| Retry safety (write succeeded, ack lost) | Preserved. Same `token` captured once per `loadPlayer` call; retries use the same value. | Preserved. Same server: `sess.jobId == JOB_ID` is true on a retry. Same acquisition attempt: `sess.token == token`. Both pass. | Preserved only within the same `loadPlayer` invocation (same RID). A new invocation generates a new RID — loses retry safety for prior invocations. |
| Concurrent `loadPlayer` calls for same user, same server | D-22 guard prevents this. If D-22 guard is bypassed: different `token` values per call → `sess.token ~= token` → second call returns nil. Correct. | Same as Alt 1. Different `token` values reject the second concurrent call. JOB_ID is the same (same server), but the token check fails first. | Same as Alt 1 for the token check. |
| DataStore schema change | None. | None. `_session.jobId` already exists (§2 schema). | Yes. Adds `_session.requestId`. Requires nil-tolerance in callback for pre-migration records. |
| Implementation complexity | None. | Minimal. One condition in §5.3; JOB_ID generation change in §3. | Moderate. Schema change; migration logic; RID generation; RID captured alongside token. |
| Startup failure handling needed? | No new requirement. | Yes. If `GenerateGUID` fails at module load (JOB_ID generation), the module must fail closed before registering any handlers. See §4 Alt 2 analysis. | Yes. Same as Alt 2 for RID startup generation. |
| Provides reduced collision risk over Alt 1? | Baseline. 2^-122 per pair. | Yes. Cross-server token injection (Scenario B) rejected unless JOB_IDs also collide. Combined probability: 2^-244 for both to collide independently. | Yes. Same improvement as Alt 2 with schema cost. |

---

## 5. Per-Alternative Analysis

### Alternative 1: Accept probabilistic guarantee

**Prevents Scenario B:** No. Deterministic injection of the same token value passes the check on any server.

**Argument for:** With GenerateGUID required (no fallback), the per-pair collision probability is 2^-122 ≈ 10^-37. Even with 10^9 active servers each running 100 sessions per second for 10 years, the expected number of collisions is effectively zero. The gap is theoretical and cannot occur in production under the current token-generation policy.

**Argument against:** The architecture states a correctness invariant ("proof of ownership") that is in fact conditional on a probabilistic assumption. BT-07a Scenario B cannot be written as a passing test — it must be annotated as "unreachable in practice." A future maintainer who introduces a weaker token source (despite the plan's prohibition) would not get a failing test; the invariant would break silently.

**Verdict:** Acceptable if explicitly documented as a probabilistic guarantee. BT-07a Scenario B must be annotated to record that the test cannot pass deterministically under the current check — it is a documentation of the unreachable failure mode, not a correctness regression test.

---

### Alternative 2: Token + JOB_ID compound check

#### JOB_ID lifetime and scope

`JOB_ID` is a module-level constant, set once when the module is first `require()`d (server startup). It is:

- **One identity per server process.** Set before any `PlayerAdded` fires.
- **Shared by all `loadPlayer` calls within the process.** Every player loaded on this server uses the same `JOB_ID`.
- **Stable across all retries for all players.** It does not change once set.
- **Different across independent Studio sessions.** With the `GenerateGUID` fallback, each Studio `require()` generates a fresh value.
- **Never regenerated per player or per retry.** Per-player identity is provided by `token`; `JOB_ID` provides per-server identity only.

Proposed §3 JOB_ID generation (not yet authorised — proposal only):

```lua
local JOB_ID = game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)
```

#### Startup failure handling (GenerateGUID fails at module load)

If `HttpService:GenerateGUID(false)` fails during JOB_ID generation at module load, the error propagates to the `require()` call site. In Roblox, a ModuleScript that errors during `require()` causes the requiring Script to error at that line. `PlayerAdded` is registered later in the same Script — if the Script errors at `require()`, it never reaches the `PlayerAdded` connection.

**Failure representation — do not return an empty table silently:**

An empty-table return (`return {}`) is a silent failure. The requiring Script (e.g. TycoonManager) receives a valid Lua table, finds no API entries, may proceed without raising an error, and may register `PlayerAdded` from its own side while `PlayerDataManager` has no active state. Players could join, receive a plot assignment, and have data written via a different path with no session ownership. This defeats the fail-closed requirement.

The module must instead re-raise an explicit error:

```lua
-- At module startup, before any handler registration:
local ok, JOB_ID = pcall(function()
    return game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)
end)
if not ok then
    -- Raise explicitly. Do not return silently.
    -- The requiring Script errors at require(); execution stops there.
    -- PlayerAdded, PlayerRemoving, BindToClose and autosave are never registered.
    error("PlayerDataManager: cannot generate server identity: " .. tostring(JOB_ID), 2)
end
-- JOB_ID is valid. Continue to register handlers.
```

**Bootstrap Script required behaviour:**

The Script that `require()`s `PlayerDataManager` must not catch this error silently. Required behaviour when `PlayerDataManager` fails to initialise:

1. The Script errors at the `require()` call. No player lifecycle handlers (`PlayerAdded`, `PlayerRemoving`, `BindToClose`, autosave) in that Script are reached or registered.
2. No player can transition to "active" state: without a `PlayerAdded` handler, `loadPlayer` is never called, `playerState` remains nil for all users, and no session is acquired.
3. No default data is saved: without a `loadPlayer` call, `loadedData[userId]` is never populated, so no save path can fire.
4. If TycoonManager or any other Script registers its own `PlayerAdded` handler independently, it must guard against `PlayerDataManager` being unavailable. If TycoonManager calls `loadPlayer` without the module being initialised, it must handle the absent return value and must not assign a plot or save default data.

This is an additional integration requirement that must be specified in architecture.md before Stage 1 implementation.

**In practice:** `HttpService:GenerateGUID(false)` is confirmed to not require HTTP (§15 Risk 3). The pcall is defensive. The startup failure path should never execute. However, the explicit-error mechanism must exist so that if it does fire, the failure is visible (Roblox logs and surfaces Script errors), execution stops at a known boundary, and no player can activate without a valid server identity.

#### D-22 guard: guard acquisition, guard release, and per-case coverage

**Guard acquisition and scope:**

The D-22 guard (§5.1) is acquired by setting `playerState[userId] = "loading"` at the end of a non-yielding sequence that begins with the wait-loop exit check. The non-yielding guarantee (§5.1 Revision 16) means no two callers can both pass the guard simultaneously: the first sets "loading", which the second sees immediately on its next check. Guard acquisition is serialized at the coroutine level — no DataStore call or external lock is used.

**Non-yielding claim — verified against accepted architecture pseudocode:** §5.1 point 5 (Revision 16) states verbatim: "The entire sequence from 'wait loop exits' to `playerState[userId] = "loading"` is non-yielding." §5.1 point 3 extends this further: "The window between check 1 and the `UpdateAsync` call is non-yielding (`playerState[userId] = "loading"` through token generation to the UpdateAsync call)." Both points appear verbatim in the accepted architecture. The non-yielding claim in this proposal is directly supported by these two statements.

**What D-22 serializes and what it does not:**

D-22 serializes the load-initiation point: at most one `loadPlayer` call can be in the "loading" state for a given userId at any time. It does NOT serialize the full lifecycle. A waiting T_B proceeds only when `playerState[userId]` becomes nil — meaning T_A's full cleanup (disconnect + D-21 terminal-state cleanup) has completed. T_B cannot begin loading while T_A is "active", "disconnecting", "invalidated", or in any other non-nil state; the guard check (`playerState ~= nil`) kicks T_B in all such cases.

**Guard released by:** `playerState` transitioning away from "loading" (to "active", "failed", or in the GUID-failure case — see below). `playerState` becomes nil only after disconnect + D-21 cleanup, not at the end of `loadPlayer` itself.

**Per-case coverage:**

*Success (T_A loads successfully while T_B is in the wait loop):*
`playerState` transitions from "loading" → "active". T_B's wait loop exits (`playerState != "loading"`). Post-wait check: `playerState ~= nil` → T_B kicked. T_B can rejoin after T_A's full lifecycle (disconnect + D-21 cleanup → nil) completes. This is the correct outcome: T_A's session is live; T_B cannot start a parallel load.

*DataStore failure (T_A exhausts all retries):*
`playerState` transitions from "loading" → "failed". T_B's wait loop exits. Post-wait check: `playerState ~= nil` → T_B kicked. After `PlayerRemoving` fires for T_A and D-21 cleanup clears state to nil, T_B can rejoin. This is the correct outcome: DataStore unavailability affects all subsequent loads equally.

*Duplicate load request (playerState already non-nil and non-"loading" when T_B starts):*
T_B does not enter the wait loop. It immediately hits the outer `playerState ~= nil` check at the start of §5.1 and returns nil (with a warning). This covers "active", "disconnecting", "invalidated", "failed", "abandoned", and "released" states.

*GUID failure (GenerateGUID errors during token generation at §5.2):*

**Current behavior in accepted architecture (gap):** `playerState[userId]` is "loading" at this point. `GenerateGUID` is called at §5.2 after `playerState = "loading"` is set, without a pcall. If it errors, the error propagates out of `loadPlayer` with no state cleanup. `playerState[userId]` remains "loading" indefinitely. T_B's wait loop runs until the 30-second timeout then kicks T_B. All subsequent loads for this userId on this server time out. The player slot is permanently broken for the remaining lifetime of this server process.

**Required corrected failure path:** The following seven requirements constitute the corrected behavior and must be specified in architecture.md before Stage 1.

1. **Set `playerState[userId] = "failed"`**: `loadPlayer` must catch the `GenerateGUID` error (via pcall at §5.2 or at the `loadPlayer` function boundary) and set `playerState[userId] = "failed"` before returning. This releases T_B from the indefinite wait loop (T_B sees non-"loading" non-nil state and is kicked immediately).

2. **`loadedData[userId]` and `sessionTokens[userId]` are already nil**: At §5.2, `UpdateAsync` has not been called. All activation-state tables (`loadedData`, `sessionTokens`, `activeLocks`, `lastRefresh`, `activePlayers`) are written only at §5.6, after confirmed acquisition. No explicit nil-assignment is needed; they were never written for this invocation.

3. **No DataStore acquisition and no default-data save**: `UpdateAsync` is not called (the §5.5 retry loop begins after §5.2). Returning from `loadPlayer` before the retry loop ensures the DataStore is never touched. The save path fires only for sessions in `playerState == "active"` state; a "failed" session has no `loadedData` entry, so no save fires.

4. **Player is kicked**: `loadPlayer` must kick the player with an appropriate failure message before returning. The player must not remain in-game without an active session.

5. **D-21 terminal cleanup for "failed" state is safe**: D-21 cleanup is identity-independent for "failed" state (T-40). When `PlayerRemoving` fires for the kicked player, D-21 sees `playerState[userId] == "failed"` and `activePlayers[userId] == nil` → clears `playerState[userId] = nil`. No token or identity check is needed because no activation tables were populated.

6. **Fresh rejoin is possible after cleanup**: After D-21 clears `playerState = nil`, a subsequent `loadPlayer` for the same userId on the same server proceeds normally. `playerState` is nil → D-22 guard passes → fresh acquisition starts with no residue from the failed attempt.

7. **Old failed load cannot interfere with a newer load's state**: The D-22 guard blocks any T_B load while `playerState[userId] == "failed"` (non-"loading" non-nil → T_B kicked immediately without entering the wait loop). T_B cannot reach `playerState = "loading"` until D-21 clears "failed" to nil. D-21 for "failed" state checks `playerState == "failed"` before clearing; a subsequent load that has already set `playerState = "loading"` or "active" (unreachable while "failed" persists) would not match the check. The nil → "loading" → {"active"|"failed"} → nil lifecycle is linear; there is no reachable configuration in which stale cleanup clears a live load's state.

**Separation from module-initialization failure:** This is a per-player failure at §5.2, occurring after `playerState = "loading"` has already been set. It is distinct from module-initialization failure (JOB_ID generation at module load), which is handled before any handler is registered by raising an explicit `error()` that stops the requiring Script entirely. The two failure modes have different scopes and different cleanup paths and must not be conflated.

**Architecture gap:** Revision 18 does not specify a pcall around `GenerateGUID` at §5.2 or any cleanup path on error. Architecture.md must specify the corrected failure path above before Stage 1.

**Alt 2 behaviour under concurrent loads:**

With Alt 2, if two `loadPlayer` invocations somehow reach the acquisition callback despite D-22 (a bug):

- T_1 writes `_session.token = T_1_token, jobId = JOB_ID`. T_1 activates.
- T_2 runs callback: `sess.token = T_1_token ≠ T_2_token` → first condition fails → nil → T_2 fails to acquire → player kicked.

Both invocations share the same `JOB_ID` (same server), but the token mismatch correctly rejects T_2. Alt 2 does not weaken this behaviour.

#### Probabilistic or structural?

Alt 2 reduces the effective attack surface. It does **not** provide a mathematical structural guarantee:

- If a different server collides on `token` only: **rejected** (jobId differs). This is the deterministic test scenario — Scenario B passes.
- If a different server collides on BOTH `token` AND `JOB_ID` simultaneously: **not rejected** — both conditions pass. This requires two independent GenerateGUID calls to return the same value simultaneously, with probability 2^-244 per pair.

Alt 2 converts BT-07a Scenario B from an "unreachable in practice" annotation into a passing deterministic test. The overall correctness guarantee remains probabilistic (GenerateGUID), but the specific scenario of cross-server token injection is structurally handled without relying on GUID uniqueness.

#### DataStore schema

No change. `_session.jobId` already exists (§2 schema). Records written before this change have no `jobId` (or `jobId = nil`). The check `sess.jobId == JOB_ID` on such a record returns `nil == JOB_ID` → false → not an idempotent retry → acquisition proceeds by TTL check. This is correct: a record without a known server identity is not safely retryable.

#### Complexity

Minimal. Two targeted changes:

1. §3: JOB_ID startup generation uses `GenerateGUID` fallback instead of `math.random`.
2. §5.3: `ourRetry` condition adds `and sess.jobId == JOB_ID`.

---

### Alternative 3: Separate acquisition-request identity

**Core idea:** Generate a per-`loadPlayer` RID (distinct from the session fencing token). Write both to DataStore. The idempotent-retry check becomes `sess.token == token AND sess.requestId == RID`.

**How RID differs from JOB_ID:** RID changes per `loadPlayer` call; JOB_ID changes per server startup. RID provides per-invocation granularity — even two concurrent loads of different players on the same server use different RIDs.

**DataStore schema:** `_session.requestId` is a new field. Existing records (from before this change) have no `requestId`. The check `sess.requestId == RID` on such a record returns `nil == RID` → false → not treated as an idempotent retry → acquisition proceeds by TTL check. No data loss, but write-ack-lost retry safety for sessions written before the schema change is removed at deploy time.

**Retry safety concern:** In Alt 3, `RID` identifies a specific `loadPlayer` invocation. A legitimate retry within the same invocation sees the same `RID` → passes. A new `loadPlayer` call for the same player (after a disconnect-and-rejoin, or after a failed load clears the state) generates a new `RID`. If the previous invocation's write somehow survived (the scenario that idempotent retry handles), the new invocation would see `sess.requestId ~= RID` → not an idempotent retry → attempts a fresh acquisition. The existing session (with the old RID) is live and not expired → returns nil → new load fails → player kicked. This is a regression compared to Alt 2, which correctly handles the write-ack-lost scenario across all subsequent loads from the same server.

**Value over Alt 2:** Marginal. Alt 2's compound check (`token + JOB_ID`) already provides ~2^-244 effective probability for a collision that bypasses the check. Per-invocation granularity of RID provides no practical improvement at that probability level.

**Verdict:** Not recommended. Schema migration risk, retry safety regression, and no meaningful collision-probability improvement justify the added complexity.

---

## 6. Recommendation

**Recommended option: Alternative 2 — Token + JOB_ID compound check.**

Reasoning:

1. **Deterministic Scenario B rejection.** Cross-server token injection is structurally rejected when JOB_IDs differ. BT-07a Scenario B becomes a passing deterministic test rather than an annotated unreachable case.

2. **Probabilistic guarantee accurately stated.** The overall ownership invariant remains probabilistic (requires collision on BOTH a 122-bit token AND a 122-bit server identity, independently generated). This is 2^-244 per pair — negligible. The proposal does not claim a mathematical structural guarantee.

3. **JOB_ID and token remain distinct by scope.** JOB_ID identifies the server instance; token identifies the acquisition attempt. The compound check verifies both: "this server ran the acquisition attempt that wrote this record." The two components are complementary, not redundant.

4. **No schema change.** `_session.jobId` exists in Revision 18. No migration required. Pre-existing records without jobId are not treated as retryable — correct behaviour.

5. **Minimal implementation surface.** Two targeted changes (§3 JOB_ID fallback; §5.3 one condition). No new tables, no new DataStore fields, no migration.

6. **Studio works correctly.** With `GenerateGUID` as the JOB_ID fallback, each Studio session gets a unique identity. The compound check is as effective in Studio as in production.

7. **Concurrent load defence preserved.** Different `loadPlayer` invocations on the same server produce different tokens. The token component of the compound check correctly rejects a concurrent second load even though they share the same `JOB_ID`.

8. **Future-proofing.** A weaker token source introduced by a future maintainer would still require a JOB_ID collision to produce dual activation. With Alt 1, a weaker token alone is sufficient.

9. **Startup failure handling required.** The JOB_ID `GenerateGUID` call at module load must be wrapped with a fail-closed protocol (see §5 Alt 2 analysis). This is an additional integration requirement that must be specified in architecture.md before Stage 1.

---

## 7. Revised §5.3 Pseudocode (Proposed)

> **This is a proposal. Architecture.md must not be modified without explicit authorization.**

Changes from the accepted §5.3:

- Idempotent-retry condition: `sess.token == token` → `sess.token == token and sess.jobId == JOB_ID`
- Comments corrected: `JOB_ID` identifies the server instance; `token` identifies the acquisition attempt. The compound check verifies both.

```lua
callback(current):
    now = os.time()

    if current ~= nil and current._session ~= nil then
        sess = current._session
        sessionExpired = (now - (sess.since or 0)) >= LOCK_TTL
        sessionReleased = sess.released == true

        if not sessionExpired and not sessionReleased then
            -- Session is live. Only allow if:
            --   sess.token == token  : this acquisition attempt wrote the record
            --   sess.jobId == JOB_ID : this server instance wrote the record
            -- Both must match for an idempotent retry (write succeeded, ack lost).
            -- token identifies the acquisition attempt (per loadPlayer call).
            -- JOB_ID identifies the server process (shared by all loadPlayer calls).
            if sess.token == token and sess.jobId == JOB_ID then
                -- Idempotent retry: this server's acquisition attempt previously
                -- wrote this record and the acknowledgement was lost. Re-write.
                -- No-op for DataStore state.
                -- (fall through to write below)
            else
                -- Token or server identity does not match. Session is held by a
                -- different server, a different acquisition attempt, or both.
                -- Either way, abort.
                return nil
            end
        end
    end

    -- Reaching here: no session, released, TTL expired, or idempotent retry.
    newRecord = {}
    if current ~= nil then
        for k, v in current do
            if k ~= "_session" then newRecord[k] = v end
        end
    end
    newRecord._session = { jobId = JOB_ID, token = token, since = now, released = false }
    return newRecord
```

Additionally, **§3 JOB_ID generation** must be updated (proposed):

```lua
-- Proposed §3 JOB_ID generation (proposal only — not yet authorised):
-- JOB_ID identifies this server process. Set once at module load, before any
-- PlayerAdded fires. Stable for the lifetime of the server. Shared by all
-- loadPlayer calls on this server. Never regenerated per player or per retry.
local JOB_ID = game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)
-- If this call errors, the module must not register PlayerAdded or any handler.
-- See startup failure handling in §5 Alt 2 analysis.
```

---

## 8. Sections and Tests Requiring Revision

### Architecture sections (architecture.md)

| Section | Current text affected | Required change |
|---|---|---|
| §3 — JOB_ID generation | `pcall` with `math.random` fallback | Replace fallback with `HttpService:GenerateGUID(false)`; add startup fail-closed protocol |
| §3 — JOB_ID definition | No existing scope definition | Add: JOB_ID is a module-level constant; one per server process; shared by all loadPlayer calls; never regenerated |
| §5.3 — Callback logic | `if sess.token == token` | Change to `if sess.token == token and sess.jobId == JOB_ID` |
| §5.3 — Comment | "Idempotent retry: our write succeeded but the ack was lost." | Update: name both conditions; clarify token = acquisition attempt, JOB_ID = server instance |
| §5.4 — Verification table | Row: `result._session.token == token` = "Acquisition confirmed" | No change to outer check; add note that callback already enforced compound condition |
| §15 Risk 3 | Downgraded note | Add: JOB_ID fallback also uses GenerateGUID; both required; startup failure protocol needed |

### Tests (test-results.md, to be updated in Stage 8)

| Test | Required change |
|---|---|
| BT-07a Scenario A | Update setup: `sess.jobId == JOB_ID` (same server) AND `sess.token == token` (same invocation) both pass. Verify no duplicate activation. |
| BT-07a Scenario B | Update expected result: `sess.jobId = "SERVER_A" ~= "SERVER_B" = JOB_ID` → returns nil → Server B does not activate. Test now passes deterministically. |
| BT-07b | Add assertion: `S1.JOB_ID ~= S2.JOB_ID` (each Studio session has unique JOB_ID via `GenerateGUID` fallback). |
| RP-T-01 | Add: verify JOB_ID is generated at module load (not per `loadPlayer` call); verify same JOB_ID used across all acquisition callbacks in the same process. |

### Replacement implementation plan (replacement-implementation-plan.md)

| Section | Required change if Alt 2 is approved |
|---|---|
| UDQ-3 "Required fix" | Add JOB_ID generation change alongside token-generation change; note both are Stage 1 requirements |
| BT-07a Scenario B | Update expected result from "architecture gap" to "returns nil; Server B does not activate" |
| BT-07a — Classification | Change from "architecture clarification required" to "Critical; must pass before Stage 2" |

---

## 9. Summary

| | Alt 1 (current) | Alt 2 (recommended) | Alt 3 |
|---|---|---|---|
| Prevents Scenario B deterministically | No | Yes (when JOB_IDs differ) | Yes |
| Overall guarantee type | Probabilistic (2^-122) | Probabilistic (2^-244); Scenario B structurally rejected | Probabilistic (2^-244) |
| Studio JOB_ID fix needed | No (but already required by UDQ-3) | Yes (same fix as UDQ-3) | Yes |
| Schema change | None | None | Yes (`requestId` field) |
| Complexity | None | Minimal (2 changes) | Moderate |
| Startup failure handling needed | No | Yes (fail-closed JOB_ID init) | Yes |
| Concurrent same-server loads handled | Yes (via token mismatch) | Yes (via token mismatch; JOB_ID match is irrelevant) | Yes |
| BT-07a Scenario B testable as passing | No | Yes | Yes |
| Recommendation | Acceptable if documented as probabilistic | **Recommended** | Not recommended |

**This proposal requires independent review and explicit authorization before any changes are made to architecture.md, test-results.md, or replacement-implementation-plan.md.**
