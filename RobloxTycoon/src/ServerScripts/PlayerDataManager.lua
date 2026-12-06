-- Handles saving and loading all player data using DataStoreService
local DataStoreService = game:GetService("DataStoreService")
local Players          = game:GetService("Players")
local HttpService      = game:GetService("HttpService")

-- WaitForChild with no timeout: DataManagerCore is a guaranteed dependency
-- synced by Rojo before any consumer script runs. A hang here is the correct
-- failure mode for a missing module (surfaces immediately in Studio output).
local DataManagerCore = require(script.Parent:WaitForChild("DataManagerCore"))

local PlayerStore = DataStoreService:GetDataStore("TycoonPlayerData_v1")

local LOCK_TTL          = 60    -- seconds; session expires if not refreshed
local LOCK_REFRESH      = 20    -- seconds; interval between refreshes
local LOAD_RETRIES      = 3
local SAVE_RETRIES      = 3
local RELEASE_RETRIES   = 3
local LOAD_BACKOFF      = 2     -- seconds × attempt
local SAVE_BACKOFF      = 1     -- seconds × attempt
local DRAIN_DEADLINE    = 5     -- seconds to wait for in-flight autosaves before disconnect
local LOAD_WAIT_TIMEOUT = 30    -- seconds; D-22 same-server rejoin wait
local AUTOSAVE_INTERVAL = 60    -- seconds

local JOB_ID = game.JobId ~= "" and game.JobId or HttpService:GenerateGUID(false)
-- Studio fallback uses GenerateGUID to match the per-player token uniqueness strategy (UDQ-3).
-- If GenerateGUID fails at module load, the error propagates before any handler is registered (correct failure mode).

local playerState   = {}  -- [userId] → nil/"loading"/"active"/"disconnecting"/"released"/"abandoned"/"failed"/"invalidated"
local sessionTokens = {}  -- [userId] → GUID string; set after confirmed acquisition; preserved through disconnectPlayer step 2 (D-20)
local activeLocks   = {}  -- [userId] → true; refresh loop iterates this
local lastRefresh   = {}  -- [userId] → os.time() of last confirmed refresh
local loadedData    = {}  -- [userId] → game-data table (never contains _session)
local inFlightSaves = {}  -- [userId] → number; count of outstanding UpdateAsync calls
local shuttingDown  = {}  -- [userId] → true; single-owner disconnect guard
local invalidated   = {}  -- [userId] → true; blocks getData/addCash/spendCash after session loss
local activePlayers = {}  -- [userId] → Player object; D-23/D-24 identity guards

local PlayerDataManager = {}

-- ── Internal: releaseSession ──────────────────────────────────────────────────
-- Token-verified release. Called only from disconnectPlayer after drain + disconnectSave succeed.
local function releaseSession(userId, token)
	local released = false
	for attempt = 1, RELEASE_RETRIES do
		local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, function(current)
			if current == nil or current._session == nil then return nil end
			if current._session.token ~= token then return nil end
			local rec = DataManagerCore.deepCopy(current)
			rec._session.released = true
			return rec
		end)
		if ok and result ~= nil and result._session ~= nil
				and result._session.token == token and result._session.released == true then
			released = true
			break
		end
		if ok then
			-- nil result (callback returned nil) or token mismatch: another server already holds it.
			-- Effectively released from our perspective.
			released = true
			break
		end
		warn("[DataManager] releaseSession attempt " .. attempt .. "/" .. RELEASE_RETRIES
			.. " failed for userId=" .. userId)
		if attempt < RELEASE_RETRIES then task.wait(SAVE_BACKOFF * attempt) end
	end
	if released then
		playerState[userId] = "released"
	else
		playerState[userId] = "abandoned"
		warn("[DataManager] releaseSession: all retries exhausted for userId=" .. userId
			.. ". Session expires in ~" .. LOCK_TTL .. "s.")
	end
	return released
end

