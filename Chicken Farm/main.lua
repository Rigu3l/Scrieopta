-- Chicken Farm — main hub (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284
--
-- Every command goes through ReplicatedStorage.Paper.Remotes.__remotefunction:
--   InvokeServer("Deposit Eggs")            auto deposit loop
--   InvokeServer("Collect Cash")            auto collect loop
--   InvokeServer("Merge Chickens")          auto merge loop
--   InvokeServer("Buy Chickens", amount)    auto buy loop, amount 1/5/25/100/1000
--   InvokeServer("Upgrade Process Level")   auto sell-speed loop + Upgrade Once
-- Eggs are collected by walking the waypoint loop (real touch collection).
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/main.lua"))()

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

if shared.ChickenFarmMain then
    pcall(shared.ChickenFarmMain.destroy)
    shared.ChickenFarmMain = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm-main] library load failed: " .. tostring(Rayfield))
    return
end

local COMMAND_INTERVAL = 1
local WAYPOINT_TIMEOUT = 12
local WALK_REACH_DISTANCE = 4

local WAYPOINTS = {
    Vector3.new(-1, 2, -148),  -- pos1
    Vector3.new(-1, 2, -154),  -- pos2
    Vector3.new(-10, 2, -154), -- pos3
    Vector3.new(-10, 2, -148), -- pos4
}

local BUY_AMOUNTS = { 1, 5, 25, 100, 1000 }

local LOOP_KEYS = {
    "depositEggs",
    "collectCash",
    "mergeChickens",
    "buyChickens",
    "upgradeSell",
}

local state = {
    depositEggs = false,
    collectCash = false,
    mergeChickens = false,
    buyChickens = false,
    upgradeSell = false,
    walking = false,
    walkPause = 0.2,
    interval = COMMAND_INTERVAL,
    buyAmount = 1,
}

local loopThreads = {}
local walkThread = nil
local warned = {}
local walkStatus = nil

local HITBOX_NAME = "ScrieoptaHitbox"

local hitboxState = {
    enabled = false,
    size = 20,
}
local hitboxPart = nil

local function resolveRemote()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remotefunction")

    if remote and remote:IsA("RemoteFunction") then
        return remote
    end
    return nil
end

local function invokeCommand(...)
    local label = tostring(select(1, ...))
    local remote = resolveRemote()

    if not remote then
        if not warned.missing then
            warned.missing = true
            warn("[chicken-farm-main] ReplicatedStorage.Paper.Remotes.__remotefunction not found; retrying")
        end
        return false
    end

    local params = table.pack(...)
    local invoked, err = pcall(function()
        remote:InvokeServer(table.unpack(params, 1, params.n))
    end)

    if not invoked then
        if not warned[label] then
            warned[label] = true
            warn("[chicken-farm-main] " .. label .. " failed: " .. tostring(err))
        end
        return false
    end

    return true
end

local function startLoop(key, buildArgs)
    if loopThreads[key] then
        return
    end

    loopThreads[key] = task.spawn(function()
        while state[key] do
            invokeCommand(buildArgs())
            task.wait(state.interval)
        end
        loopThreads[key] = nil
    end)
end

local function stopLoop(key)
    state[key] = false

    local thread = loopThreads[key]
    if thread then
        pcall(task.cancel, thread)
        loopThreads[key] = nil
    end
end

local function getHumanoid()
    local character = LocalPlayer.Character
    if not character or not character.Parent then
        return nil, nil, nil
    end

    local humanoid = character:FindFirstChildOfClass("Humanoid")
    local root = character:FindFirstChild("HumanoidRootPart")
    return humanoid, root, character
end

local function stopMovement()
    local humanoid, root = getHumanoid()
    if humanoid and root then
        humanoid:MoveTo(root.Position)
    end
end

local function updateWalkStatus(text)
    if not walkStatus then
        return
    end

    walkStatus:Set({
        Title = "Walk status",
        Content = text or "idle",
    })
end

local function walkTo(position, timeout)
    local humanoid, root, character = getHumanoid()
    if not humanoid or not root or humanoid.Health <= 0 then
        return false
    end

    humanoid:MoveTo(position)

    local finished = false
    local reached = false

    local connection = humanoid.MoveToFinished:Connect(function(success)
        finished = true
        reached = success
    end)

    local deadline = os.clock() + timeout

    while state.walking and not finished and os.clock() < deadline do
        task.wait(0.1)

        if not character.Parent then
            connection:Disconnect()
            return false
        end

        if (root.Position - position).Magnitude <= WALK_REACH_DISTANCE then
            reached = true
            break
        end
    end

    connection:Disconnect()

    if not reached then
        stopMovement()
    end

    return reached
end

local function startWalking()
    if walkThread then
        return
    end

    walkThread = task.spawn(function()
        repeat
            for index, waypoint in ipairs(WAYPOINTS) do
                if not state.walking then
                    break
                end

                updateWalkStatus(string.format("walking to pos%d", index))
                local reached = walkTo(waypoint, WAYPOINT_TIMEOUT)

                if not state.walking then
                    break
                end

                updateWalkStatus(string.format(
                    "%s pos%d",
                    reached and "reached" or "missed",
                    index
                ))

                task.wait(state.walkPause)
            end
        until not state.walking

        state.walking = false
        updateWalkStatus("idle")
        walkThread = nil
    end)
end

local function stopWalking()
    state.walking = false

    if walkThread then
        pcall(task.cancel, walkThread)
        walkThread = nil
    end

    stopMovement()
    updateWalkStatus("idle")
end

local function removeHitbox()
    if hitboxPart then
        pcall(function()
            hitboxPart:Destroy()
        end)
        hitboxPart = nil
    end
end

