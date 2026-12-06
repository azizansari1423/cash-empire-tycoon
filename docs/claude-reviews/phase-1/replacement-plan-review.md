# Independent Final Review — Phase 1 Replacement Implementation Plan

**Reviewer:** Claude Sonnet 4.6 (independent session, no prior involvement in plan authorship)
**Date:** 2026-11-25
**Specification reviewed:** Revision 18 architecture (accepted)
**Documents reviewed:**
- `docs/claude-reviews/phase-1/replacement-implementation-plan.md`
- `docs/claude-reviews/phase-1/architecture.md` (Revision 18)
- `docs/claude-reviews/phase-1/implementation-report.md`
- `docs/claude-reviews/phase-1/test-results.md`
- `docs/claude-reviews/phase-1/idempotency-gap-proposal.md`

**Note:** All findings are design-level analysis. No runtime tests have been executed. No application source code, architecture document, test-results document, or replacement plan has been modified by this review.

---

## Finding Resolution Status (updated 2026-11-25)

| Finding | Status | Notes |
|---|---|---|
| C-1 | **RESOLVED** | JOB_ID constants block updated to `HttpService:GenerateGUID(false)` Studio fallback. Plan and UDQ-3 now consistent. |
| C-2 | **RESOLVED** | All T-37–T-40 misreferences corrected in Stage 2, 3, 4, 5 and V-1, V-2, V-3, V-4, V-6, V-8. Verified against test-results.md. |
| C-3 | **DECISION REQUIRED** | §5.3 Idempotency Decision Record added to plan. Authorization Gate updated with item 4. Alt 1 / Alt 2 selection pending explicit written authorization. Stage 2 blocked until decision is recorded. |
| H-1 | **RESOLVED** | Stage 2 item 3 updated with UDQ-3 failure-path cross-reference. |
| H-2 | **RESOLVED** | Stage 5 regression tests: T-42 drain-timeout reference replaced with RP-T-08. T-42 retained for its actual coverage ("abandoned" state guard). |
| H-3 | **RESOLVED** | `disconnectSave` description updated with explicit note that §6.3 Steps 1–5 do not apply. |
| M-1 | **RESOLVED** | V-4 test IDs corrected: T-32, T-34, RP-T-09 (D-23) and T-37, T-38, T-39 (D-24). |
| M-2 | **RESOLVED** | Architecture §3 amended (2026-11-25): "weaker but sufficient" and "pcall can be retained" language removed; replaced with explicit no-pcall/no-fallback statement and UDQ-3 failure-path cross-reference. §15 Risk 3 final sentence updated to match. Stage 1 prerequisite met. |
| M-3 | **RESOLVED** | RP-T-13 added to `test-results.md` and to plan RP-T series. Traceability matrix updated (row 29). Severity reclassified from Medium to High (see §8 investigation note). |
| M-4 | **RESOLVED** | V-6 test IDs corrected: RP-T-08, DT-1, DT-4, DT-6. |
| L-1 | Unresolved — architecture documentation gap only; plan is correct | No plan correction required. |
| L-2 | Unresolved — clarifying note recommended but not blocking | No plan correction required. |
| L-3 | Unresolved — test enhancement recommended but not blocking | No plan correction required. |

---

## §8 Investigation: M-2 / M-3 Discrepancy

**Finding:** The user identified a potential discrepancy: the Final Implementation Readiness Assessment references "M-2," while the Missing Test Cases table references "M-3" for the `GenerateGUID` failure gap.

**Investigation result: M-2 and M-3 are distinct findings. There is no naming error.**

**M-2 — Architecture §3 token fallback conflict (Medium, Stage 1 prerequisite — RESOLVED 2026-11-25):**

M-2 was "Architecture §3 token fallback still active — plan proposes stricter requirements without resolving the conflict." Architecture §3 of the accepted Revision 18 described the token-generation fallback as "weaker but sufficient" and §15 Risk 3 stated "the defensive `pcall` can be retained at no cost." UDQ-3 in the plan required the fallback to be removed entirely. These two documents conflicted. M-2 flagged that this conflict must be resolved before Stage 1. **Resolved:** Architecture §3 amended (2026-11-25) — "weaker but sufficient" and "pcall can be retained" language removed; replaced with an explicit no-pcall / no-fallback statement and cross-reference to the UDQ-3 failure protocol. §15 Risk 3 final sentence updated to match. The amendment was accepted as the smallest change that eliminates the conflict without changing runtime behavior (the fallback never executed in practice). Full analysis in the companion task document for this session.