-- ── Internal: disconnectSave ──────────────────────────────────────────────────
-- Final save called only by disconnectPlayer after the drain completes.
-- Accepts explicit token + snapshot; never reads sessionTokens or loadedData.
local function disconnectSave(userId, token, snapshot)
	if playerState[userId] ~= "disconnecting" then return false end

	local confirmedSessionLoss = false
	local saveSucceeded = false

	inFlightSaves[userId] = 1

	for attempt = 1, SAVE_RETRIES do
		local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, function(current)
			if current == nil or current._session == nil then return nil end
			if current._session.token ~= token then return nil end
			local newRecord = DataManagerCore.deepCopy(snapshot)
			newRecord._session = current._session
			return newRecord
		end)
		if ok and result ~= nil and result._session ~= nil
				and result._session.token == token then
			saveSucceeded = true
			break
		end
		if ok then
			-- callback returned nil: session owned by another server
			confirmedSessionLoss = true
			break
		end
		warn("[DataManager] disconnectSave attempt " .. attempt .. "/" .. SAVE_RETRIES
			.. " failed for userId=" .. userId)
		if attempt < SAVE_RETRIES then task.wait(SAVE_BACKOFF * attempt) end
	end

	inFlightSaves[userId] = 0

	if confirmedSessionLoss then
		playerState[userId] = "abandoned"
		invalidated[userId] = true
		warn("[DataManager] disconnectSave: session ownership lost for userId=" .. userId)
		return false
	end
	if not saveSucceeded then
		warn("[DataManager] disconnectSave: all retries exhausted for userId=" .. userId)
		return false
	end
	return true
end

-- ── Internal: disconnectPlayer ────────────────────────────────────────────────
local function disconnectPlayer(userId, player)
	-- Step 1: Single-owner guard with two-phase observer wait.
	if shuttingDown[userId] then
		while shuttingDown[userId] do task.wait(0.05) end
		while (inFlightSaves[userId] or 0) > 0 do task.wait(0.05) end
		return
	end

	-- D-21: Terminal state cleanup for "failed" (kicked during load) and "invalidated" (session loss).
	if playerState[userId] == "failed" then
		playerState[userId] = nil
		invalidated[userId] = nil
		return
	end

	if playerState[userId] == "invalidated" then
		if activePlayers[userId] ~= player then return end  -- D-24 stale-event guard
		loadedData[userId]    = nil
		invalidated[userId]   = nil
		activeLocks[userId]   = nil
		lastRefresh[userId]   = nil
		activePlayers[userId] = nil
		if (inFlightSaves[userId] or 0) == 0 then
			sessionTokens[userId] = nil
			inFlightSaves[userId] = nil
			playerState[userId]   = nil
		else
			playerState[userId] = "abandoned"
		end
		return
	end

	if playerState[userId] ~= "active" then return end

	-- D-23: Identity guard against stale PlayerRemoving events.
	if activePlayers[userId] ~= player then return end

	-- Take ownership.
	shuttingDown[userId] = true
	playerState[userId]  = "disconnecting"

	-- Step 2: Stop refresh loop. Capture token. Do NOT clear sessionTokens (D-20).
	activeLocks[userId] = nil
	local token = sessionTokens[userId]

	-- Step 3: Drain in-flight autosaves.
	local drainDeadline = os.clock() + DRAIN_DEADLINE
	while (inFlightSaves[userId] or 0) > 0 and os.clock() < drainDeadline do
		task.wait(0.05)
	end

	if (inFlightSaves[userId] or 0) > 0 then
		-- Drain timed out. The session expires by TTL; late saves handle their own §6.3 Step 4 cleanup.
		loadedData[userId]    = nil
		invalidated[userId]   = nil
		lastRefresh[userId]   = nil
		activePlayers[userId] = nil
		playerState[userId]   = "abandoned"
		warn("[DataManager] disconnectPlayer: drain timeout for userId=" .. userId
			.. ". Session expires by TTL.")
		shuttingDown[userId] = nil
		return
	end

	-- Step 4: Take final snapshot.
	-- Guard: invariant says loadedData ~= nil when state is "disconnecting", but a defensive
	-- nil check prevents shuttingDown from being permanently stuck if the invariant breaks.
	if loadedData[userId] == nil then
		warn("[DataManager] disconnectPlayer: loadedData unexpectedly nil for userId=" .. userId
			.. ". Skipping save; session expires by TTL.")
		loadedData[userId]    = nil
		invalidated[userId]   = nil
		lastRefresh[userId]   = nil
		inFlightSaves[userId] = nil
		sessionTokens[userId] = nil
		activePlayers[userId] = nil
		shuttingDown[userId]  = nil
		playerState[userId]   = nil
		return
	end
	local snapshot = DataManagerCore.deepCopy(loadedData[userId])

	-- Step 5: Disconnect save.
	local saveOk = disconnectSave(userId, token, snapshot)

	if not saveOk then
		if playerState[userId] ~= "abandoned" then
			playerState[userId] = "abandoned"
		end
		warn("[DataManager] disconnectPlayer: save failed for userId=" .. userId
			.. ". Session expires by TTL.")
		loadedData[userId]    = nil
		invalidated[userId]   = nil
		lastRefresh[userId]   = nil
		inFlightSaves[userId] = nil
		sessionTokens[userId] = nil
		activePlayers[userId] = nil
		shuttingDown[userId]  = nil
		playerState[userId]   = nil
		return
	end

	-- Step 6: Release session.
	releaseSession(userId, token)

	-- Step 7: Full cleanup.
	loadedData[userId]    = nil
	invalidated[userId]   = nil
	lastRefresh[userId]   = nil
	inFlightSaves[userId] = nil
	sessionTokens[userId] = nil
	activePlayers[userId] = nil
	shuttingDown[userId]  = nil
	playerState[userId]   = nil
