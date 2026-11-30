-- Chicken Farm — waypoint walk loop (Rayfield UI)
-- Walks the character through four positions in order, then back to pos1.
-- Movement is Humanoid:MoveTo (real walking, no teleport), with a reach check
-- and a per-waypoint timeout so a blocked path never hangs the loop.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/walk_loop.lua"))()

local Players = game:GetService("Players")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

if shared.ChickenFarmWalk then
    pcall(shared.ChickenFarmWalk.destroy)
    shared.ChickenFarmWalk = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm-walk] library load failed: " .. tostring(Rayfield))
    return
end

local WAYPOINTS = {
    Vector3.new(-1, 2, -148),  -- pos1
    Vector3.new(-1, 2, -154),   -- pos2
    Vector3.new(-10, 2, -154), -- pos3
    Vector3.new(-10, 2, -148), -- pos4
}

local WAYPOINT_TIMEOUT = 12
local REACH_DISTANCE = 4

local state = {
    auto = false,
    walking = false,
    pause = 0.2,
}

local walkThread = nil
local statusParagraph = nil

local function updateStatus(text)
    if not statusParagraph then
        return
    end

    statusParagraph:Set({
        Title = "Status",
        Content = string.format(
            "%s\nmode: %s\npause: %.1fs",
            text or "idle",
            state.auto and "loop" or "once",
            state.pause
        ),
    })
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

        if (root.Position - position).Magnitude <= REACH_DISTANCE then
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

-- One pass over the waypoint list, then wraps back to pos1.
local function runWalkLoop()
    if walkThread then
        return
    end

    walkThread = task.spawn(function()
        repeat
            for index, waypoint in ipairs(WAYPOINTS) do
                if not state.walking then
                    break
                end

                updateStatus(string.format("walking to pos%d", index))
                local reached = walkTo(waypoint, WAYPOINT_TIMEOUT)

                if not state.walking then
                    break
                end

                updateStatus(string.format(
                    "%s pos%d",
                    reached and "reached" or "missed",
                    index
                ))

                task.wait(state.pause)
            end
        until not state.walking or not state.auto

        state.walking = false
        updateStatus("idle")
        walkThread = nil
    end)
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm Walk",
    LoadingTitle = "Chicken Farm Walk",
    LoadingSubtitle = "waypoint loop",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Walk", 4483362458)

MainTab:CreateSection("Waypoints")

statusParagraph = MainTab:CreateParagraph({
    Title = "Status",
    Content = "idle",
})

MainTab:CreateSlider({
    Name = "Pause between points",
    Range = { 0, 2 },
    Increment = 0.1,
    Suffix = "s",
    CurrentValue = state.pause,
    Flag = "pause",
    Callback = function(value)
        state.pause = value
        updateStatus()
    end,
})

MainTab:CreateToggle({
    Name = "Auto Walk Loop",
    CurrentValue = false,
    Flag = "autoWalk",
    Callback = function(enabled)
        state.auto = enabled
        state.walking = enabled

        if enabled then
            runWalkLoop()
        else
            stopMovement()
        end

        Rayfield:Notify({
            Title = "Auto Walk",
            Content = enabled and "walking pos1 → pos4 → pos1" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateButton({
    Name = "Walk once",
    Callback = function()
        if state.walking then
            Rayfield:Notify({
                Title = "Walk",
                Content = "already walking",
                Duration = 2,
                Image = 4483362458,
            })
            return
        end

        state.auto = false
        state.walking = true
        runWalkLoop()
    end,
})

MainTab:CreateButton({
    Name = "Stop movement",
    Callback = function()
        state.walking = false
        state.auto = false
        stopMovement()
        updateStatus("stopped")
    end,
})

MainTab:CreateSection("Session")

local function teardown()
    state.walking = false
    state.auto = false

    if walkThread then
        pcall(task.cancel, walkThread)
        walkThread = nil
    end

    stopMovement()

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmWalk and shared.ChickenFarmWalk.destroy == teardown then
        shared.ChickenFarmWalk = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmWalk = { destroy = teardown }