**M-3 — Missing test for `GenerateGUID` failure path (now reclassified to High):**

M-3 is "No dedicated test for `GenerateGUID` failure at §5.2." This is a test-coverage gap: there was no test verifying the 7-step failure protocol defined in UDQ-3. The proposed test is RP-T-13. This is a test-gap finding, not a document conflict.

**The Final Readiness Assessment correctly references M-2** (architecture conflict must be resolved before Stage 1) and separately calls out RP-T-13 (the test from M-3 that must be added before Stage 1). They are referenced separately because they represent different types of remediation: a document decision vs. a new test entry.

**One actual inconsistency corrected:** The Missing Test Cases table classified the M-3 gap as "High" severity, while the M-3 finding section header placed it under "Medium-Severity Findings" and Correction 7 said "Correction 7 (Medium — M-3)." The correct severity is **High**: a "loading" slot that never clears permanently breaks all future loads for the userId on that server process. M-3 is reclassified to High in this document and the finding heading is updated below.

---

## Executive Verdict

**APPROVE WITH CONDITIONS**

The underlying Revision 18 design is architecturally sound. The plan correctly identifies all major defects in b05aa20 and addresses them in stages. The correctness-critical invariants (single-key fencing, immutable snapshots, dual identity checks, two-phase observer wait, D-20 drain-timeout preservation) are all correctly specified.

After the corrections applied in this session and the architecture §3 amendment (2026-11-25), all critical and high findings are resolved. One decision (C-3: §5.3 Alt 1 vs. Alt 2) remains outstanding before Stage 2 may begin.

**Stage 1 may proceed.** M-2's architecture §3 conflict is resolved — the amendment removes the conflicting "sufficient" and "can be retained" language and aligns §3 with UDQ-3. Constants block (C-1) and §15 Risk 3 are also consistent.
**Stage 2 is blocked** until C-3's §5.3 idempotency architecture decision (Alt 1 or Alt 2) is recorded in writing by an authorized reviewer.

---

## Critical Findings (Blocking — must be corrected before Stage 2)

---

### C-1: Constants block JOB_ID fallback contradicts UDQ-3

**Location:** `replacement-implementation-plan.md` — Constants block

**Evidence:**

The constants block defines:
```lua
local JOB_ID = game.JobId ~= "" and game.JobId or ("studio_" .. tostring(math.random(1e9)))
```

UDQ-3 (same document) states:
> "Required fix: Call `HttpService:GenerateGUID(false)` directly with no pcall and no fallback... A predictable random token breaks the token-uniqueness invariant, which is the sole correctness anchor for DataStore ownership."

UDQ-3 is classified "Implementation requirement — fallback must be collision-resistant before Stage 1 ships." The constants block contradicts this requirement by still defining the broken math.random JOB_ID fallback.

**Technical impact:** An implementer who reads the constants block first (a reasonable approach) will implement the collision-vulnerable JOB_ID. The collision analysis in UDQ-3 applies equally to JOB_ID: in Studio, `game.JobId = ""`, so the JOB_ID becomes `"studio_<math.random(1e9)>"`. With seed-based PRNG, two Studio sessions started within the same second produce the same `math.random` value and therefore the same JOB_ID. Under Alt 2 (the idempotency-gap-proposal recommendation), two Studio sessions would then pass the compound check `sess.token == token AND sess.jobId == JOB_ID` for each other's sessions if tokens also collide.

**Additional conflict:** JOB_ID in the constants block is used in the per-player token fallback in architecture §3: `tostring(math.random(1e15)) .. "_" .. JOB_ID`. Both sources of entropy in that fallback reduce to empty when `game.JobId = ""`. The constants block entropy is even weaker (`1e9` vs. `1e15`).