end

-- ── Internal: refreshSession ──────────────────────────────────────────────────
local function refreshSession(userId)
	if not activeLocks[userId] then return end

	local token = sessionTokens[userId]
	if token == nil then return end

	local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, function(current)
		if current == nil or current._session == nil then return nil end
		if current._session.token ~= token then return nil end
		local newRecord = DataManagerCore.deepCopy(current)
		newRecord._session.since = os.time()
		return newRecord
	end)

	if ok then
		if result ~= nil and result._session ~= nil and result._session.token == token then
			-- Confirmed refresh. §7.2 dual identity check before updating state.
			if playerState[userId] ~= "active" or sessionTokens[userId] ~= token then return end
			lastRefresh[userId] = os.time()
		else
			-- callback returned nil: session owned by another server. §7.2 dual identity check.
			if playerState[userId] ~= "active" then return end
			if sessionTokens[userId] ~= token then return end
			-- Genuine ownership loss.
			activeLocks[userId] = nil
			playerState[userId] = "invalidated"
			invalidated[userId] = true
			warn("[DataManager] refreshSession: session ownership lost for userId=" .. userId)
			local livePlayer = Players:GetPlayerByUserId(tonumber(userId))
			if livePlayer then livePlayer:Kick("Your session was claimed by another server.") end
		end
	else
		-- DataStore error. §7.3 TTL-expiry path.
		warn("[DataManager] refreshSession: DataStore error for userId=" .. userId)
		if os.time() - (lastRefresh[userId] or 0) >= LOCK_TTL then
			if playerState[userId] ~= "active" then return end
			if sessionTokens[userId] ~= token then return end
			activeLocks[userId] = nil
			playerState[userId] = "invalidated"
			invalidated[userId] = true
			warn("[DataManager] refreshSession: TTL expired for userId=" .. userId)
			local livePlayer = Players:GetPlayerByUserId(tonumber(userId))
			if livePlayer then livePlayer:Kick("Your session expired. Please rejoin.") end
		end
	end
end

-- ── Public API ────────────────────────────────────────────────────────────────

