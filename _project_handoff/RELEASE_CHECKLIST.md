# RELEASE CHECKLIST — Cash Empire Tycoon

**Branch:** feature/production-readiness-fixes  
**Prepared:** 2026-12-06  
**Target:** Production Roblox experience

Mark each item with [x] when confirmed. Do not publish until all mandatory items are checked.

---

## Pre-Publish Engineering (Mandatory)

- [x] All Critical defects resolved (B-M-03 idempotency, B-M-02 vault persistence)
- [x] All High defects resolved (B-SEC-01 rate limiters)
- [x] Lune unit tests 63/63 passing
- [x] `default.project.json` maps only production files — no test fixtures
- [x] `_Stage1Test_ErrorModule` absent from production mapping
- [x] `DataManagerCore.lua` present in `default.project.json`
- [x] `CashEmpireTycoon.rbxl` on disk is clean (matches last git commit)
- [x] `ProcessReceipt` assigned exactly once (ShopHandler.lua only)
- [x] All cash arithmetic server-side
- [x] DataStore keys versioned: `TycoonPlayerData_v1`, `TotalEarned_v1`

---

## Pre-Publish Studio Validation (Mandatory — Must Complete Before Publish)

- [ ] Studio DataStore tests executed: `.\scripts\test-studio.ps1 -PlaceId <id> -UniverseId <id>`
  - [ ] T-stage1-01: 15/15 PASS
  - [ ] RP-T-11: 25/25 PASS
  - [ ] T-guid-failure: 4/4 PASS
- [ ] Solo playtest completed:
  - [ ] Player can join and receive a plot
  - [ ] Income accumulates in vault (non-AutoCollect)
  - [ ] Collector pad flushes vault to Cash
  - [ ] Upgrade purchase deducts Cash and spawns visual
  - [ ] Rebirth resets Cash/upgrades, advances PrestigeMultiplier
  - [ ] Promo code LAUNCH100 credits +$2,500 (and cannot be redeemed twice)
  - [ ] Playtime gift claimable at 60-second mark
  - [ ] Player disconnect → rejoin → Cash and PendingCash both restored correctly
- [ ] Two-player test completed:
  - [ ] Player B cannot purchase on Player A's plot
  - [ ] Both players' data saves independently on disconnect

---

## Configuration (Mandatory Before Live Monetization)

- [ ] Developer Product IDs set in `ShopHandler.lua` DEVPRODUCT_IDS:
  - [ ] Cash10k product ID
  - [ ] Cash100k product ID
  - [ ] ServerBoost2x product ID
  - [ ] InstantRebirth product ID
- [ ] Developer Product IDs mirrored in `HUD.client.lua`
- [ ] `GROUP_ID` set in `TycoonManager.server.lua` (or confirmed `0` = disabled)
- [ ] Gamepass IDs in `ShopHandler.lua` confirmed correct for production experience

---

## Deployment Steps

1. [ ] `git status` — confirm only intended files modified
2. [ ] Close all Roblox Studio instances
3. [ ] `cd RobloxTycoon && rojo serve default.project.json` (port 34872)
4. [ ] Open Studio → connect Rojo plugin
5. [ ] Verify DataModel structure in Explorer:
   - [ ] ServerScriptService: MapBuilder, TycoonManager, LeaderboardServer, VehicleSystem
   - [ ] ServerStorage: UpgradeTable, PlayerDataManager, DataManagerCore, ShopHandler, DropperSystem
   - [ ] StarterPlayerScripts: HUD, ConveyorVisuals, SoundManager, PlaytimeGifts
   - [ ] NO test fixtures anywhere in DataModel
6. [ ] Run playtests in Studio (see Pre-Publish Studio Validation above)
7. [ ] File → Publish to Roblox (production experience only)
8. [ ] Monitor Studio output for: `[TycoonManager] Cash Empire Tycoon — Codes, Group Bonus, Server Boost ready.`
9. [ ] Test with live production account — verify DataStore reads/writes
10. [ ] Monitor for errors in first 30 minutes of live traffic

---

## Post-Deploy Monitoring

- [ ] No `[DataManager]` warn spam in production output log
- [ ] No `[DataManager] BindToClose: 25s deadline reached` messages
- [ ] Player data round-trips correctly (join → play → leave → rejoin → data intact)
- [ ] ProcessReceipt completing without `NotProcessedYet` loops
- [ ] Rate limiter not triggering for normal play (no silent drops for legitimate players)

---

## Rollback Procedure

If a critical issue is discovered after publish:

1. Roblox Creator Dashboard → Versions → Roll back to previous version
2. If DataStore data is corrupted:
   - Change DataStore key in `PlayerDataManager.lua` line 11: `"TycoonPlayerData_v1"` → `"TycoonPlayerData_v2"`
   - Publish the new version
   - Players start fresh on v2; v1 data is preserved but unused
3. Document the incident in `_project_handoff/IMPLEMENTATION_REPORT.md`

---

## Known Deferred Items (Not Blockers)

| Item | Severity | Decision |
|------|----------|---------|
| B-PERF-01: LeaderboardServer no pcall on SetAsync | Low | Deferred — leaderboard is non-critical |
| B-LOGIC-01: Playtime gift client UI reset on respawn | Medium (UI only) | Deferred — server prevents double-grant; UI cosmetic |
| Part count / streaming audit | Medium | Must verify before high-player-count launch |
| DropperSystem is a stub | Medium | Intentional — dropper income not yet implemented |