**Required correction:**
- If Alt 2 from `idempotency-gap-proposal.md` is authorized: replace the constants block JOB_ID with `HttpService:GenerateGUID(false)` (wrapped in pcall with explicit error on failure). Update UDQ-3 to reference the now-authorized architecture change.
- If Alt 1 stays (architecture §3 as-is): replace constants block with the exact expression from architecture §3. Add note: "This fallback is architecturally accepted (§3) but the idempotency gap proposal recommends changing it. Update when Alt 2 is authorized."
- Either way, the constants block and UDQ-3 must state the same requirement. Currently they conflict.

---

### C-2: Stage descriptions and verification scenarios cite T-37 through T-40 for the wrong requirements

**Location:** Stage 2, Stage 3, Stage 4, Stage 5 regression-tests paragraphs; Scenarios V-1, V-4

**Evidence — the actual definitions from `test-results.md`:**
- **T-37:** "Stale T_A PlayerRemoving when T_C is 'invalidated' (inFlightSaves=0) — D-24 guard fires"
- **T-38:** "Stale T_A PlayerRemoving when T_C is 'invalidated' (inFlightSaves>0) — D-24 guard fires"
- **T-39:** "T_C's own PlayerRemoving cleans up 'invalidated' state — D-24 does not over-reject"
- **T-40:** "Stale T_A PlayerRemoving when T_C is 'failed' — 'failed' cleanup remains identity-independent"

All four are under "R18-F6 'invalidated' cleanup identity guard (D-24)." None of them test D-22, save callbacks, refresh, or D-23. All four test §10.1 `disconnectPlayer`'s D-24 and "failed" state branches, and all four belong to Stage 5.

**Incorrect citations found:**

| Location in plan | Incorrect citation | What it claims to test | Correct test ID |
|---|---|---|---|
| Stage 2 regression tests | "T-37, T-38, T-39, T-40 (D-22 timelines)" | D-22 concurrent-load guard | RP-T-02, SS-1 through SS-5 |
| Stage 3 regression tests | "T-37 (T_A saving after T_B — callback returns nil)" | Save callback token mismatch | SR-T-03, BT-02 |
| Stage 3 regression tests | "T-39 (old autosave modifying newer state — dual identity check Step 2)" | §6.3 Step 2 identity check | RP-T-04 |
| Stage 4 regression tests | "T-38 (old refresh invalidating newer session)" | §7.2 refresh dual identity check | RP-T-06 |
| Stage 4 regression tests | "T-37 (T_A refresh completing after T_B active)" | §7.2 refresh dual identity check | RP-T-06, RP-T-07 |
| Stage 5 regression tests | "T-40 (stale PlayerRemoving cleanup — D-23 identity guard)" | D-23 active-session guard | RP-T-09 |
| Scenario V-1 | "Test IDs: T-37, BT-02" | §6.2 save callback token mismatch | SR-T-03, BT-02, RP-T-04 |
| Scenario V-4 | "Test IDs: T-40" | D-23 active-session identity guard | T-34, T-32, RP-T-09 |

**Technical impact:** An implementer verifying Stage 2 would run T-37–T-40 to validate D-22, receive passing results (since D-24 tests happen to pass independently), and believe D-22 is validated when no D-22 test has actually been run. Stage 3 save-callback correctness and Stage 4 refresh-identity correctness would similarly be verified with wrong tests. This is a systematic traceability failure that could allow critical correctness requirements (§6.3 Step 2, §7.2 dual identity, D-22) to reach Stage 8 without being tested.

**Note:** The traceability matrix rows are correctly mapped (T-37/T-38/T-39 correctly assigned to D-24 in the matrix). The error is specific to the stage descriptions and V-scenarios text.

**Required correction:** Update Stage 2, Stage 3, Stage 4, Stage 5 regression-tests paragraphs and Scenarios V-1, V-4 to use the correct test IDs per the table above.

---

### C-3: BT-07a Scenario B architecture gate is specified but not enforced in the Implementation Authorization Gate

**Location:** BT-07a Scenario B; Implementation Authorization Gate

**Evidence — plan BT-07a Scenario B:**
> "This must be resolved as an architecture clarification before Stage 2. Do not implement either option until the architecture review approves one."

**Evidence — Implementation Authorization Gate (3 conditions):**
1. Independent review of this plan.
2. Explicit written authorization to proceed.
3. Confirmation of UDQ-1 through UDQ-5 disposition before or during Stage 1.