function PlayerDataManager.loadPlayer(player)
	local userId = tostring(player.UserId)

	-- §5.1 / D-22: Concurrent-load guard with Option A wait.
	if playerState[userId] ~= nil then
		if playerState[userId] == "loading" then
			local deadline = os.clock() + LOAD_WAIT_TIMEOUT
			while playerState[userId] == "loading" and os.clock() < deadline do
				task.wait(0.1)
			end
			if playerState[userId] ~= nil or player.Parent == nil then
				player:Kick("Your data is still loading. Please wait and rejoin.")
				return nil
			end
			-- Prior load completed and cleared state; fall through.
		else
			warn("[DataManager] loadPlayer: unexpected state "
				.. tostring(playerState[userId]) .. " for " .. player.Name)
			player:Kick("Could not complete your session. Please rejoin.")
			return nil
		end
	end
	playerState[userId] = "loading"

	-- §5.2: Fencing token (UDQ-3: pcall around GenerateGUID; no silent nil fallback).
	local tokenOk, token = pcall(HttpService.GenerateGUID, HttpService, false)
	if not tokenOk then
		playerState[userId] = "failed"
		warn("[DataManager] loadPlayer: GenerateGUID failed: " .. tostring(token))
		player:Kick("Your data could not be loaded. Please rejoin.")
		return nil
	end

	-- §5.3: Acquisition callback. C-3 Alt 2: compound token+jobId idempotent-retry check.
	local function acquireCallback(current)
		local now = os.time()
		if current ~= nil and current._session ~= nil then
			local sess = current._session
			local expired  = (now - (sess.since or 0)) >= LOCK_TTL
			local released = sess.released == true
			if not expired and not released then
				-- Session is live. Only allow if this exact invocation already wrote it (Alt 2).
				if sess.token == token and sess.jobId == JOB_ID then
					-- Idempotent retry: fall through to re-write the same record.
				else
					return nil  -- held by a different server or invocation
				end
			end
			-- Expired or released: fall through to claim.
		end
		local newRecord = {}
		if current ~= nil then
			for k, v in pairs(current) do
				if k ~= "_session" then newRecord[k] = v end
			end
		end
		newRecord._session = { jobId = JOB_ID, token = token, since = os.time(), released = false }
		return newRecord
	end

	-- §5.5: Retry loop.
	local finalResult = nil
	for attempt = 1, LOAD_RETRIES do
		local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, acquireCallback)
		if ok and result ~= nil and result._session ~= nil
				and result._session.token == token then
			finalResult = result
			break
		end
		if ok then
			-- callback returned nil: another server holds the session.
			playerState[userId] = "failed"
			player:Kick("Your session is active on another server. Please wait and rejoin.")
			return nil
		end
		warn("[DataManager] loadPlayer attempt " .. attempt .. "/" .. LOAD_RETRIES
			.. " DataStore error for " .. player.Name)
		if attempt < LOAD_RETRIES and player.Parent ~= nil then
			task.wait(LOAD_BACKOFF * attempt)
		end
	end

	if finalResult == nil then
		playerState[userId] = "failed"
		player:Kick("Your data could not be loaded. Please rejoin.")
		return nil
	end

	-- §5.6: Post-acquisition presence check. Player may have left during the retry loop.
	if player.Parent == nil then
		for attempt = 1, RELEASE_RETRIES do
			local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, function(current)
				if current == nil or current._session == nil then return nil end
				if current._session.token ~= token then return nil end
				local rec = DataManagerCore.deepCopy(current)
				rec._session.released = true
				return rec
			end)
			if ok then break end
			if attempt < RELEASE_RETRIES then task.wait(SAVE_BACKOFF * attempt) end
		end
		warn("[DataManager] loadPlayer: player " .. userId .. " left during acquisition; session released.")
		playerState[userId] = nil
		return nil
	end

	-- §5.6: Data construction via DataManagerCore (strips _session via BC-01).
	local data = DataManagerCore.mergeWithDefaults(finalResult)

	-- §5.6: Activation block (non-yielding; must be atomic w.r.t. this thread).
	sessionTokens[userId] = token
	activeLocks[userId]   = true
	lastRefresh[userId]   = os.time()
	loadedData[userId]    = data
	activePlayers[userId] = player
	playerState[userId]   = "active"

	return data
end

