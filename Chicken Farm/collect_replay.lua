-- Chicken Farm — Collect Egg replay (Rayfield UI)
-- Replays the call the game makes when you touch an egg:
--   ReplicatedStorage.Paper.Remotes.__remoteevent:FireServer("Collect Egg", tostring(id))
-- arg 2 is either the egg's own id or an anti-replay counter — it increments on
-- every collection either way. This tool tests both patterns:
--   repeat mode    → same id every fire
--   increment mode → id + 1 every fire
--
-- Watch the egg/cash counter while it runs:
--   rises in repeat mode    → server does not dedupe ids (dupe)
--   rises in increment mode → server accepts a walking id (burst collect)
--   never rises             → server validates the egg or distance; radius is server-side
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/collect_replay.lua"))()

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local shared = getgenv and getgenv() or _G

if shared.ChickenFarmCollect then
    pcall(shared.ChickenFarmCollect.destroy)
    shared.ChickenFarmCollect = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm-replay] library load failed: " .. tostring(Rayfield))
    return
end

local collect = {
    running = false,
    increment = true,
    interval = 0.5,
    id = 2492,
}

local firedCount = 0
local warnedMissing = false
local warnedInvalid = false
local loopThread = nil
local statusParagraph = nil

local function resolveRemote()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remoteevent")

    if remote and remote:IsA("RemoteEvent") then
        return remote
    end
    return nil
end

local function updateStatus()
    if not statusParagraph then
        return
    end

    statusParagraph:Set({
        Title = "Status",
        Content = string.format(
            "fired: %d\nid: %d\nmode: %s\ninterval: %.1fs",
            firedCount,
            collect.id,
            collect.increment and "increment" or "repeat",
            collect.interval
        ),
    })
end

local function fireOnce()
    local remote = resolveRemote()
    if not remote then
        if not warnedMissing then
            warnedMissing = true
            warn("[chicken-farm-replay] ReplicatedStorage.Paper.Remotes.__remoteevent not found; retrying")
        end
        return false
    end

    local id = math.floor(collect.id)
    local sent, err = pcall(function()
        remote:FireServer("Collect Egg", tostring(id))
    end)

    if not sent then
        warn("[chicken-farm-replay] FireServer failed: " .. tostring(err))
        return false
    end

    firedCount = firedCount + 1

    if collect.increment then
        collect.id = id + 1
    end

    updateStatus()
    return true
end

local function startLoop()
    if loopThread then
        return
    end

    loopThread = task.spawn(function()
        while collect.running do
            fireOnce()
            task.wait(collect.interval)
        end
        loopThread = nil
    end)
end

local function stopLoop()
    collect.running = false
    if loopThread then
        pcall(task.cancel, loopThread)
        loopThread = nil
    end
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm Collect",
    LoadingTitle = "Chicken Farm Collect",
    LoadingSubtitle = "egg replay probe",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Collect", 4483362458)

MainTab:CreateSection("Egg replay")

statusParagraph = MainTab:CreateParagraph({
    Title = "Status",
    Content = "idle — 0 fired",
})

MainTab:CreateInput({
    Name = "Egg id (arg 2)",
    CurrentValue = tostring(collect.id),
    PlaceholderText = "2492",
    Callback = function(text)
        local value = tonumber(text)

        if value and value >= 0 and value < 1e15 then
            collect.id = math.floor(value)
            updateStatus()
            return
        end

        if not warnedInvalid then
            warnedInvalid = true
            warn("[chicken-farm-replay] egg id must be a non-negative number")
        end
    end,
})

MainTab:CreateToggle({
    Name = "Increment id each fire",
    CurrentValue = true,
    Flag = "increment",
    Callback = function(enabled)
        collect.increment = enabled
        updateStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Interval",
    Range = { 0.1, 2 },
    Increment = 0.1,
    Suffix = "s",
    CurrentValue = 0.5,
    Flag = "interval",
    Callback = function(value)
        collect.interval = value
        updateStatus()
    end,
})

MainTab:CreateToggle({
    Name = "Auto Collect Egg",
    CurrentValue = false,
    Flag = "autoCollect",
    Callback = function(enabled)
        collect.running = enabled
        if enabled then
            startLoop()
        else
            stopLoop()
        end

        Rayfield:Notify({
            Title = "Auto Collect Egg",
            Content = enabled
                and ("firing every " .. string.format("%.1f", collect.interval) .. "s")
                or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateButton({
    Name = "Fire once",
    Callback = function()
        fireOnce()
    end,
})

MainTab:CreateButton({
    Name = "Reset counter",
    Callback = function()
        firedCount = 0
        updateStatus()
    end,
})

MainTab:CreateSection("Session")

local function teardown()
    stopLoop()

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmCollect and shared.ChickenFarmCollect.destroy == teardown then
        shared.ChickenFarmCollect = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmCollect = { destroy = teardown }