The gate does not list "BT-07a Scenario B architecture clarification resolved" as a condition. UDQ-3 is in condition 3, but UDQ-3 addresses the per-player token fallback, not the §5.3 `ourRetry` check's scope. The §5.3 idempotency gap is a separate unresolved question documented in `idempotency-gap-proposal.md`.

**Technical impact:** As written, the gate allows Stage 2 to proceed after independent plan review and UDQ disposition, even though the §5.3 `ourRetry = (sess.token == token)` check's correctness boundary is unresolved. Stage 2 implements `loadPlayer` including the acquisition callback (§5.3). If Stage 2 is implemented before the §5.3 idempotency question is resolved, the implemented callback either has the architecture gap (token-only check) or an unauthorized change (compound check with jobId), with no clear decision recorded.

**Required correction:** Add a fourth condition to the Implementation Authorization Gate:

> "4. §5.3 idempotency-gap architecture decision (`idempotency-gap-proposal.md`) independently reviewed and one alternative (Alt 1 or Alt 2) explicitly approved in writing before Stage 2 begins. Stage 1 may proceed, but Stage 2 must not begin until this approval is on record. The acquisition callback (§5.3) cannot be implemented without knowing whether the `ourRetry` check requires `sess.jobId == JOB_ID`."

---

## High-Severity Findings

---

### H-1: `GenerateGUID` failure path not cross-referenced in Stage 2

**Location:** Stage 2, item 3 (Fencing token generation)

**Evidence:** Stage 2 specifies:
> "3. Fencing token generation (§5.2): `token = HttpService:GenerateGUID(false)` — called once, outside the callback, before callback construction."

UDQ-3 defines a 7-step failure protocol for when `GenerateGUID` raises. Stage 2 does not reference UDQ-3 for this case. An implementer reading only Stage 2 will implement token generation with no error handling. The resulting behavior — `loadPlayer` raises unhandled, `playerState[userId]` stays "loading" forever, all subsequent loads for this userId time out — is the exact architecture gap identified in `idempotency-gap-proposal.md` §5 D-22 section.

**Required correction:** Add to Stage 2 item 3: "If `GenerateGUID` raises, apply the UDQ-3 `GenerateGUID` failure protocol: set `playerState[userId] = "failed"`, kick the player, return nil. See UDQ-3 for the full 7-requirement failure path and its architectural rationale."

---

### H-2: Stage 5 regression tests use T-42 to cover drain-timeout `sessionTokens` preservation

**Location:** Stage 5 regression tests: "T-42 (drain-timeout premature cleanup — sessionTokens preserved; §6.3 Step 4 performs deferred cleanup)"

**Evidence from test-results.md:**
> "T-42: Stale T_A PlayerRemoving when T_C is 'abandoned' — `~= "active"` guard fires"

T-42 tests that `disconnectPlayer` returns immediately when `playerState == "abandoned"`. It does not test D-20 (sessionTokens preservation through drain-timeout) or §6.3 Step 4 (deferred cleanup after drain-timeout). The correct test for sessionTokens-preserved-through-drain-timeout is RP-T-08 (defined in the plan).

**Technical impact:** If T-42 is used to verify D-20, an implementer who clears `sessionTokens` in the drain-timeout path would still see T-42 pass (T-42 never exercises the §6.3 Step 2 identity check). The D-20 bug would be reintroduced silently.

**Required correction:** Replace "T-42 (drain-timeout premature cleanup...)" in Stage 5 regression tests with "RP-T-08 (sessionTokens preserved through drain-timeout; §6.3 Step 4 fires after last in-flight save)." T-42 should remain in Stage 5 for its actual coverage (stale PlayerRemoving in "abandoned" state — `~= "active"` guard).

---

### H-3: `disconnectSave` §6.3 Steps 1–5 scope ambiguity

**Location:** Stage 3 `disconnectSave` description

**Evidence — architecture §6.5 disconnectSave completion:**
```
inFlightSaves[userId] = 0   -- direct assignment (not math.max decrement)

if confirmedSessionLoss:
    playerState[userId] = "abandoned"
    invalidated[userId] = true
    return false

if not saveSucceeded:
    return false   -- playerState remains "disconnecting"

return true
```

