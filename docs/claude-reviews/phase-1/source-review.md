# Phase 1 Source-Code Review — Cash Empire Tycoon

**Review date:** 2026-11-25
**Review branch:** `claude-review/phase-1`
**Architecture baseline:** Revision 18 (accepted)
**Reviewer:** Claude Sonnet 4.6 (independent, read-only)

---

## Scope and Method

This review inspects the **current working-tree source files** on branch `claude-review/phase-1`
against the accepted Revision 18 architecture. No runtime tests were executed; all findings are
proven or assessed from static source inspection.

**Files inspected:**

| File | Path | Lines |
|---|---|---|
| `PlayerDataManager.lua` | `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua` | 127 |
| `TycoonManager.server.lua` | `RobloxTycoon/src/ServerScripts/TycoonManager.server.lua` | 618 |
| `MapBuilder.server.lua` | `RobloxTycoon/src/ServerScripts/MapBuilder.server.lua` | 300 |
| `ShopHandler.lua` | `RobloxTycoon/src/ServerScripts/ShopHandler.lua` | 122 |
| `LeaderboardServer.server.lua` | `RobloxTycoon/src/ServerScripts/LeaderboardServer.server.lua` | 69 |
| `DropperSystem.lua` | `RobloxTycoon/src/ServerScripts/DropperSystem.lua` | 5 (stub) |

**Important context — branch topology:**

```
* 940520c (HEAD -> claude-review/phase-1)  [docs-only review branch]
...
* e02d67b docs(phase-1-review): add Claude review artifacts
| * b05aa20 feat(phase-1): safe data persistence   [separate branch]
|/
* 22a5bb9 Initial commit — Cash Empire Tycoon Roblox project
```

The `claude-review/phase-1` branch diverged from the **Initial Commit** (`22a5bb9`), not from
`b05aa20`. The working tree therefore contains the **original pre-b05aa20 implementation** — the
simple `GetAsync`/`SetAsync` module without session locking. The existing implementation report
(`implementation-report.md`) reviewed `b05aa20`, which is on a parallel branch. This source review
documents the actual current source against Revision 18.

---

## Critical-Area Summary

| Area | Architecture requirement | Current source status |
|---|---|---|
| DataStore loading — three-case distinction | New player / existing / error each handled separately | **ABSENT** — error and new player both write DEFAULT_DATA |
| Failed-load guard on saves | `loadFailed[userId]` blocks all saves after error | **ABSENT** — `savePlayer` guard only checks `if not data` |
| Session ownership (UpdateAsync + GUID) | `UpdateAsync` with fencing token for all writes | **ABSENT** — `SetAsync` with no ownership check |
| Session refresh | Periodic `UpdateAsync` to extend lock TTL | **ABSENT** |
| Disconnect — drain, final snapshot, session release | Multi-state lifecycle with drain loop | **ABSENT** — single `SetAsync` call on PlayerRemoving |
| D-23 / D-24 identity guards | Player-object checks in `disconnectPlayer` | **ABSENT** — no session system |
| Deferred §6.3 Step 4 cleanup | In-flight save completion tracking | **ABSENT** |
| BindToClose — concurrent saves with timeout | Parallel saves, 25 s deadline, timeout guard | **ABSENT** — sequential `SetAsync`, no timeout |
| MapBuilder readiness signal | `MapReady` BoolValue before TycoonManager handles players | **ABSENT** |
| Stale PlayerRemoving protection | State-machine guards D-23 and D-24 | **ABSENT** |

---

## Findings

### SR-001 · Critical — Failed DataStore load is indistinguishable from new player; default data is saved on error

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:39–63`

**Actual code:**
```lua
local success, data = pcall(function()
    return PlayerStore:GetAsync(userId)
end)

if success and data then
    -- ... merge into loadedData[userId]
else
    loadedData[userId] = deepCopy(DEFAULT_DATA)   -- line 59
