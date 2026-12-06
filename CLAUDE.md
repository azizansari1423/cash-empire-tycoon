# Cash Empire Tycoon — Project Rules

## Roblox Development Skill
Before implementing any server script, remote handler, or data system, load the
project skill (`roblox-dev`) to get the relevant reference and sharp-edges guidance.

## Architecture (preserve — do not change without discussion)
- Rojo 7.7.1 syncs `RobloxTycoon/src/` to Studio via `default.project.json`.
- `UpgradeTable.lua` is the single source of truth for all 30 upgrades.
- **PlayerDataManager** uses a custom UpdateAsync session-ownership design:
  `LOCK_TTL`, `sessionTokens`, `activeLocks`, `lastRefresh`, `loadedData`,
  `inFlightSaves`, `shuttingDown`, `invalidated`, `activePlayers`.
  Do not replace this with ProfileService. Read the full module before
  modifying any persistence behaviour.
- All cash arithmetic is server-side only. Clients receive results via RemoteEvents.

## Security (mandatory)
- Type-check and range-check every argument received from the client.
- Every client-facing RemoteEvent must have a per-player rate limiter.
- `MarketplaceService.ProcessReceipt` is assigned in ShopHandler.lua only — nowhere else.
- Do not expose player data in ReplicatedStorage attributes or Value objects.

## Persistence (mandatory)
- `game:BindToClose` saves must run in parallel (`task.spawn` per player). Budget: 30 s.
- Use `UpdateAsync` for any write where concurrent modification is possible.
- Reconcile loaded data against `DEFAULT_DATA` on every load so new keys always exist.
- ProcessReceipt must be durable and idempotent before returning PurchaseGranted.
  See the roblox-dev skill for the correct pattern.

## Luau Style
- Use `task.wait()`, `task.spawn()`, `task.delay()` — not `wait`, `spawn`, `delay`.
- Disconnect every event connection when its owner is removed.
- Pass a timeout to `WaitForChild` when absence must be caught and handled gracefully.
  Omit the timeout only when a hang is an acceptable failure mode for a guaranteed
  dependency (e.g., a RemoteEvent the server always creates before any client runs).

## Git Safety
- Never stage, commit, or push without explicit instruction.
- Never amend a published commit — create a new one instead.
- Never force-push to `master`.
- Run `git status` before any command that could discard uncommitted work.

## Off-limits (never touch without explicit instruction)
- `RobloxTycoon/src/**` — game source
- `docs/claude-reviews/**` — architecture documents
- `RobloxTycoon/_stage1_tests/**` — test files
- Git history