The plan's Stage 3 says "Same callback structure and retry loop as savePlayer." This is true for the callback and retry, but `disconnectSave` does NOT apply §6.3 Steps 1–5. It uses a direct `inFlightSaves = 0` assignment (not `math.max(0, x - 1)`) and has no dual identity check (Steps 2–4 do not apply because `disconnectSave` runs only after drain when `inFlightSaves == 0`).

**Risk:** If an implementer applies §6.3 Steps 1–5 to `disconnectSave`, Step 4 (drain-timeout cleanup) would fire whenever `playerState == "abandoned"` after `confirmedSessionLoss`, causing `playerState = nil` prematurely inside `disconnectSave` while `disconnectPlayer` is still running. This corrupts the lifecycle.

**Required correction:** Add an explicit note to Stage 3 `disconnectSave`: "The §6.3 Steps 1–5 protocol applies to `savePlayer` only. `disconnectSave` uses a direct `inFlightSaves = 0` assignment and does not apply the dual identity check or drain-timeout cleanup steps."

---

## Medium-Severity Findings

---

### M-1: Scenario V-4 maps D-23 test to T-40

**Location:** Scenario V-4 — "Test IDs: T-40"

V-4 describes: "Stale PlayerRemoving cleaning up an active session — D-23 identity guard blocks T_B from being disconnected by T_A's stale PlayerRemoving."

T-40 tests: "failed" state's identity-independent cleanup (`activePlayers` is nil). T-40 is not a D-23 test. The D-23 guard tests are T-32 (stale PlayerRemoving disconnects newer active session — R17-F5 fix validation) and T-34 (normal disconnect not blocked by activePlayers guard), plus RP-T-09 from the RP-T series.

**Required correction:** Replace "Test IDs: T-40" in V-4 with "Test IDs: T-32, T-34, RP-T-09."

---

### M-2: Architecture §3 token fallback still active — plan proposes stricter requirements without resolving the conflict

**Location:** UDQ-3 "Required fix"; Architecture §3

Architecture §3 states:
> "The `pcall` is included as defensive programming only; the fallback `tostring(math.random(1e15)) .. "_" .. JOB_ID` is weaker but sufficient."

Plan UDQ-3 states:
> "Required fix: Call `HttpService:GenerateGUID(false)` directly with no pcall and no fallback."

The plan proposes stricter token-generation requirements than the accepted architecture. UDQ-3 is classified "Implementation requirement" but the architecture itself calls the fallback "sufficient." These two documents are in direct conflict. If UDQ-3 is to be enforced, architecture §3 must be updated to remove the fallback. If architecture §3 is authoritative, UDQ-3 cannot require removing it without explicit authorization.

**Required correction:** Explicitly state in UDQ-3: "Before Stage 1, architecture §3 must be revised to remove the fallback and the pcall. This is a required architecture change, not an implementation interpretation. It requires explicit architecture authorization separate from plan authorization."

---

### M-3 (reclassified to High): No dedicated test for `GenerateGUID` failure at §5.2

**Location:** RP-T series

The idempotency-gap-proposal.md §5 "Required corrected failure path" defines seven requirements for the §5.2 GUID failure case. UDQ-3 also specifies a 7-step protocol. Neither the existing RP-T series nor test-results.md contains a test for this specific path.

RP-T-01 covers "token generated once, outside callback, no closure mutation" but does not cover the failure case. T-30 covers ghost DataStore sessions (all load retries `ok=false`) but not the §5.2 pre-DataStore failure.

**Technical impact:** The §5.2 GUID failure leaves `playerState = "loading"` indefinitely in the unpatched architecture. If the corrected failure path is not tested, an implementation error (not wrapping `GenerateGUID` in pcall, or not setting "failed" on error) would not be caught.

**Required correction:** Add a new proposed test to the RP-T series:

**RP-T-13 (proposed):**
- Setup: Mock `HttpService:GenerateGUID` to raise on first call. Fire `PlayerAdded` for userId X.
- Precondition: `playerState[X] = nil` before the call.
- Expected: `playerState[X] = "failed"` (not "loading"). `loadedData[X] = nil`. `sessionTokens[X] = nil`. No `UpdateAsync` call issued. Player kicked. PlayerRemoving fires → D-21 cleanup → `playerState[X] = nil`. Subsequent `PlayerAdded` enters `loadPlayer` normally.
- Failure modes: `playerState[X] = "loading"` after the error (permanent slot block); or `playerState[X] = nil` immediately (slot vacated before D-21 cleanup, allowing race with concurrent load on same server).

---

### M-4: Scenario V-6 incorrect test IDs for drain-timeout D-20 coverage

**Location:** Scenario V-6 — "Test IDs: T-42, BT-03"

V-6 describes "Drain-timeout premature cleanup blocking rejoin" and the prevention via D-20 (`sessionTokens` preserved). T-42 tests "abandoned" state protected by `~= "active"` guard on stale PlayerRemoving — not D-20's sessionTokens preservation.

**Required correction:** Update V-6 "Test IDs" to: RP-T-08, DT-1, DT-4, DT-6.

---

## Low-Severity Findings

---

### L-1: `releaseSession` function signature inconsistency within architecture

Architecture §8.2 shows `releaseSession(userId)` (no token parameter) but architecture §10.1 calls `releaseSession(userId, token)` (with token parameter). The plan follows the §10.1 convention, which is the correct caller-facing specification. This is an architecture documentation gap, not a plan error.

**No plan correction required.** Document for architecture clarification only.

---

### L-2: Stage 5 `saveOk == false` path does not distinguish confirmed-loss vs. all-retries-exhausted state

When `disconnectSave` returns false due to `confirmedSessionLoss`, `playerState` is already "abandoned." When `disconnectSave` returns false due to all-retries-exhausted, `playerState` is "disconnecting." In both cases the plan clears all state to nil (correct per architecture §4). However, the plan does not note that the two false-return paths leave `playerState` in different states before Step 5 cleanup runs. Implementers who don't read architecture §6.5 carefully may be confused.

**No correction required.** A one-line clarifying note in Stage 5 would reduce implementation risk.

---

### L-3: Missing JOB_ID per-server stability test

No test verifies that JOB_ID is set once at module load and does not change across consecutive `loadPlayer` calls on the same server. BT-07b tests that two Studio sessions have different JOB_IDs, but doesn't verify JOB_ID is stable within a single server process (across N player loads in sequence).

**No plan correction required.** Consider adding a note to BT-07b setup to also assert that two consecutive `loadPlayer` calls on the same Studio session observe the same `JOB_ID`.

---

## Architecture Compliance Matrix

| Architecture Section | Plan Coverage | Assessment |
|---|---|---|
| §1 Single-DataStore design | Stage 1 | Correct |
| §2 On-disk record format | Stage 1 | Correct |
| §3 Token generation (GenerateGUID, no fallback) | Stage 2 + UDQ-3 | **Conflict: constants block vs. UDQ-3 (C-1). Architecture §3 says fallback "sufficient"; UDQ-3 says remove it. Unresolved (M-2).** |
| §4 State machine (all states and transitions) | Stages 2–5 | Correct |
| §5.1 D-22 concurrent-load guard | Stage 2 | Correct (test IDs wrong — C-2) |
| §5.2 Token generation (once, outside callback) | Stage 2 | Correct (failure path not cross-referenced — H-1) |
| §5.3 Acquisition callback (idempotent retry) | Stage 2 | §5.3 `ourRetry` scope unresolved (C-3) |
| §5.4 Acquisition verification (result-based, no closure flag) | Stage 2 | Correct |
| §5.5 Load retry loop | Stage 2 | Correct |
| §5.6 Post-acquisition checks + activation block | Stage 2 | Correct |
| §6.1 savePlayer guards + snapshot capture | Stage 3 | Correct |
| §6.2 Save callback (captured token + snapshot) | Stage 3 | Correct (test IDs wrong — C-2) |
| §6.3 Verification + Steps 1–5 (D-20 completion protocol) | Stage 3 | Correct |
| §6.5 disconnectSave (explicit token + snapshot) | Stage 3 | Correct (Steps 1–5 scope ambiguity — H-3) |
| §7.1 Refresh callback (captured token) | Stage 4 | Correct |
| §7.2 Dual identity check after UpdateAsync | Stage 4 | Correct (test IDs wrong — C-2) |
| §7.3 TTL-expiry dual identity check | Stage 4 | Correct |
| §7.4 Refresh loop | Stage 4 | Correct |
| §7.5 In-flight refresh at disconnect | Stage 4 | Covered indirectly via IW-4–IW-7 |
| §8.2 releaseSession (token-verified, early-break) | Stage 5 | Correct |
| §9 invalidated guard on getData | Implicit / SR-T-02 | Correct (no dedicated stage — acceptable) |
| §10.1 disconnectPlayer lifecycle | Stage 5 | Mostly correct (H-2 test mapping) |
| §10.1 D-21 terminal-state cleanup | Stage 5 | Correct |
| §10.1 D-23 active-session identity guard | Stage 5 | Correct (test IDs wrong — C-2, M-1) |
| §10.1 D-24 invalidated-state identity guard | Stage 5 | Correct (test IDs wrong — C-2) |
| §10.3 BindToClose with two-phase wait | Stage 6 | Correct |
| §15 Risks (1, 3, 8, 9) | UDQ-3, V-scenarios | Risk 9 TTL anchor correctly specified; Risk 3 downgraded correctly |

