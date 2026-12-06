# TEST RESULTS — Cash Empire Tycoon

**Branch:** feature/production-readiness-fixes  
**Date:** 2026-12-06  
**Executed by:** Claude (automated + local)

---

## 1. Lune Unit Tests — DataManagerCore.lua

**Method:** `lune run RobloxTycoon/_unit_tests/run_all.luau`  
**Environment:** Lune 0.11.1, Windows 11, local filesystem  
**Roblox globals required:** None (DataManagerCore is pure Luau)

### Results

| Suite | Test ID | Description | Result |
|-------|---------|-------------|--------|
| deepCopy | DC-01 | Primitive mutated original does not affect copy | PASS |
| deepCopy | DC-02 | Root tables are distinct | PASS |
| deepCopy | DC-03 | Nested table value unaffected by original mutation | PASS |
| deepCopy | DC-04 | Nested table references are distinct | PASS |
| deepCopy | DC-05a | original.Cash unaffected by copy mutation | PASS |
| deepCopy | DC-05b | original.Sub.Val unaffected by copy mutation | PASS |
| deepCopy | DC-06 | 3-level — innermost value unaffected | PASS |
| deepCopy | DC-07 | 3-level — innermost tables distinct | PASS |
| deepCopy | DC-08 | 3-level — mid-level tables distinct | PASS |
| deepCopy | DC-09 | 3-level — top-level tables distinct | PASS |
| deepCopy | DC-10 | Empty table copies to table (not nil) | PASS |
| deepCopy | DC-11 | Array element unaffected by original mutation | PASS |
| deepCopy | DC-12 | Boolean false value preserved | PASS |
| deepCopy | DC-13a | DEFAULT_DATA shape — Gamepasses.VIP not aliased | PASS |
| deepCopy | DC-13b | DEFAULT_DATA shape — UnlockedUpgrades not aliased | PASS |
| makeDefaultData | MD-01 | Cash == 0 | PASS |
| makeDefaultData | MD-02 | TotalEarned == 0 | PASS |
| makeDefaultData | MD-03 | PrestigeLevel == 0 | PASS |
| makeDefaultData | MD-04 | PrestigeMultiplier == 1 | PASS |
| makeDefaultData | MD-05 | StarterPackClaimed == false | PASS |
| makeDefaultData | MD-06 | GroupBonusClaimed == false | PASS |
| makeDefaultData | MD-07 | Gamepasses.VIP == false | PASS |
| makeDefaultData | MD-08 | Gamepasses.AutoCollect == false | PASS |
| makeDefaultData | MD-09 | Gamepasses.StarterPack == false | PASS |
| makeDefaultData | MD-10 | Gamepasses.DoublePrestige == false | PASS |
| makeDefaultData | MD-11 | UnlockedUpgrades is a table | PASS |
| makeDefaultData | MD-12 | RedeemedCodes is a table | PASS |
| makeDefaultData | MD-13 | Gamepasses is a table | PASS |
| makeDefaultData | MD-13a | PendingCash == 0 (new field) | PASS |
| makeDefaultData | MD-13b | ProcessedReceipts is a table (new field) | PASS |
| makeDefaultData | MD-14 | UnlockedUpgrades is empty | PASS |
| makeDefaultData | MD-15 | Successive calls return distinct tables | PASS |
| makeDefaultData | MD-16a | d4.Cash unaffected by d3 mutation | PASS |
| makeDefaultData | MD-16b | d4.Gamepasses.VIP unaffected by d3 mutation | PASS |
| makeDefaultData | MD-17 | Gamepasses tables are distinct across calls | PASS |
| makeDefaultData | MD-18 | _session is not present in default data | PASS |
| makeDefaultData | MD-19 | No unexpected top-level keys (PendingCash + ProcessedReceipts now expected) | PASS |
| mergeWithDefaults | MW-01 | Saved Cash overrides default of 0 | PASS |
| mergeWithDefaults | MW-02 | TotalEarned absent from saved — filled from defaults | PASS |
| mergeWithDefaults | MW-03a | Cash defaulted (empty saved) | PASS |
| mergeWithDefaults | MW-03b | PrestigeMultiplier defaulted (empty saved) | PASS |
| mergeWithDefaults | MW-03c | Gamepasses.VIP defaulted (empty saved) | PASS |
| mergeWithDefaults | MW-04 | Gamepasses.VIP saved true overrides false default | PASS |
| mergeWithDefaults | MW-05 | Gamepasses.AutoCollect keeps false default when only VIP saved | PASS |
| mergeWithDefaults | MW-06a | Gamepasses.VIP default preserved when Gamepasses absent from saved | PASS |
| mergeWithDefaults | MW-06b | Gamepasses.DoublePrestige default preserved when Gamepasses absent | PASS |
| mergeWithDefaults | MW-07 | Unknown key from savedData is preserved | PASS |
| mergeWithDefaults | MW-08a | Result is not same object as savedData | PASS |
| mergeWithDefaults | MW-08b | Post-merge mutation of savedData does not affect result | PASS |
| mergeWithDefaults | MW-09 | result.Gamepasses is not same object as savedData.Gamepasses | PASS |
| mergeWithDefaults | MW-10a | _session stripped from merged result | PASS |
| mergeWithDefaults | MW-10b | Cash still present after _session stripping | PASS |
| mergeWithDefaults | MW-11 | _session empty table still stripped | PASS |
| mergeWithDefaults | MW-12a | Cash from saved | PASS |
| mergeWithDefaults | MW-12b | TotalEarned from saved | PASS |
| mergeWithDefaults | MW-12c | PrestigeMultiplier from saved | PASS |
| mergeWithDefaults | MW-12d | Gamepasses.VIP from saved | PASS |
| mergeWithDefaults | MW-12e | Gamepasses.AutoCollect from saved | PASS |
| mergeWithDefaults | MW-13a | TotalEarned filled from defaults (generic mechanism) | PASS |
| mergeWithDefaults | MW-13b | Gamepasses.AutoCollect filled from defaults (generic mechanism) | PASS |
| mergeWithDefaults | MW-13c | PrestigeMultiplier filled from defaults (generic mechanism) | PASS |
| mergeWithDefaults | MW-14a | Boolean false in savedData not treated as nil | PASS |
| mergeWithDefaults | MW-14b | Gamepasses.VIP = false in savedData preserved | PASS |