end
```

The `else` branch fires for two distinct cases:
- `success == false` — DataStore threw an error (network timeout, budget exceeded, service outage).
- `success == true, data == nil` — legitimate new player; key does not exist yet.

Both cases write `deepCopy(DEFAULT_DATA)` to `loadedData[userId]`. After a DataStore error,
the player is indistinguishable from a brand-new player.

**Expected behaviour (architecture §5.4):** Three-case distinction is required:
1. `GetAsync` throws → `playerState = "failed"`, player kicked, no data written to `loadedData`.
2. `GetAsync` returns `nil` → new player, `deepCopy(DEFAULT_DATA)` is correct.
3. `GetAsync` returns a table → existing player, merge over defaults.

**Concrete failure scenario:**
> Player X has 50 hours of progress. A DataStore timeout fires during their join. `success = false`.
> `loadedData["X"] = deepCopy(DEFAULT_DATA)`. Player is assigned an empty plot and plays normally.
> On disconnect (or autosave at t+60s), `savePlayer` runs the guard `if not data then return end` —
> which does not trigger because `data == deepCopy(DEFAULT_DATA)`. `SetAsync` writes Cash=0,
> UnlockedUpgrades={} etc., permanently overwriting the player's real record.

**Status:** PROVEN FROM SOURCE.

---

### SR-002 · Critical — No session ownership; all writes use SetAsync; last-writer-wins

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:71`

**Actual code:**
```lua
local success, err = pcall(function()
    PlayerStore:SetAsync(userId, data)
end)
```

No `UpdateAsync`, no GUID/fencing token, no `_session` metadata in the DataStore record, no
ownership verification. Any server instance that has `loadedData[userId]` populated will write
unconditionally.

**Expected behaviour (architecture §5.3–§5.6):** All writes must go through `UpdateAsync` with a
pre-captured session token. The callback must verify `current._session.token == capturedToken`;
if the check fails, return `nil` (no write). This prevents a server that lost session ownership from
overwriting the acquiring server's data.

**Concrete failure scenario:**
> Player X is on Server A. A crashes and X reconnects to Server B. Server B acquires X's data via
> `GetAsync`. Server A's autosave loop fires (`task.wait(60)`) — `loadedData["X"]` is still
> populated from before the crash. `SetAsync` writes Server A's stale snapshot to the same key.
> Server B's data is silently overwritten. Progress from Server B's session is lost.

**Status:** PROVEN FROM SOURCE. No lock store, no GUID table, no token capture anywhere in the
127-line file.

---

### SR-003 · Critical — `savePlayer` does not block after a failed load; autosave also unprotected

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:65–77` (savePlayer), `104–113`
(autoSaveLoop), `115–118` (PlayerRemoving)

**Actual code (savePlayer guard):**
```lua
function PlayerDataManager.savePlayer(player)
    local userId = tostring(player.UserId)
    local data = loadedData[userId]
    if not data then return end   -- only guard: nil check
    ...
    PlayerStore:SetAsync(userId, data)
end
```

After SR-001 triggers, `loadedData[userId] = deepCopy(DEFAULT_DATA)` — not nil. The guard passes.
`SetAsync` overwrites real data with defaults.

The same savePlayer is called from:
- `autoSaveLoop` (line 108) — fires every 60 s for all current players, no load-state check.
- `PlayerRemoving` handler (line 116) — fires on disconnect.
- `BindToClose` (line 122) — fires on shutdown.

All three callers inherit the same gap.

**Expected behaviour (architecture §5.5):** A `loadFailed[userId]` flag must be set when `GetAsync`
throws. `savePlayer` and all callers must check `if loadFailed[userId] then return end` before
writing. This flag must persist for the player's entire session.

**Status:** PROVEN FROM SOURCE.

---

### SR-004 · Critical — BindToClose saves are sequential and have no timeout

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:120–124`

**Actual code:**
```lua
game:BindToClose(function()
    for _, player in ipairs(Players:GetPlayers()) do
        PlayerDataManager.savePlayer(player)   -- sequential; each call yields on SetAsync
    end
end)
```

`SetAsync` yields (network I/O). Saves execute one after another. Roblox permits BindToClose
handlers approximately 30 seconds before forcibly shutting down the server process. At one save
per second (a reasonable DataStore latency), a server with 20–30 players will have its last several
players' saves truncated.

**Expected behaviour (architecture §9):** Saves must run concurrently (`task.spawn` per player)
and tracked via a counter. An outer timeout (~25 s) must release the handler with a warning if
saves do not complete, rather than simply being cut off silently.

**Concrete failure scenario:**
> Server shuts down with 25 players. Sequential saves at ~1–2 s each exhaust the 30 s budget after
> approximately 15–25 players. Players 16–25 have their saves silently skipped; they lose their
> last session of progress. No warning is logged.