---

## Missing Test Cases

| Gap | Missing test | Severity |
|---|---|---|
| `GenerateGUID` failure at §5.2 (after `playerState = "loading"`) | No test exists; RP-T-13 proposed (see M-3) | High |
| §6.3 Step 1 must precede Step 2 (deadlock invariant) | No explicit ordering test; BT-03 covers in-flight accounting but not Step ordering | Medium |
| `disconnectSave` state guard (`playerState ~= "disconnecting"` → return false) | No test for the guard itself | Low |
| JOB_ID stable across N consecutive `loadPlayer` calls on same server | BT-07b only checks cross-session uniqueness | Low |
| `deepCopy(nil)` returns nil (not error) | RP-T-11 covers nested tables but not nil input | Low |
| D-22 non-yielding serialization boundary (cooperative scheduler, two concurrent waiters) | R16-T3 covers it; RP-T-02 does not explicitly verify the scheduling invariant | Medium |

---

## Exact Corrections Required

### Correction 1 (Blocking — C-1): Constants block JOB_ID fallback

**Document:** `replacement-implementation-plan.md`, Constants block

Resolve: constants block and UDQ-3 must state the same requirement. If Alt 2 is authorized, replace the JOB_ID line with a `GenerateGUID` call and update UDQ-3 accordingly. If Alt 1 is accepted, align the constants block with architecture §3 exactly and add a note that it updates when Alt 2 is authorized.

---

### Correction 2 (Blocking — C-2): Stage descriptions and V-scenarios test IDs

**Document:** `replacement-implementation-plan.md`

**Stage 2 regression tests:** Replace `T-37, T-38, T-39, T-40 (D-22 timelines)` with `RP-T-02, SS-1, SS-2, SS-3, SS-4, SS-5 (D-22 Option A timelines from test-results.md)`

**Stage 3 regression tests:** Replace `T-37 (T_A saving after T_B...)` with `SR-T-03, BT-02`; replace `T-39 (old autosave modifying newer state...)` with `RP-T-04`

**Stage 4 regression tests:** Replace `T-38 (old refresh invalidating newer session...)` with `RP-T-06`; replace `T-37 (T_A refresh completing after T_B active...)` with `RP-T-06, RP-T-07`

**Stage 5 regression tests:** Replace `T-40 (stale PlayerRemoving cleanup — D-23 identity guard)` with `RP-T-09, T-32, T-34`

**Scenario V-1:** Replace `Test IDs: T-37, BT-02` with `Test IDs: SR-T-03, BT-02, RP-T-04`

**Scenario V-4:** Replace `Test IDs: T-40` with `Test IDs: T-32, T-34, RP-T-09`

---

### Correction 3 (Blocking — C-3): Implementation Authorization Gate — §5.3 architecture decision gate

**Document:** `replacement-implementation-plan.md`, Implementation Authorization Gate

