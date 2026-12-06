-- ReceiptProcessor — pure Luau receipt idempotency + pending-save state machine.
-- Zero Roblox globals; safe to require from Lune unit tests.
--
-- Invariant: process() never returns "granted" without either
--   (a) saveFn returning true, confirming the write, OR
--   (b) data.ProcessedReceipts[purchaseKey] already being true on entry,
--       which the caller is responsible for having loaded from durable storage
--       (e.g. from DataStore via PlayerDataManager.loadPlayer).
-- Path (b) trusts the loaded data; it does not re-save.

local ReceiptProcessor = {}

local pendingSaves = {}  -- [userId] = { [purchaseKey] = true }

-- process()
-- Parameters:
--   data        player data table; must have or receive ProcessedReceipts = {}
--   userId      number  — used to key pendingSaves
--   purchaseKey string  — unique receipt identifier
--   grantFn     function() — applies the reward; called at most once per key
--   saveFn      function() -> boolean — true = durable save succeeded
-- Returns one of:
--   "granted"   receipt is durable; reward was (or had already been) applied
--   "not_yet"   save failed; Roblox should retry
function ReceiptProcessor.process(data, userId, purchaseKey, grantFn, saveFn)
    data.ProcessedReceipts = data.ProcessedReceipts or {}

    if data.ProcessedReceipts[purchaseKey] then
        -- Receipt already in memory from an earlier call this session.
        -- If the save never succeeded, pendingSaves still holds the flag;
        -- retry the save before acknowledging.
        if pendingSaves[userId] and pendingSaves[userId][purchaseKey] then
            if not saveFn() then
                return "not_yet"
            end
            pendingSaves[userId][purchaseKey] = nil
        end
        return "granted"
    end

    -- First time seeing this receipt: apply the reward, then save durably.
    grantFn()

    data.ProcessedReceipts[purchaseKey] = true
    pendingSaves[userId] = pendingSaves[userId] or {}
    pendingSaves[userId][purchaseKey] = true

    if not saveFn() then
        return "not_yet"
    end

    pendingSaves[userId][purchaseKey] = nil
    return "granted"
end

-- clearPlayer() — call on PlayerRemoving to release the userId slot.
function ReceiptProcessor.clearPlayer(userId)
    pendingSaves[userId] = nil
end

-- resetState() — test helper; resets module-level state between test cases.
function ReceiptProcessor.resetState()
    pendingSaves = {}
end

return ReceiptProcessor