| receiptProcessor | RP-01a | First save succeeds — result = granted | PASS |
| receiptProcessor | RP-01b | grantFn called exactly once | PASS |
| receiptProcessor | RP-01c | Receipt recorded in data | PASS |
| receiptProcessor | RP-02a | First save fails — result = not_yet | PASS |
| receiptProcessor | RP-02b | grantFn still called once | PASS |
| receiptProcessor | RP-02c | Receipt in memory despite failed save | PASS |
| receiptProcessor | RP-03a | Retry save success → granted | PASS |
| receiptProcessor | RP-03b | grantFn NOT called again on retry | PASS |
| receiptProcessor | RP-04a | Second retry not_yet when save fails | PASS |
| receiptProcessor | RP-04b | Third retry granted when save succeeds | PASS |
| receiptProcessor | RP-04c | grantFn called exactly once across retries | PASS |
| receiptProcessor | RP-05a | Already-recorded receipt → granted | PASS |
| receiptProcessor | RP-05b | grantFn NOT called for known receipt | PASS |
| receiptProcessor | RP-06a | Two receipts: G succeeds independently | PASS |
| receiptProcessor | RP-06b | Two receipts: F retry also succeeds | PASS |
| receiptProcessor | RP-06c | Total grants across both receipts = 2 | PASS |
| receiptProcessor | RP-07a-1 | Cross-session, failed save: new session result = granted | PASS |
| receiptProcessor | RP-07a-2 | Cross-session, failed save: re-grant fires (reward lost) | PASS |
| receiptProcessor | RP-07a-3 | Cross-session, failed save: total grants = 2 across sessions | PASS |
| receiptProcessor | RP-07b-1 | Cross-session, succeeded save: new session result = granted | PASS |
| receiptProcessor | RP-07b-2 | Cross-session, succeeded save: no re-grant | PASS |
| receiptProcessor | RP-07c-1 | Cross-session, autosave captured in-memory data: result = granted | PASS |
| receiptProcessor | RP-07c-2 | Cross-session, autosave: no re-grant (receipt durable via autosave) | PASS |
| receiptProcessor | RP-07c-3 | Cross-session, autosave: cash value survived | PASS |
| receiptProcessor | RP-08a | Post-resetState acknowledged without save | PASS |
| receiptProcessor | RP-08b | grantFn not called post-resetState | PASS |