Add as item 4:
> "4. §5.3 idempotency-gap architecture decision (`idempotency-gap-proposal.md`) independently reviewed and one alternative (Alt 1 or Alt 2) explicitly approved in writing before Stage 2 begins. Stage 1 may proceed, but Stage 2 must not begin until this approval is on record."

---

### Correction 4 (High — H-1): Stage 2 token generation failure cross-reference

**Document:** `replacement-implementation-plan.md`, Stage 2, item 3

After `token = HttpService:GenerateGUID(false)`, add: "If `GenerateGUID` raises: handle per UDQ-3 `GenerateGUID` failure protocol — `playerState[userId] = "failed"`, kick player, return nil. Do not leave `playerState = "loading"`."

---

### Correction 5 (High — H-2): Stage 5 T-42 → RP-T-08 for drain-timeout coverage

**Document:** `replacement-implementation-plan.md`, Stage 5 regression tests

Replace: `T-42 (drain-timeout premature cleanup — sessionTokens preserved; §6.3 Step 4 performs deferred cleanup)`
With: `RP-T-08 (sessionTokens preserved through drain-timeout; §6.3 Step 4 fires after last in-flight save), T-42 (stale PlayerRemoving in "abandoned" state — §10.1 ~= "active" guard)`

---

### Correction 6 (High — H-3): Stage 3 disconnectSave §6.3 scope clarification

**Document:** `replacement-implementation-plan.md`, Stage 3 `disconnectSave` description

After "Same callback structure and retry loop as savePlayer," add: "Note: §6.3 Steps 1–5 apply to `savePlayer` only. `disconnectSave` uses `inFlightSaves[userId] = 0` (direct assignment, not `math.max` decrement) and does not apply the dual identity check (Step 2) or drain-timeout cleanup (Step 4). Those steps are unnecessary because `disconnectSave` runs only after drain (`inFlightSaves == 0`)."

---

### Correction 7 (Medium — M-3): Add RP-T-13 for `GenerateGUID` failure path

**Document:** `replacement-implementation-plan.md`, Proposed Replacement Tests section

Add RP-T-13 as defined in finding M-3 above. Add to the traceability matrix as covering Stage 2 UDQ-3 failure-path requirements.

---

## Final Implementation Readiness Assessment

### Stage 1 — DataStore Record and Token Foundation

**IMPLEMENTED — runtime validation outstanding.** All prerequisites resolved (C-1, M-2, F-audit-1, F-audit-2). Stage 1 preamble implemented 2026-11-25: `HttpService` reference added, constants block added, all 9 state tables declared. `deepCopy` was pre-existing and passes RP-T-11 static inspection. T-stage1-01 static inspection confirms module structure, single DataStore handle, and absence of `LockStore`. No runtime tests have been executed. Runtime validation in Roblox Studio is required before Stage 1 is fully complete per UDQ-4 ("Stage 1 is not complete until RP-T-11 passes"). See `test-results.md` Stage 1 Validation Record (2026-11-25) for findings and GUID initialization failure trade-off.

### Stage 2 — Load / Session Acquisition

**NOT READY.** Blocked by C-1, C-2, C-3, and H-1. Stage 2 implements the acquisition callback. Without knowing whether `ourRetry` requires `sess.jobId == JOB_ID`, the callback cannot be correctly specified. Without correct test IDs, Stage 2 cannot be independently verified after implementation.

### Stage 3 — Save / Ownership-Verified Snapshot

**NOT READY** until C-2, H-3, and Correction 7 (RP-T-13) are applied. The core design is sound.

### Stage 4 — Session Refresh

**NOT READY** until C-2 is applied. The core design is sound.

### Stage 5 — Disconnect Lifecycle

**NOT READY** until C-2, H-2, and M-1 are applied. The disconnect lifecycle design itself is correct and complete.

### Stages 6, 7, 8 — BindToClose, Integration, Tests

Ready pending upstream stage completions. Stage 8 must include RP-T-13 and update BT-07 as defined in the plan.

### Overall

The design is correct. The plan is not safe to implement in its current form due to systematic test-ID traceability errors that would leave critical correctness requirements unverified at their intended stages. All seven corrections above are concrete and targeted — none require redesign. After corrections are applied and independently re-reviewed, Stage 1 may begin, with Stage 2 additionally gated on the §5.3 architecture decision.
