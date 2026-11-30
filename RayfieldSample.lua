-- Rayfield sample UI — Roblox / Luau, executor
-- Loader: sirius.menu/rayfield (Rayfield Gen1)
-- Verified against library release Build 1.762, interface UU2NX

local Players           = game:GetService("Players")
local RunService        = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

-- UpgradeTeam remote: amount is the first argument, one call per tick.
local UPGRADE_TEAM_AMOUNT = 35
local UPGRADE_TEAM_INTERVAL = 1

-- Re-execution: tear the previous window down before loading another.
if shared.RayfieldSample then
    pcall(shared.RayfieldSample.destroy)
    shared.RayfieldSample = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[rayfield-sample] library load failed: " .. tostring(Rayfield))
    return
end

local state = {
    noClip = false,
    upgradeTeam = false,
}

-- Weak keys: respawns discard character parts, nothing to keep them alive.
local originalCollision = setmetatable({}, { __mode = "k" })

local function applyNoClip()
    local character = LocalPlayer.Character
    if not character then
        return
    end

    for _, part in ipairs(character:GetDescendants()) do
        if part:IsA("BasePart") then
            if originalCollision[part] == nil then
                originalCollision[part] = part.CanCollide
            end
            if part.CanCollide then
                part.CanCollide = false
            end
        end
    end
end

local function restoreNoClip()
    for part, original in pairs(originalCollision) do
        if part.Parent and part.CanCollide ~= original then
            pcall(function()
                part.CanCollide = original
            end)
        end
    end
    table.clear(originalCollision)
end

local steppedConnection = RunService.Stepped:Connect(function()
    if state.noClip then
        applyNoClip()
    end
end)

-- UpgradeTeam loop. Remote resolves per tick so games that stream remotes late
-- still get picked up, and every invoke is guarded: a broken remote never kills
-- the thread.
local upgradeTeamThread
local upgradeTeamWarned = false

local function upgradeTeamOnce()
    local remotes = ReplicatedStorage:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("UpgradeTeam")

    if not remote or not remote:IsA("RemoteFunction") then
        if not upgradeTeamWarned then
            upgradeTeamWarned = true
            warn("[rayfield-sample] ReplicatedStorage.Remotes.UpgradeTeam not found; retrying")
        end
        return false
    end

    upgradeTeamWarned = false

    local invoked, err = pcall(function()
        remote:InvokeServer(UPGRADE_TEAM_AMOUNT)
    end)

    if not invoked then
        warn("[rayfield-sample] UpgradeTeam failed: " .. tostring(err))
        return false
    end

    return true
end

local function startUpgradeTeamLoop()
    if upgradeTeamThread then
        return
    end

    upgradeTeamThread = task.spawn(function()
        while state.upgradeTeam do
            upgradeTeamOnce()
            task.wait(UPGRADE_TEAM_INTERVAL)
        end
        upgradeTeamThread = nil
    end)
end

local function stopUpgradeTeamLoop()
    state.upgradeTeam = false
    if upgradeTeamThread then
        pcall(task.cancel, upgradeTeamThread)
        upgradeTeamThread = nil
    end
end

local Window = Rayfield:CreateWindow({
    Name = "Bench Hub",
    LoadingTitle = "Bench Hub",
    LoadingSubtitle = "rayfield sample",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = true,
        FolderName = "BenchHub",
        FileName = "config",
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Main", 4483362458)

MainTab:CreateSection("Movement")

local noClipToggle = MainTab:CreateToggle({
    Name = "No Clip",
    CurrentValue = false,
    Flag = "noClip",
    Callback = function(enabled)
        state.noClip = enabled
        if enabled then
            applyNoClip()
        else
            restoreNoClip()
        end

        Rayfield:Notify({
            Title = "No Clip",
            Content = enabled and "collision off" or "collision restored",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateKeybind({
    Name = "Toggle No Clip",
    CurrentKeybind = "N",
    HoldToInteract = false,
    Flag = "noClipKey",
    Callback = function()
        noClipToggle:Set(not state.noClip)
    end,
})

MainTab:CreateSection("Team")

MainTab:CreateToggle({
    Name = "Auto Upgrade Team",
    CurrentValue = false,
    Flag = "upgradeTeam",
    Callback = function(enabled)
        state.upgradeTeam = enabled
        if enabled then
            startUpgradeTeamLoop()
        else
            stopUpgradeTeamLoop()
        end

        Rayfield:Notify({
            Title = "Upgrade Team",
            Content = enabled
                and ("looping every " .. UPGRADE_TEAM_INTERVAL .. "s")
                or "loop stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateSection("Session")

local function teardown()
    stopUpgradeTeamLoop()

    if steppedConnection then
        steppedConnection:Disconnect()
        steppedConnection = nil
    end

    state.noClip = false
    restoreNoClip()

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.RayfieldSample and shared.RayfieldSample.destroy == teardown then
        shared.RayfieldSample = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.RayfieldSample = { destroy = teardown }