**Status:** PROVEN FROM SOURCE.

---

### SR-005 · High — Autosave uses SetAsync without ownership check

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:104–113`

**Actual code:**
```lua
local function autoSaveLoop()
    while true do
        task.wait(60)
        for _, player in ipairs(Players:GetPlayers()) do
            PlayerDataManager.savePlayer(player)   -- calls SetAsync unconditionally
        end
    end
end
```

`savePlayer` calls `SetAsync` with no ownership check. In a multi-server or crash-and-rejoin
scenario (SR-002), the autosave loop continues writing the cached `loadedData` snapshot to the
DataStore key regardless of whether this server still owns the session.

**Expected behaviour (architecture §6.3):** Autosave must call `UpdateAsync` with the per-player
captured token; the write callback must return `nil` if `current._session.token ~= capturedToken`.
On session loss (callback returns nil), `confirmedSessionLoss = true`, player state transitions to
`"invalidated"`, and the player is kicked.

**Status:** PROVEN FROM SOURCE. Downstream of SR-002 but independently documented because it
creates an additional write path with the same ownership gap.

---

### SR-006 · High — No session refresh; lock TTL would expire if a session system were added

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua` (entire file)

**Actual code:** No loop, timer, or `UpdateAsync` call refreshes any session-ownership record.

**Expected behaviour (architecture §7):** A periodic loop (LOCK_REFRESH = 20 s interval) must
call `UpdateAsync` on the player's key to extend `_session.since`, preventing another server from
treating the lock as stale (TTL = 60 s). The refresh callback must verify token ownership; a
failed match transitions the player to `"invalidated"`.

**Note:** SR-006 is a downstream consequence of SR-002 (there is no session to refresh). It is
recorded independently to ensure the refresh loop is explicitly implemented when SR-002 is fixed.

**Status:** PROVEN FROM SOURCE (absence confirmed).

---

### SR-007 · High — TycoonManager has no MapBuilder readiness check

**Files:**
- `RobloxTycoon/src/ServerScripts/TycoonManager.server.lua:574` (`workspace:FindFirstChild("Plots")`)
- `RobloxTycoon/src/ServerScripts/MapBuilder.server.lua:221–228` (destroys then rebuilds Plots)

**Actual code (MapBuilder.server.lua:221–228):**
```lua
local old = Workspace:FindFirstChild("Plots")
if old then old:Destroy() end
-- ... (synchronous build; no yields; no readiness signal)
for _, cfg in ipairs(PLOTS) do buildPlot(cfg, plotsFolder) end
-- final line: print("[MapBuilder] World ready.")   -- no BoolValue written
```

**Actual code (TycoonManager.server.lua:7):**
```lua
local PlayerDataManager = require(ServerStorage:WaitForChild("PlayerDataManager"))
-- No WaitForChild("MapReady") or equivalent
```

`assignPlot` (line 464) calls `workspace:FindFirstChild("Plots")` with no synchronization guard.
If `PlayerAdded` fires while `MapBuilder` is mid-execution (Plots folder destroyed but not yet
rebuilt), `findFirstChild` returns nil, `assignPlot` returns nil, and the player has no plot for
their session.

In practice MapBuilder has no `task.wait` calls, so it completes in a single cooperative slice
before any `PlayerAdded` can deliver in a fresh server. The risk is low in production but the
synchronization dependency is not explicitly enforced.

**Expected behaviour (architecture §10):** MapBuilder writes a `BoolValue` named `MapReady` into
`ServerStorage` after all plots are built. TycoonManager calls `ServerStorage:WaitForChild("MapReady")`
at module-top level, ensuring `PlayerAdded` cannot fire before the world is ready.

**Status:** PLAUSIBLE. Synchronization mechanism confirmed absent from source; race is theoretically
possible but requires a timing coincidence that is unlikely in a standard server start.

---

### SR-008 · High — PlayerAdded handler assigns plot with default data after a silent load failure

**File:** `RobloxTycoon/src/ServerScripts/TycoonManager.server.lua:557–590`

