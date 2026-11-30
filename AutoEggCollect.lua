--[[
    Chicken Farm — Auto Egg Collect  (v2: no-teleport modes)
    Built against the build in ChickenFarm.zip.

    Harvest path, confirmed from the game's own client:
      StarterPlayerScripts > Game > Eggs > CollectEgg()
        Paper.Network.FireServer("Collect Egg", eggUid)
      Network.FireServer -> ReplicatedStorage.Paper.Remotes.__remoteevent:FireServer(name, ...)
      The remote is a bare pass-through: no packing, no nonce, no signature.

    Three ways to reach an egg, set by CONFIG.MODE:
      "Fire"  — fire the remote from where you stand. No movement at all.
      "Walk"  — Humanoid:MoveTo the egg, fire on arrival. Zero CFrame abuse.
      "Pull"  — PivotTo the egg onto your character, then fire.

    Egg world objects: workspace.Eggs
      model.Name             = egg UID (exactly the string the server wants back)
      Attribute "Tier"       = 1..N (chicken tier)
      Attribute "Type"       = 1 Normal, 2 Golden, 3 Diamond, 4 Rainbow, 5 Void
      Attribute "Gems"       = optional gem payload
      Attribute "LuckyBlock" = present only on dropped lucky blocks (skipped here)

    Run as a LocalScript (executor, or Studio under StarterPlayerScripts).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

-- ── config ──────────────────────────────────────────────────────────────────
local CONFIG = {
    MODE                = "Walk",  -- "Fire" | "Walk" | "Pull"

    TOGGLE_KEY          = Enum.KeyCode.RightShift,
    ENABLED_ON_START    = true,

    -- Fire mode: how far away the remote still gets fired from.
    FIRE_REACH          = math.huge,
    -- Walk mode: stop and fire once this close (you can touch at ~1.5).
    WALK_STOP           = 2.5,
    -- Walk mode: give up on an egg that can't be reached after this long.
    WALK_TIMEOUT        = 5.0,
    WALK_REPATH         = 0.4,
    -- Pull mode: how far to yank an egg in before firing.
    PULL_OFFSET         = Vector3.new(0, 1.5, 0),
    PULL_SETTLE         = 0.12,

    COLLECT_DELAY       = 0.07,  -- min seconds between remote fires
    SCAN_INTERVAL       = 0.15,  -- idle poll when no eggs are up

    IGNORE_LUCKY_BLOCKS = true,  -- dropped lucky blocks share workspace.Eggs
    IGNORE_WEATHER      = false, -- set true to skip weather eggs
    DESTROY_LOCAL       = true,  -- mirror the stock client: egg vanishes for you

    VERIFY              = true,  -- sample stats after each fire to score the server
    VERIFY_DELAY        = 0.45,
    SHOW_UI             = true,
}

-- Rarity weighting, from ReplicatedStorage.Tables.Collectables.Egg.Types.
local PRIORITY = { [1] = 1, [2] = 2, [3] = 3, [4] = 4, [5] = 5 }

-- Stats that move when a collect lands. Whichever exists gets sampled.
local PROBE_STATS = { "EggsProcessing", "EggsCollected", "TotalEggs", "Cash" }

-- ── refs ────────────────────────────────────────────────────────────────────
local Player = Players.LocalPlayer

local Paper = ReplicatedStorage:WaitForChild("Paper", 30)
assert(Paper, "[AutoEgg] ReplicatedStorage.Paper never replicated")
local Remotes = Paper:WaitForChild("Remotes", 30)
assert(Remotes, "[AutoEgg] ReplicatedStorage.Paper.Remotes missing")
local RemoteEvent = Remotes:WaitForChild("__remoteevent", 30)
assert(RemoteEvent, "[AutoEgg] __remoteevent missing — game update likely")

local EggFolder = workspace:WaitForChild("Eggs", 30)
assert(EggFolder, "[AutoEgg] workspace.Eggs missing")

-- Same module the game already loaded; require is cached, no second copy.
local statsModule = nil
do
    local ok, module = pcall(require, Paper)
    if ok and type(module) == "table" and module.Stats then
        statsModule = module.Stats
    end
end

-- ── state ───────────────────────────────────────────────────────────────────
local enabled = CONFIG.ENABLED_ON_START
local lastFire = 0
local collected = 0
local accepted, rejected = 0, 0
local failures = 0
local skipped = {}    -- egg -> os.clock() it was given up on
local walkTarget = nil
local walkStarted = 0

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
    return character, hrp, humanoid
end

local function getEggPosition(egg)
    local part = egg.PrimaryPart or egg:FindFirstChild("Hitbox") or egg:FindFirstChild("Hitbox", true)
    if part and part:IsA("BasePart") then
        return part.Position
    end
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
    if egg:GetAttribute("Tier") == nil then
        return false
    end
    if CONFIG.IGNORE_LUCKY_BLOCKS and egg:GetAttribute("LuckyBlock") ~= nil then
        return false
    end
    if CONFIG.IGNORE_WEATHER and egg:GetAttribute("Weather") ~= nil then
        return false
    end
    if skipped[egg] then
        return false
    end
    return true
end

local function statSnapshot()
    local snapshot = {}
    if not statsModule then
        return snapshot
    end
    for _, name in ipairs(PROBE_STATS) do
        local ok, value = pcall(statsModule.GetValue, statsModule, name)
        if ok and type(value) == "number" then
            snapshot[name] = value
        end
    end
    return snapshot
end

local function verify(before)
    if not CONFIG.VERIFY or next(before) == nil then
        return
    end
    task.delay(CONFIG.VERIFY_DELAY, function()
        local after = statSnapshot()
        for name, value in pairs(before) do
            if after[name] and after[name] ~= value then
                accepted += 1
                return
            end
        end
        rejected += 1
    end)
end

-- Rarest first, nearest first inside a rarity band.
local function scan(hrp, reach)
    local candidates = {}

    for _, egg in ipairs(EggFolder:GetChildren()) do
        if isEligible(egg) then
            local position = getEggPosition(egg)
            if position then
                local distance = (hrp.Position - position).Magnitude
                if distance <= reach then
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

local function fireCollect(egg)
    local before = statSnapshot()
    RemoteEvent:FireServer("Collect Egg", egg.Name)
    lastFire = os.clock()
    collected += 1
    verify(before)
    if CONFIG.DESTROY_LOCAL then
        egg:Destroy()
    end
end

-- ── modes ───────────────────────────────────────────────────────────────────

-- Fire: no movement. Correct if the server trusts the uid alone.
local function stepFire(hrp)
    local candidates = scan(hrp, CONFIG.FIRE_REACH)
    if #candidates == 0 then
        return false
    end
    fireCollect(candidates[1].Egg)
    return true
end

-- Walk: legit travel. Correct if the server checks distance or line of sight.
local function stepWalk(hrp, humanoid)
    local candidates = scan(hrp, math.huge)
    local target = candidates[1]
    if not target then
        walkTarget = nil
        return false
    end

    if target.Distance <= CONFIG.WALK_STOP then
        humanoid:MoveTo(hrp.Position)   -- brake
        walkTarget = nil
        fireCollect(target.Egg)
        return true
    end

    if walkTarget ~= target.Egg or os.clock() - walkStarted > CONFIG.WALK_REPATH then
        walkTarget = target.Egg
        walkStarted = os.clock()
        humanoid:MoveTo(target.Position)
    end

    -- Nothing arrived: unreachable (behind a fence, other plot, floating).
    if os.clock() - walkStarted > CONFIG.WALK_TIMEOUT then
        skipped[target.Egg] = os.clock()
        walkTarget = nil
        task.delay(15, function()
            skipped[target.Egg] = nil
        end)
    end

    return true
end

-- Pull: bring the egg to you. Client-side pivot of a client-owned model.
local function stepPull(hrp)
    local candidates = scan(hrp, math.huge)
    local target = candidates[1]
    if not target then
        return false
    end
    if target.Distance > CONFIG.WALK_STOP then
        local ok = pcall(function()
            target.Egg:PivotTo(CFrame.new(hrp.Position + CONFIG.PULL_OFFSET))
        end)
        if not ok then
            skipped[target.Egg] = os.clock()
            return true
        end
        task.wait(CONFIG.PULL_SETTLE)
    end
    -- The game's own Touched handler will usually fire here too; the uid is
    -- consumed once server-side, so a duplicate fire is a no-op.
    fireCollect(target.Egg)
    return true
end

-- ── main loop ───────────────────────────────────────────────────────────────
task.spawn(function()
    while true do
        if not enabled then
            task.wait(0.25)
            continue
        end

        local _, hrp, humanoid = getCharacter()
        if not hrp then
            task.wait(0.5)
            continue
        end

        local gap = CONFIG.COLLECT_DELAY - (os.clock() - lastFire)
        if gap > 0 then
            task.wait(gap)
            continue
        end

        local ok, busy = pcall(function()
            if CONFIG.MODE == "Fire" then
                return stepFire(hrp)
            elseif CONFIG.MODE == "Walk" then
                return stepWalk(hrp, humanoid)
            elseif CONFIG.MODE == "Pull" then
                return stepPull(hrp)
            end
            return false
        end)

        if not ok then
            failures += 1
            warn("[AutoEgg] step failed: " .. tostring(busy))
            task.wait(0.25)
        elseif not busy then
            task.wait(CONFIG.SCAN_INTERVAL)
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
        walkTarget = nil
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
        panel.Size = UDim2.fromOffset(210, 56)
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
        title.Parent = panel

        local status = Instance.new("TextLabel")
        status.BackgroundTransparency = 1
        status.Position = UDim2.fromOffset(12, 27)
        status.Size = UDim2.new(1, -24, 0, 16)
        status.Font = Enum.Font.Gotham
        status.TextSize = 12
        status.TextXAlignment = Enum.TextXAlignment.Left
        status.TextColor3 = Color3.fromRGB(160, 160, 170)
        status.Parent = panel

        while true do
            title.Text = ("AUTO EGGS · %s · %s"):format(CONFIG.MODE:upper(), enabled and "ON" or "OFF")
            title.TextColor3 = enabled and Color3.fromRGB(120, 235, 160) or Color3.fromRGB(235, 120, 120)
            stroke.Color = enabled and Color3.fromRGB(80, 220, 140) or Color3.fromRGB(235, 120, 120)

            local line = ("%d sent · ok %d · no %d"):format(collected, accepted, rejected)
            if failures > 0 then
                line = line .. (" · err %d"):format(failures)
            end
            if CONFIG.VERIFY and not statsModule then
                line = line .. " · stats n/a"
            end
            status.Text = line

            task.wait(0.2)
        end
    end)
end
