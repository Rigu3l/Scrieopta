--[[
    Chicken Farm — Auto Egg Collect
    Built against the build in ChickenFarm.zip.

    Harvest path, confirmed from the game's own client:
      StarterPlayerScripts > Game > Eggs > CollectEgg()
        Paper.Network.FireServer("Collect Egg", eggUid)
      Network.FireServer -> ReplicatedStorage.Paper.Remotes.__remoteevent:FireServer(name, ...)
      The remote is a bare pass-through: no packing, no nonce, no signature.

    Egg world objects: workspace.Eggs
      model.Name        = egg UID (exactly the string the server wants back)
      Attribute "Tier"    = 1..N (chicken tier)
      Attribute "Type"    = 1 Normal, 2 Golden, 3 Diamond, 4 Rainbow, 5 Void
      Attribute "Gems"    = optional gem payload
      Attribute "Limited" = optional (event eggs)
      Attribute "Weather" = optional (weather eggs)
      Attribute "LuckyBlock" = present only on dropped lucky blocks (skipped here)

    Run as a LocalScript (executor, or Studio under StarterPlayerScripts).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

-- ── config ──────────────────────────────────────────────────────────────────
local CONFIG = {
    TOGGLE_KEY          = Enum.KeyCode.RightShift,
    ENABLED_ON_START    = true,

    MAX_REACH           = 8.0,   -- studs: collect in place, no hop needed
    TELEPORT            = true,  -- hop to eggs outside MAX_REACH
    TELEPORT_HEIGHT     = 3.0,   -- studs above the egg to land at
    TELEPORT_DWELL      = 0.08,  -- let the server see the new position first
    RESTORE_POSITION    = true,  -- return to where you were after a hop

    COLLECT_DELAY       = 0.07,  -- min seconds between remote fires
    SCAN_INTERVAL       = 0.15,  -- idle poll when no eggs are up

    IGNORE_LUCKY_BLOCKS = true,  -- dropped lucky blocks share workspace.Eggs
    IGNORE_WEATHER      = false, -- set true to skip weather eggs
    DESTROY_LOCAL       = true,  -- mirror the stock client: egg vanishes for you
    SHOW_UI             = true,
}

-- Rarity weighting, from ReplicatedStorage.Tables.Collectables.Egg.Types.
-- Higher number wins when two eggs are up at once.
local PRIORITY = { [1] = 1, [2] = 2, [3] = 3, [4] = 4, [5] = 5 }

-- ── services and refs ───────────────────────────────────────────────────────
local Player = Players.LocalPlayer

local Paper = ReplicatedStorage:WaitForChild("Paper", 30)
assert(Paper, "[AutoEgg] ReplicatedStorage.Paper never replicated")
local Remotes = Paper:WaitForChild("Remotes", 30)
assert(Remotes, "[AutoEgg] ReplicatedStorage.Paper.Remotes missing")
local RemoteEvent = Remotes:WaitForChild("__remoteevent", 30)
assert(RemoteEvent, "[AutoEgg] __remoteevent missing — game update likely")

local EggFolder = workspace:WaitForChild("Eggs", 30)
assert(EggFolder, "[AutoEgg] workspace.Eggs missing")

-- ── state ───────────────────────────────────────────────────────────────────
local enabled = CONFIG.ENABLED_ON_START
local lastFire = 0
local collected = 0
local failures = 0

-- ── helpers ─────────────────────────────────────────────────────────────────
local function getCharacter()
    local character = Player.Character
    if not character then
        return nil
    end
    local hrp = character:FindFirstChild("HumanoidRootPart")
    local humanoid = character:FindFirstChildOfClass("Humanoid")
    if not hrp or not humanoid or humanoid.Health <= 0 then
        return nil
    end
    return character, hrp
end

local function getEggPosition(egg)
    local part = egg.PrimaryPart or egg:FindFirstChild("Hitbox") or egg:FindFirstChild("Hitbox", true)
    if part and part:IsA("BasePart") then
        return part.Position
    end
    -- Every stock egg ships a PrimaryPart; this is the fallback only.
    local ok, pivot = pcall(function()
        return egg:GetPivot()
    end)
    if ok and pivot then
        return pivot.Position
    end
    return nil
end

local function isEligible(egg)
    if not egg.Parent or not egg:IsA("Model") then
        return false
    end
    -- Real eggs always carry Tier; lucky blocks do not, but they carry LuckyBlock.
    if egg:GetAttribute("Tier") == nil then
        return false
    end
    if CONFIG.IGNORE_LUCKY_BLOCKS and egg:GetAttribute("LuckyBlock") ~= nil then
        return false
    end
    if CONFIG.IGNORE_WEATHER and egg:GetAttribute("Weather") ~= nil then
        return false
    end
    return true
end

-- Rarest first, nearest first inside a rarity band.
local function scan(hrp)
    local candidates = {}

    for _, egg in ipairs(EggFolder:GetChildren()) do
        if isEligible(egg) then
            local position = getEggPosition(egg)
            if position then
                local distance = (hrp.Position - position).Magnitude
                if distance <= CONFIG.MAX_REACH or CONFIG.TELEPORT then
                    table.insert(candidates, {
                        Egg = egg,
                        Position = position,
                        Distance = distance,
                        Priority = PRIORITY[egg:GetAttribute("Type") or 1] or 1,
                    })
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        if a.Priority ~= b.Priority then
            return a.Priority > b.Priority
        end
        return a.Distance < b.Distance
    end)

    return candidates
end

local function collect(entry, hrp)
    local egg = entry.Egg
    if not egg.Parent then
        return false
    end

    local restore = nil

    if entry.Distance > CONFIG.MAX_REACH then
        if not CONFIG.TELEPORT then
            return false
        end
        restore = hrp.CFrame
        hrp.CFrame = CFrame.new(entry.Position + Vector3.new(0, CONFIG.TELEPORT_HEIGHT, 0))
        -- Position replicates to the server on its own tick; firing on the same
        -- frame a distance check exists will get rejected.
        task.wait(CONFIG.TELEPORT_DWELL)
        if not egg.Parent then
            if restore and CONFIG.RESTORE_POSITION then
                hrp.CFrame = restore
            end
            return false
        end
    end

    RemoteEvent:FireServer("Collect Egg", egg.Name)
    lastFire = os.clock()
    collected += 1

    if CONFIG.DESTROY_LOCAL then
        egg:Destroy()
    end

    if restore and CONFIG.RESTORE_POSITION then
        hrp.CFrame = restore
    end

    return true
end

-- ── main loop ───────────────────────────────────────────────────────────────
task.spawn(function()
    while true do
        if not enabled then
            task.wait(0.25)
            continue
        end

        local _, hrp = getCharacter()
        if not hrp then
            task.wait(0.5)
            continue
        end

        local candidates = scan(hrp)

        if #candidates == 0 then
            task.wait(CONFIG.SCAN_INTERVAL)
            continue
        end

        local gap = CONFIG.COLLECT_DELAY - (os.clock() - lastFire)
        if gap > 0 then
            task.wait(gap)
        end

        local ok, err = pcall(collect, candidates[1], hrp)
        if not ok then
            failures += 1
            warn("[AutoEgg] collect failed: " .. tostring(err))
            task.wait(0.25)
        end
    end
end)

-- ── toggle + readout ────────────────────────────────────────────────────────
UserInputService.InputBegan:Connect(function(input, processed)
    if processed then
        return
    end
    if input.KeyCode == CONFIG.TOGGLE_KEY then
        enabled = not enabled
    end
end)

if CONFIG.SHOW_UI then
    task.spawn(function()
        local playerGui = Player:WaitForChild("PlayerGui", 20)
        if not playerGui then
            return
        end

        local gui = Instance.new("ScreenGui")
        gui.Name = "AutoEggCollect"
        gui.ResetOnSpawn = false
        gui.IgnoreGuiInset = true
        gui.Parent = playerGui

        local panel = Instance.new("Frame")
        panel.Name = "Panel"
        panel.AnchorPoint = Vector2.new(1, 0)
        panel.Position = UDim2.new(1, -14, 0, 86)
        panel.Size = UDim2.fromOffset(196, 56)
        panel.BackgroundColor3 = Color3.fromRGB(20, 20, 24)
        panel.BackgroundTransparency = 0.12
        panel.BorderSizePixel = 0
        panel.Parent = gui

        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 8)
        corner.Parent = panel

        local stroke = Instance.new("UIStroke")
        stroke.Color = Color3.fromRGB(80, 220, 140)
        stroke.Thickness = 1
        stroke.Transparency = 0.4
        stroke.Parent = panel

        local title = Instance.new("TextLabel")
        title.BackgroundTransparency = 1
        title.Position = UDim2.fromOffset(12, 7)
        title.Size = UDim2.new(1, -24, 0, 18)
        title.Font = Enum.Font.GothamBold
        title.TextSize = 13
        title.TextXAlignment = Enum.TextXAlignment.Left
        title.TextColor3 = Color3.fromRGB(120, 235, 160)
        title.Text = "AUTO EGGS  ·  ON"
        title.Parent = panel

        local status = Instance.new("TextLabel")
        status.BackgroundTransparency = 1
        status.Position = UDim2.fromOffset(12, 27)
        status.Size = UDim2.new(1, -24, 0, 16)
        status.Font = Enum.Font.Gotham
        status.TextSize = 12
        status.TextXAlignment = Enum.TextXAlignment.Left
        status.TextColor3 = Color3.fromRGB(160, 160, 170)
        status.Text = "collected 0"
        status.Parent = panel

        while true do
            title.Text = "AUTO EGGS  ·  " .. (enabled and "ON" or "OFF")
            title.TextColor3 = enabled and Color3.fromRGB(120, 235, 160) or Color3.fromRGB(235, 120, 120)
            stroke.Color = enabled and Color3.fromRGB(80, 220, 140) or Color3.fromRGB(235, 120, 120)

            local line = ("collected %d  ·  %s"):format(collected, CONFIG.TOGGLE_KEY.Name)
            if failures > 0 then
                line = line .. ("  ·  err %d"):format(failures)
            end
            status.Text = line

            task.wait(0.2)
        end
    end)
end
