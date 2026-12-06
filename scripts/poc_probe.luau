-- poc_probe.luau
-- Proof-of-concept: characterize --task RunScript execution context.
-- Passed to Studio via --runScriptFile. Never synced to production DataModel.
-- Results captured via --outputFile.

print("=== POC PROBE START ===")
print("Timestamp: " .. os.time())

-- 1. Identity of 'script'
print("")
print("--- 1. script identity ---")
print("script == nil: " .. tostring(script == nil))
if script ~= nil then
    print("script.ClassName: " .. tostring(script.ClassName))
    local ok, name = pcall(function() return script.Name end)
    print("script.Name: " .. (ok and tostring(name) or "ERROR: " .. tostring(name)))
    local okp, par = pcall(function() return script.Parent end)
    print("script.Parent: " .. (okp and tostring(par) or "ERROR: " .. tostring(par)))
end

-- 2. game identity
print("")
print("--- 2. game / DataModel ---")
print("game == nil: " .. tostring(game == nil))
if game ~= nil then
    print("game.ClassName: " .. tostring(game.ClassName))
    print("game.Name: " .. tostring(game.Name))
    print("game.JobId: '" .. tostring(game.JobId) .. "'")
end

-- 3. GetService access
print("")
print("--- 3. Services ---")
local services = {"ServerStorage", "ServerScriptService", "Players", "RunService",
                  "DataStoreService", "HttpService", "ReplicatedStorage"}
for _, svcName in ipairs(services) do
    local ok, svc = pcall(function() return game:GetService(svcName) end)
    if ok then
        print("GetService(" .. svcName .. "): OK — " .. tostring(svc))
    else
        print("GetService(" .. svcName .. "): FAIL — " .. tostring(svc))
    end
end

-- 4. ServerStorage contents
print("")
print("--- 4. ServerStorage contents ---")
local ssOk, ss = pcall(function() return game:GetService("ServerStorage") end)
if ssOk then
    local children = ss:GetChildren()
    print("ServerStorage child count: " .. #children)
    for _, child in ipairs(children) do
        print("  " .. child.ClassName .. " " .. child.Name)
    end
else
    print("Could not access ServerStorage: " .. tostring(ss))
end

-- 5. require() a ModuleScript from ServerStorage
print("")
print("--- 5. require() test ---")
if ssOk then
    local ss2 = game:GetService("ServerStorage")
    local mod = ss2:FindFirstChild("ProbeModule")
    if mod then
        print("ProbeModule found: " .. tostring(mod.ClassName))
        local reqOk, result = pcall(function() return require(mod) end)
        if reqOk then
            print("require(ProbeModule): OK")
            if type(result) == "table" then
                print("  result.value = " .. tostring(result.value))
                print("  result.name  = " .. tostring(result.name))
                local expected = result.value == 42 and result.name == "ProbeModule"
                print("  [" .. (expected and "PASS" or "FAIL") .. "] Values match expected")
            else
                print("  [FAIL] result is " .. type(result) .. ", expected table")
            end
        else
            print("require(ProbeModule): FAIL — " .. tostring(result))
        end
    else
        print("ProbeModule NOT found in ServerStorage — place load may have failed")
    end
end

-- 6. Source property (PluginSecurity test)
print("")
print("--- 6. Script.Source (PluginSecurity probe) ---")
if ssOk then
    local ss3 = game:GetService("ServerStorage")
    local mod = ss3:FindFirstChild("ProbeModule")
    if mod then
        local srcOk, src = pcall(function() return mod.Source end)
        if srcOk then
            print("mod.Source accessible: YES (" .. #src .. " chars)")
            print("  Execution context: PluginSecurity or higher")
            print("  RP-T-11 Part 1 source check WILL run in this context")
        else
            print("mod.Source: BLOCKED — " .. tostring(src))
            print("  Execution context: below PluginSecurity (GameSecurity/LocalUser)")
            print("  RP-T-11 Part 1 source check will be skipped (expected)")
        end
    end
end

-- 7. HttpService:GenerateGUID
print("")
print("--- 7. HttpService:GenerateGUID ---")
local httpOk, http = pcall(function() return game:GetService("HttpService") end)
if httpOk then
    local guidOk, guid = pcall(function() return http:GenerateGUID(false) end)
    if guidOk then
        local valid = type(guid) == "string" and #guid == 36 and
            guid:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
        print("GenerateGUID: " .. tostring(guid))
        print("[" .. (valid and "PASS" or "FAIL") .. "] UUID format valid")
    else
        print("GenerateGUID: FAIL — " .. tostring(guid))
    end
end

-- 8. RunService state
print("")
print("--- 8. RunService state ---")
local rsOk, rs = pcall(function() return game:GetService("RunService") end)
if rsOk then
    local function tryGet(name)
        local ok, val = pcall(function() return rs[name] end)
        return ok and tostring(val) or ("ERR:" .. tostring(val))
    end
    print("IsServer:    " .. tryGet("IsServer"))
    print("IsClient:    " .. tryGet("IsClient"))
    print("IsRunMode:   " .. tryGet("IsRunMode"))
    print("IsRunning:   " .. tryGet("IsRunning"))
    print("IsStudio:    " .. tryGet("IsStudio"))
    print("IsEdit:      " .. tryGet("IsEdit"))
end

-- 9. DataStoreService access attempt (read-only, no writes)
print("")
print("--- 9. DataStoreService (handle-only, no network) ---")
local dsOk, ds = pcall(function() return game:GetService("DataStoreService") end)
if dsOk then
    print("DataStoreService: accessible")
    local handleOk, handle = pcall(function()
        return ds:GetDataStore("POC_Test_Probe_DoNotUse")
    end)
    print("GetDataStore handle: " .. (handleOk and "OK" or "FAIL — " .. tostring(handle)))
else
    print("DataStoreService: FAIL — " .. tostring(ds))
end

print("")
print("=== POC PROBE END ===")
print("If you see this line, --quitAfterExecution should trigger shortly.")