-- Client-side part: exists on this machine only. Client Touched handlers see
-- it; a server-side collector does not. If the server owns egg collection,
-- collection will not widen — that is what the test tells you.
local function buildHitbox()
    removeHitbox()

    local _, root, character = getHumanoid()
    if not root or not character then
        return
    end

    local part = Instance.new("Part")
    part.Name = HITBOX_NAME
    part.Size = Vector3.new(hitboxState.size, hitboxState.size, hitboxState.size)
    part.CFrame = root.CFrame
    part.Transparency = 1
    part.CanCollide = false
    part.CanTouch = true
    part.CanQuery = false
    part.Massless = true
    part.Parent = character

    local weld = Instance.new("WeldConstraint")
    weld.Part0 = root
    weld.Part1 = part
    weld.Parent = part

    hitboxPart = part
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm",
    LoadingTitle = "Chicken Farm",
    LoadingSubtitle = "main hub",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = true,
        FolderName = "Scrieopta",
        FileName = "ChickenFarmMain",
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Farm", 4483362458)

MainTab:CreateSection("Loops")

MainTab:CreateSlider({
    Name = "Loop interval",
    Range = { 0.2, 2 },
    Increment = 0.1,
    Suffix = "s",
    CurrentValue = state.interval,
    Flag = "interval",
    Callback = function(value)
        state.interval = value
    end,
})

local function createLoopToggle(title, key, buildArgs)
    return MainTab:CreateToggle({
        Name = title,
        CurrentValue = false,
        Flag = key,
        Callback = function(enabled)
            state[key] = enabled
            if enabled then
                startLoop(key, buildArgs)
            else
                stopLoop(key)
            end

            Rayfield:Notify({
                Title = title,
                Content = enabled
                    and string.format("looping every %.1fs", state.interval)
                    or "stopped",
                Duration = 2,
                Image = 4483362458,
            })
        end,
    })
end

createLoopToggle("Auto Deposit Eggs", "depositEggs", function()
    return "Deposit Eggs"
end)

createLoopToggle("Auto Collect Cash", "collectCash", function()
    return "Collect Cash"
end)

MainTab:CreateSection("Chickens")

local amountOptions = {}
for _, amount in ipairs(BUY_AMOUNTS) do
    amountOptions[#amountOptions + 1] = tostring(amount)
end

MainTab:CreateDropdown({
    Name = "Buy amount",
    Options = amountOptions,
    CurrentOption = { tostring(state.buyAmount) },
    Flag = "buyAmount",
    Callback = function(options)
        local amount = tonumber(options[1])

        if amount and amount >= 1 then
            state.buyAmount = amount
        end
    end,
})

createLoopToggle("Auto Buy Chickens", "buyChickens", function()
    return "Buy Chickens", state.buyAmount
end)

createLoopToggle("Auto Merge Chickens", "mergeChickens", function()
    return "Merge Chickens"
end)

MainTab:CreateSection("Sell speed")

MainTab:CreateButton({
    Name = "Upgrade Once",
    Callback = function()
        local upgraded = invokeCommand("Upgrade Process Level")

        Rayfield:Notify({
            Title = "Upgrade Process Level",
            Content = upgraded and "sent" or "failed — see console",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

createLoopToggle("Auto Upgrade Sell Speed", "upgradeSell", function()
    return "Upgrade Process Level"
end)

MainTab:CreateSection("Walk")

walkStatus = MainTab:CreateParagraph({
    Title = "Walk status",
    Content = "idle",
})

MainTab:CreateSlider({
    Name = "Pause between points",
    Range = { 0, 2 },
    Increment = 0.1,
    Suffix = "s",
    CurrentValue = state.walkPause,
    Flag = "walkPause",
    Callback = function(value)
        state.walkPause = value
    end,
})

MainTab:CreateToggle({
    Name = "Auto Walk to Collect",
    CurrentValue = false,
    Flag = "walking",
    Callback = function(enabled)
        state.walking = enabled

        if enabled then
            startWalking()
        else
            stopWalking()
        end

        Rayfield:Notify({
            Title = "Auto Walk",
            Content = enabled and "walking pos1 → pos4 → pos1" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateSection("Hitbox")

MainTab:CreateSlider({
    Name = "Hitbox size",
    Range = { 5, 100 },
    Increment = 5,
    Suffix = "studs",
    CurrentValue = hitboxState.size,
    Flag = "hitboxSize",
    Callback = function(value)
        hitboxState.size = math.floor(value)
        if hitboxState.enabled then
            buildHitbox()
        end
    end,
})

MainTab:CreateToggle({
    Name = "Expand Hitbox (test)",
    CurrentValue = false,
    Flag = "hitboxEnabled",
    Callback = function(enabled)
        hitboxState.enabled = enabled

        if enabled then
            buildHitbox()
        else
            removeHitbox()
        end

        Rayfield:Notify({
            Title = "Hitbox",
            Content = enabled
                and (hitboxState.size .. "-stud touch cube welded to root")
                or "removed",
            Duration = 3,
            Image = 4483362458,
        })
    end,
})

LocalPlayer.CharacterAdded:Connect(function()
    if hitboxState.enabled then
        task.wait(1)
        buildHitbox()
    end
end)

MainTab:CreateSection("Session")

local function teardown()
    stopWalking()
    removeHitbox()

    local keys = {}
    for key in pairs(loopThreads) do
        keys[#keys + 1] = key
    end
    for _, key in ipairs(keys) do
        stopLoop(key)
    end

    for _, key in ipairs(LOOP_KEYS) do
        state[key] = false
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmMain and shared.ChickenFarmMain.destroy == teardown then
        shared.ChickenFarmMain = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmMain = { destroy = teardown }