**Actual code:**
```lua
Players.PlayerAdded:Connect(function(player)
    ...
    local data = PlayerDataManager.loadPlayer(player)   -- always returns a table
    ShopHandler.checkGamepasses(player)
    ...
    local function onSpawn()
        if not getPlot(player) then assignPlot(player, data) end
        ...
    end
```

`loadPlayer` currently never returns nil (SR-001 means errors produce DEFAULT_DATA). After a
load failure the handler proceeds as if the player is new: assigns a plot, fires HUD remotes with
Cash=0 / PrestigeLevel=0, and may trigger the StarterPack bonus grant again (line 481–484) if
`data.StarterPackClaimed == false` (which it is, in DEFAULT_DATA).

**Expected behaviour (architecture §5.4):** If `loadPlayer` indicates failure, the PlayerAdded
handler must abort (kick the player) rather than continuing with corrupt data. A nil return from
`loadPlayer` (or a checked error flag) triggers a `player:Kick()` and early return.

**Concrete failure scenario:**
> Player X holds the StarterPack gamepass and has already claimed the $5,000 bonus
> (`StarterPackClaimed = true` in DataStore). A load error fires during join. DEFAULT_DATA gives
> `StarterPackClaimed = false`. The handler grants the bonus again: `addCash(player, 5000)`.
> On disconnect, savePlayer writes `StarterPackClaimed = false` with the bonus credited, losing
> the guard. Next join (after a successful load) grants the bonus a third time.

**Status:** PROVEN FROM SOURCE.

---

### SR-009 · Medium — Pending vault cash is not flushed to `data.Cash` on disconnect

**File:** `RobloxTycoon/src/ServerScripts/TycoonManager.server.lua:593–615`

**Actual code:**
```lua
Players.PlayerRemoving:Connect(function(player)
    local uid = player.UserId
    PENDING_CASH[uid]   = nil   -- vault cleared without crediting to data.Cash
    SESSION_START[uid]  = nil
    ...
end)
```

Income accumulates in `PENDING_CASH[uid]` each second. It is credited to `data.Cash` only when
the player steps on the collector pad. On disconnect, `PENDING_CASH[uid]` is set to nil without
calling `addCash`. The accumulated vault income is permanently lost.

**Expected behaviour:** Not explicitly addressed in Phase 1 architecture scope (Phase 1 covers
DataStore safety, not income mechanics). However, this represents a form of income data loss on
every disconnect that includes unvisited vault cash. Noted for completeness; the design team
should decide whether a flush on disconnect is intended or not.

**Status:** PROVEN FROM SOURCE.

---

### SR-010 · Medium — `ShopHandler.ProcessReceipt` is not idempotent; duplicate grants possible

**File:** `RobloxTycoon/src/ServerScripts/ShopHandler.lua:50–100`

**Actual code:**
```lua
MarketplaceService.ProcessReceipt = function(receiptInfo)
    ...
    tryProduct(DEVPRODUCT_IDS.Cash10k, function()
        PlayerDataManager.addCash(player, 10000)   -- no PurchaseId deduplication
        ...
    end)
    ...
    return Enum.ProductPurchaseDecision.PurchaseGranted
end
```

No check against `receiptInfo.PurchaseId`. Roblox re-delivers a receipt if the server crashes
after fulfilling but before the persistent `PurchaseGranted` acknowledgement is committed. On
re-delivery, the product is granted again.

**Expected behaviour:** `receiptInfo.PurchaseId` must be recorded in the player's DataStore record
(or a separate OrderedDataStore) before returning `PurchaseGranted`. On retry, the handler checks
for the existing id and skips fulfilment.

**Note:** Out of Phase 1 architecture scope but documented here because it interacts with player
data (`data.Cash`) and can produce unintended balance inflation.

**Status:** PROVEN FROM SOURCE.

---

### SR-011 · Low — Dead Heartbeat handler is registered

**File:** `RobloxTycoon/src/ServerScripts/PlayerDataManager.lua:100–102`

**Actual code:**
```lua
game:GetService("RunService").Heartbeat:Connect(function()
    -- handled via periodic loop below
end)
```

An empty function is connected to `RunService.Heartbeat` (fires ~60 times per second). The
comment references a loop "below", which is the `task.spawn(autoSaveLoop)` at line 113. This
connection is unnecessary and wastes a small amount of memory and scheduling overhead.

**Status:** PROVEN FROM SOURCE.

---

