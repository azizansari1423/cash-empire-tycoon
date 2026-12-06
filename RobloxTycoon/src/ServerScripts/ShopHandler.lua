-- ShopHandler — gamepass checks + developer product receipts
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local MarketplaceService = game:GetService("MarketplaceService")
local Players            = game:GetService("Players")
local ServerStorage      = game:GetService("ServerStorage")

local PlayerDataManager  = require(ServerStorage:WaitForChild("PlayerDataManager"))
local ReceiptProcessor   = require(ServerStorage:WaitForChild("ReceiptProcessor"))

-- ── Gamepass IDs ─────────────────────────────────────────────────────────────
local GAMEPASS_IDS = {
	VIP            = 2096727203,
	AutoCollect    = 2094001229,
	StarterPack    = 2092291263,
	DoublePrestige = 2092441277,
}

-- ── Developer Product IDs ─────────────────────────────────────────────────────
-- Set real IDs from Roblox Creator Dashboard → Monetization → Developer Products.
-- Leave as 0 until created; ProcessReceipt safely ignores 0-valued entries.
local DEVPRODUCT_IDS = {
	Cash10k        = 0, -- TODO: set real product ID  (+$10,000 Cash)
	Cash100k       = 0, -- TODO: set real product ID  (+$100,000 Cash)
	ServerBoost2x  = 0, -- TODO: set real product ID  (Server-wide 2× boost, 15 min)
	InstantRebirth = 0, -- TODO: set real product ID  (Instant Prestige Rebirth)
}
-- Keep this table synced with DEVPRODUCT_IDS in HUD.client.lua (client needs IDs for shop UI).

local ShopHandler = {}

-- TycoonManager fills this after requiring ShopHandler.
-- Called from ProcessReceipt so effects run in the same call stack.
ShopHandler.OnProductPurchased = nil

-- ── Gamepass check ────────────────────────────────────────────────────────────
function ShopHandler.checkGamepasses(player)
	local data = PlayerDataManager.getData(player)
	if not data then return end

	for passName, passId in pairs(GAMEPASS_IDS) do
		local owned = false
		local ok, result = pcall(function()
			return MarketplaceService:UserOwnsGamePassAsync(player.UserId, passId)
		end)
		if ok then owned = result end
		data.Gamepasses[passName] = owned
	end
end

-- ── Developer Product receipts ────────────────────────────────────────────────
MarketplaceService.ProcessReceipt = function(receiptInfo)
	local player = Players:GetPlayerByUserId(receiptInfo.PlayerId)
	if not player then return Enum.ProductPurchaseDecision.NotProcessedYet end

	local data = PlayerDataManager.getData(player)
	if not data then return Enum.ProductPurchaseDecision.NotProcessedYet end

	local pid         = receiptInfo.ProductId
	local purchaseKey = tostring(receiptInfo.PurchaseId)
	local uid         = player.UserId

	-- Reject unknown products (all IDs still zero) unless already recorded.
	-- ReceiptProcessor handles idempotency for already-recorded receipts.
	local function isKnown(id) return id ~= 0 and pid == id end
	local alreadyRecorded = data.ProcessedReceipts and data.ProcessedReceipts[purchaseKey]
	if not alreadyRecorded
		and not isKnown(DEVPRODUCT_IDS.Cash10k)
		and not isKnown(DEVPRODUCT_IDS.Cash100k)
		and not isKnown(DEVPRODUCT_IDS.ServerBoost2x)
		and not isKnown(DEVPRODUCT_IDS.InstantRebirth)
	then
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end

	-- grantFn is called by ReceiptProcessor exactly once per purchaseKey.
	local function grantFn()
		if isKnown(DEVPRODUCT_IDS.Cash10k) then
			PlayerDataManager.addCash(player, 10000)
			if ShopHandler.OnProductPurchased then ShopHandler.OnProductPurchased(player, "Cash10k", 10000) end
		elseif isKnown(DEVPRODUCT_IDS.Cash100k) then
			PlayerDataManager.addCash(player, 100000)
			if ShopHandler.OnProductPurchased then ShopHandler.OnProductPurchased(player, "Cash100k", 100000) end
		elseif isKnown(DEVPRODUCT_IDS.ServerBoost2x) then
			if ShopHandler.OnProductPurchased then ShopHandler.OnProductPurchased(player, "ServerBoost2x", 900) end
		elseif isKnown(DEVPRODUCT_IDS.InstantRebirth) then
			if ShopHandler.OnProductPurchased then ShopHandler.OnProductPurchased(player, "InstantRebirth", 0) end
		end
	end

	local result = ReceiptProcessor.process(data, uid, purchaseKey, grantFn, function()
		return PlayerDataManager.savePlayer(player)
	end)

	if result == "granted" then
		local uc = ReplicatedStorage:FindFirstChild("UpdateCash")
		if uc then uc:FireClient(player, data.Cash) end
		return Enum.ProductPurchaseDecision.PurchaseGranted
	end

	return Enum.ProductPurchaseDecision.NotProcessedYet
end

-- ── Ensure shared RemoteEvents exist ─────────────────────────────────────────
local function ensureRemote(parent, name)
	local r = parent:FindFirstChild(name)
	if not r then
		r = Instance.new("RemoteEvent"); r.Name = name; r.Parent = parent
	end
	return r
end

ensureRemote(ReplicatedStorage, "UpdateCash")
ensureRemote(ReplicatedStorage, "UpdateIncome")
ensureRemote(ReplicatedStorage, "UpdatePrestige")
ensureRemote(ReplicatedStorage, "UpdateLeaderboard")

local refreshRemote = ensureRemote(ReplicatedStorage, "RefreshGamepasses")
local refreshCooldowns = {}  -- [userId] = last-call os.clock()
local REFRESH_COOLDOWN = 30  -- minimum seconds between refreshes per player
refreshRemote.OnServerEvent:Connect(function(player)
	local now = os.clock()
	local uid = player.UserId
	if refreshCooldowns[uid] and (now - refreshCooldowns[uid]) < REFRESH_COOLDOWN then return end
	refreshCooldowns[uid] = now
	ShopHandler.checkGamepasses(player)
end)

Players.PlayerRemoving:Connect(function(player)
	local uid = player.UserId
	refreshCooldowns[uid] = nil
	ReceiptProcessor.clearPlayer(uid)
end)

return ShopHandler