**TOTAL: 89/89 PASS**

Note: receiptProcessor tests validate the state machine against a simulated persistence boundary (in-process Lua table). They do not validate real Roblox DataStore behaviour. Studio validation remains separate.

---

## 2. Studio Automation Tests — Stage 1

**Method:** `.\scripts\test-studio.ps1 -PlaceId <id> -UniverseId <id>`  
**Environment:** Roblox Studio (requires published test experience)  
**Status: BLOCKED**

| Test ID | Description | Assertions | Status | Blocker |
|---------|-------------|------------|--------|---------|
| T-stage1-01 | DataStore session acquisition, module-init | 15 | BLOCKED | Requires published place with DataStore API enabled |
| RP-T-11 | deepCopy source integrity (DataManagerCore) + logic | 25 | BLOCKED | Same |
| T-guid-failure | Error module isolation | 4 | BLOCKED | Same |

**Required user action:** Create a private Roblox test experience, enable API Services, publish, then run:
```
.\scripts\test-studio.ps1 -PlaceId <your-test-place-id> -UniverseId <your-universe-id>
```

---

## 3. Manual Integration Tests

**Status: NOT TESTED — requires Studio with published place**

| Test ID | Description | Status |
|---------|-------------|--------|
| IT-01 | Solo playtest: join → collect income → purchase upgrades → rebirth | NOT TESTED |
| IT-02 | Solo playtest: redeem promo code LAUNCH100 → verify cash credited | NOT TESTED |
| IT-03 | Solo playtest: claim playtime gift at 60s mark | NOT TESTED |
| IT-04 | Solo playtest: disconnect mid-session → rejoin → verify Cash + PendingCash restored | NOT TESTED |
| IT-05 | ProcessReceipt: purchase developer product (when IDs configured) → verify no double-grant on retry | NOT TESTED |
| IT-06 | Gamepass: purchase VIP → RefreshGamepasses → verify income multiplier applied | NOT TESTED |

---

## 4. Multiplayer Tests

**Status: NOT TESTED — requires two clients**

| Test ID | Description | Status |
|---------|-------------|--------|
| MP-01 | Two players join simultaneously — no session collision | NOT TESTED |
| MP-02 | Player disconnects during autosave in-flight | NOT TESTED |
| MP-03 | BindToClose: server shutdown saves all players within 25s | NOT TESTED |
| MP-04 | Player B cannot purchase on Player A's plot | NOT TESTED |

---

## Summary

| Category | Tests | Passed | Failed | Blocked | Not Tested |
|----------|-------|--------|--------|---------|-----------|
| Lune unit tests | 89 | 89 | 0 | 0 | 0 |
| Studio DataStore tests | 44 | 0 | 0 | 44 | 0 |
| Manual integration | 6 | 0 | 0 | 0 | 6 |
| Multiplayer | 4 | 0 | 0 | 0 | 4 |
| **TOTAL** | **143** | **89** | **0** | **44** | **10** |
