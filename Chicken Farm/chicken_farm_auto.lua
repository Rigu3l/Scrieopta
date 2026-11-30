-- Chicken Farm — Auto Deposit Eggs + Auto Collect Cash (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284, UniverseId 10209534490
-- Remote: ReplicatedStorage.Paper.Remotes.__remotefunction (RemoteFunction)
--   InvokeServer("Deposit Eggs")
--   InvokeServer("Collect Cash")
-- Both actions are single-string commands on the same remote; the two toggles
-- run independent threads, so both can be enabled at once.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/chicken_farm_auto.lua"))()

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local shared = getgenv and getgenv() or _G

-- Re-execution: tear the previous window and its loops down first.
if shared.ChickenFarmAuto then
    pcall(shared.ChickenFarmAuto.destroy)
    shared.ChickenFarmAuto = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm] library load failed: " .. tostring(Rayfield))
    return
end

local LOOP_INTERVAL = 1 -- seconds between invokes; InvokeServer yields, so real cadence is round-trip + this
local DEPOSIT_COMMAND = "Deposit Eggs"
local COLLECT_COMMAND = "Collect Cash"

local state = {
    depositEggs = false,
    collectCash = false,
}

local loops = {
    depositEggs = { thread = nil },
    collectCash = { thread = nil },
}

local warned = {}

local function invokePaper(command)
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remotefunction")

    if not remote or not remote:IsA("RemoteFunction") then
        if not warned.missing then
            warned.missing = true
            warn("[chicken-farm] ReplicatedStorage.Paper.Remotes.__remotefunction not found; retrying")
        end
        return false
    end

    local invoked, err = pcall(function()
        remote:InvokeServer(command)
    end)

    if not invoked then
        if not warned[command] then
            warned[command] = true
            warn("[chicken-farm] " .. command .. " failed: " .. tostring(err))
        end
        return false
    end

    return true
end

local function startLoop(kind, command)
    if loops[kind].thread then
        return
    end

    loops[kind].thread = task.spawn(function()
        while state[kind] do
            invokePaper(command)
            task.wait(LOOP_INTERVAL)
        end
        loops[kind].thread = nil
    end)
end

local function stopLoop(kind)
    state[kind] = false
    local thread = loops[kind].thread
    if thread then
        pcall(task.cancel, thread)
        loops[kind].thread = nil
    end
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm",
    LoadingTitle = "Chicken Farm",
    LoadingSubtitle = "auto deposit + collect",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = true,
        FolderName = "Scrieopta",
        FileName = "ChickenFarm",
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Main", 4483362458)

MainTab:CreateSection("Farm")

local function createActionToggle(title, kind, command, flag)
    return MainTab:CreateToggle({
        Name = title,
        CurrentValue = false,
        Flag = flag,
        Callback = function(enabled)
            state[kind] = enabled
            if enabled then
                startLoop(kind, command)
            else
                stopLoop(kind)
            end

            Rayfield:Notify({
                Title = title,
                Content = enabled
                    and ("looping every " .. LOOP_INTERVAL .. "s")
                    or "stopped",
                Duration = 2,
                Image = 4483362458,
            })
        end,
    })
end

createActionToggle("Auto Deposit Eggs", "depositEggs", DEPOSIT_COMMAND, "depositEggs")
createActionToggle("Auto Collect Cash", "collectCash", COLLECT_COMMAND, "collectCash")

MainTab:CreateSection("Session")

local function teardown()
    stopLoop("depositEggs")
    stopLoop("collectCash")

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmAuto and shared.ChickenFarmAuto.destroy == teardown then
        shared.ChickenFarmAuto = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmAuto = { destroy = teardown }