function PlayerDataManager.savePlayer(player)
	local userId = tostring(player.UserId)

	-- §6.1: State guard. Only "active" sessions may autosave.
	if playerState[userId] ~= "active" then return false end
	local token = sessionTokens[userId]
	if token == nil then return false end
	if loadedData[userId] == nil then return false end

	inFlightSaves[userId] = (inFlightSaves[userId] or 0) + 1

	local confirmedSessionLoss = false
	local dataUnavailable = false
	local saveSucceeded = false

	for attempt = 1, SAVE_RETRIES do
		dataUnavailable = false
		local ok, result = pcall(PlayerStore.UpdateAsync, PlayerStore, userId, function(current)
			if current == nil or current._session == nil then return nil end
			if current._session.token ~= token then return nil end
			-- Snapshot captured here (callback is atomic in Luau's cooperative scheduler),
			-- so a concurrent in-flight save never overwrites newer data with an older snapshot.
			local liveData = loadedData[userId]
			if liveData == nil then
				dataUnavailable = true  -- player disconnected mid-save; skip, not a session loss
				return nil
			end
			local newRecord = DataManagerCore.deepCopy(liveData)
			newRecord._session = current._session
			return newRecord
		end)
		if ok and result ~= nil and result._session ~= nil
				and result._session.token == token then
			saveSucceeded = true
			break
		end
		if ok and dataUnavailable then
			-- loadedData was nil (player disconnecting); not a session loss.
			break
		end
		if ok then
			-- callback returned nil due to token mismatch: another server holds the session.
			confirmedSessionLoss = true
			break
		end
		warn("[DataManager] savePlayer attempt " .. attempt .. "/" .. SAVE_RETRIES
			.. " failed for userId=" .. userId)
		if attempt < SAVE_RETRIES then task.wait(SAVE_BACKOFF * attempt) end
	end

	-- §6.3 Step 1: Decrement inFlightSaves (always first; before any state reads).
	inFlightSaves[userId] = math.max(0, (inFlightSaves[userId] or 1) - 1)

	-- §6.3 Step 2: Dual identity check. If token changed, a new session owns this slot.
	if sessionTokens[userId] ~= token then return false end

	-- §6.3 Step 3: Session-loss handling (state-conditional to avoid double-kick).
	if confirmedSessionLoss then
		if playerState[userId] == "active" then
			playerState[userId] = "invalidated"
			invalidated[userId] = true
			warn("[DataManager] savePlayer: session ownership lost for userId=" .. userId)
			local livePlayer = Players:GetPlayerByUserId(tonumber(userId))
			if livePlayer then livePlayer:Kick("Your session was claimed by another server.") end
		else
			warn("[DataManager] savePlayer: session ownership lost for userId=" .. userId
				.. " (state=" .. tostring(playerState[userId]) .. "); no kick.")
			-- If this is the last in-flight save after a drain-timeout or D-21 invalidated
			-- cleanup (playerState=="abandoned"), Step 4 is unreachable from here.
			-- Do the cleanup inline so the slot is not permanently stuck.
			if playerState[userId] == "abandoned" and inFlightSaves[userId] == 0 then
				sessionTokens[userId] = nil
				inFlightSaves[userId] = nil
				playerState[userId]   = nil
			end
		end
		return false
	end

	-- §6.3 Step 4: Drain-timeout cleanup. If disconnect ran but we were still in-flight,
	-- we are the last autosave completing after a drain timeout; finalize cleanup now.
	if playerState[userId] == "abandoned" and inFlightSaves[userId] == 0 then
		sessionTokens[userId] = nil
		inFlightSaves[userId] = nil
		playerState[userId]   = nil
		return saveSucceeded
	end

	-- §6.3 Step 5: Normal return.
	if not saveSucceeded then
		warn("[DataManager] savePlayer: all retries exhausted for userId=" .. userId)
	end
	return saveSucceeded
end

-- §9.2: getData guards — invalidated check before state check.
function PlayerDataManager.getData(player)
	local userId = tostring(player.UserId)
	if invalidated[userId] then return nil end
	if playerState[userId] ~= "active" then return nil end
	return loadedData[userId]
end

function PlayerDataManager.addCash(player, amount)
	local data = PlayerDataManager.getData(player)
	if data then
		data.Cash = data.Cash + amount
		data.TotalEarned = (data.TotalEarned or 0) + amount
	end
end

function PlayerDataManager.spendCash(player, amount)
	local data = PlayerDataManager.getData(player)
	if not data then return false end
	if data.Cash < amount then return false end
	data.Cash = data.Cash - amount
	return true
end

-- ── Autosave loop ─────────────────────────────────────────────────────────────
task.spawn(function()
	while true do
		task.wait(AUTOSAVE_INTERVAL)
		for _, player in ipairs(Players:GetPlayers()) do
			task.spawn(function()
				PlayerDataManager.savePlayer(player)
			end)
		end
	end
end)

-- ── Refresh loop ──────────────────────────────────────────────────────────────
task.spawn(function()
	while true do
		task.wait(LOCK_REFRESH)
		for userId in pairs(activeLocks) do
			task.spawn(function()
				refreshSession(userId)
			end)
		end
	end
end)

-- ── Event handlers ────────────────────────────────────────────────────────────
Players.PlayerRemoving:Connect(function(player)
	local userId = tostring(player.UserId)
	disconnectPlayer(userId, player)
end)

game:BindToClose(function()
	local disconnectCount = 0
	for _, player in ipairs(Players:GetPlayers()) do
		disconnectCount += 1
		local userId = tostring(player.UserId)
		task.spawn(function()
			disconnectPlayer(userId, player)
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

return PlayerDataManager