### SR-012 · Low — Leaderboard writes incorrect zeros for players with failed DataStore loads

**File:** `RobloxTycoon/src/ServerScripts/LeaderboardServer.server.lua:20–29`

**Actual code:**
```lua
local function saveScores()
    for _, player in ipairs(Players:GetPlayers()) do
        local data = PlayerDataManager.getData(player)
        if data then
            local total = data.TotalEarned or data.Cash or 0
            pcall(function()
                leaderboardStore:SetAsync(tostring(player.UserId), total)
            end)
        end
    end
end
```

`PlayerDataManager.getData` returns `loadedData[userId]`. After SR-001, a failed-load player has
`TotalEarned = 0` from DEFAULT_DATA. `saveScores` writes 0 to `TotalEarned_v1` OrderedDataStore,
effectively resetting that player's leaderboard rank. The next `broadcastLeaderboard` call reflects
the incorrect 0 to all clients.

**Status:** PROVEN FROM SOURCE. Downstream consequence of SR-001.

---

## Architecture–Implementation Gap Table

| Architecture section | Requirement | Current source | Gap |
|---|---|---|---|
| §5.4 Three-case load | `success==false` → kick; `nil` → new player; table → merge | Lines 45–59: `else deepCopy(DEFAULT_DATA)` | Critical (SR-001) |
| §5.3 / §5.5 Session token | GUID generated pre-load; captured before all UpdateAsync | No GUID, no token tables | Critical (SR-002) |
| §5.3 UpdateAsync acquire | Atomic session acquisition via UpdateAsync | `GetAsync` only | Critical (SR-002) |
| §5.5 loadFailed guard | Block all saves after error | Only nil-check guard | Critical (SR-003) |
| §6.1–§6.3 Autosave | UpdateAsync with token check; in-flight tracking | `SetAsync` unconditional | High (SR-005) |
| §7 Session refresh | Periodic UpdateAsync to extend `_session.since` | Absent | High (SR-006) |
| §8 Disconnect | Drain loop, final snapshot, session release | Single `SetAsync` on PlayerRemoving | Multiple |
| §8.1 D-23 guard | `activePlayers ~= player` before active-session code | No activePlayers table | Critical |
| §8.2 D-24 guard | `activePlayers ~= player` before invalidated-state cleanup | No activePlayers table | Critical |
| §8.3 BindToClose | Concurrent saves, 25 s deadline, in-flight wait | Sequential saves, no deadline | Critical (SR-004) |
| §9 Lifecycle state machine | nil → loading → active → … | No playerState table | Critical |
| §10 MapReady signal | BoolValue written by MapBuilder; WaitForChild in TycoonManager | No BoolValue written | High (SR-007) |
| §5.4 PlayerAdded guard | Abort handler after failed load | No guard after loadPlayer | High (SR-008) |

---

## Files Not Inspected / Limitations

- **Client-side scripts** (`HUD.client.lua`, `SoundManager.client.lua`, `PlaytimeGifts.client.lua`,
  `ConveyorVisuals.client.lua`) — out of Phase 1 scope (data persistence only).
- **`UpgradeTable.lua`** — read-only configuration; not relevant to data persistence.
- **`VehicleSystem.server.lua`** — does not interact with PlayerDataManager.
- **Runtime behaviour** — no tests were executed in Roblox Studio. All findings are static.
- **DataStore consistency guarantees** — exact retry timing and cross-server replication order
  are Roblox-internal; failure scenarios involving multi-server races are described as expected
  possibilities, not observed outcomes.

---

## Summary

Twelve findings were identified. Four are Critical, four are High, two are Medium, two are Low.

The core deficiency is that the current source is the **original Initial Commit implementation**
(commit `22a5bb9`) — the same simple `GetAsync`/`SetAsync` module that existed before `b05aa20`
was written. The entire session-ownership, failure-safety, and lifecycle-management architecture
approved in Revision 18 is absent.

The b05aa20 implementation (on the parallel branch) introduced session locking and a three-case
load distinction, but the design review found it also had defects (D-1 through D-20+). Neither
version meets the Revision 18 architecture as accepted.

**All Revision 18 architecture requirements must be freshly implemented** against the accepted
design before any of the Critical or High findings can be closed.

---

*Review completed 2026-11-25. No application source files were modified. No runtime tests were executed.*
