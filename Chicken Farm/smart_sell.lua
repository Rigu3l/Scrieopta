-- Chicken Farm — Smart Sell Speed (Rayfield UI)
-- Keeps processing speed at >= N% of the queued eggs.
--
--   queue = number of eggs waiting to sell
--   speed = eggs processed per second
--   target = ceil(queue * ratio / 100)
--   while speed < target, invoke "Upgrade Process Level" once per second
--
-- The client does not expose these two numbers as a fixed API, so the tool reads
-- them in this order:
--   1. numeric fields from Paper remote broadcasts (key name matched)
--   2. numeric TextLabels in PlayerGui (path name matched)
-- Set "Queue field" / "Speed field" to the short key shown in the Detected
-- fields list when auto-detection picks the wrong one.
--
-- Start with Dry run ON: it computes and shows everything, upgrades nothing.
-- Turn Dry run off only after queue/speed read correctly.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/smart_sell.lua"))()

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

if shared.ChickenFarmSmartSell then
    pcall(shared.ChickenFarmSmartSell.destroy)
    shared.ChickenFarmSmartSell = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[smart-sell] library load failed: " .. tostring(Rayfield))
    return
end

local TICK_INTERVAL = 1
local MAX_FIELD_ENTRIES = 40

local smart = {
    running = false,
    dryRun = true,
    ratio = 10,
    upgradeCap = 25,
    upgrades = 0,
    queue = nil,
    speed = nil,
    queuePath = nil,
    speedPath = nil,
}

local queueOverride = ""
local speedOverride = ""

-- fieldByShort[shortKeyLower] = { key, path, value, at }
local fieldByShort = {}

local function flatten(value, path, out, depth)
    if depth > 5 or #out >= MAX_FIELD_ENTRIES * 4 then
        return
    end

    if type(value) == "number" then
        out[#out + 1] = { path = path, key = path:match("([^%.]+)$") or path, value = value }
        return
    end

    if type(value) == "table" then
        for key, nested in pairs(value) do
            if #out >= MAX_FIELD_ENTRIES * 4 then
                return
            end

            if type(key) == "string" or type(key) == "number" then
                local segment = tostring(key)
                local nextPath = path == "" and segment or (path .. "." .. segment)
                flatten(nested, nextPath, out, depth + 1)
            end
        end
    end
end

local function ingestField(entry)
    local shortKey = string.lower(entry.key)

    if shortKey == "" then
        return
    end

    fieldByShort[shortKey] = {
        key = entry.key,
        path = entry.path,
        value = entry.value,
        at = os.clock(),
    }
end

local function watchRemotes()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")

    if not remotes then
        return
    end

    for _, remote in ipairs(remotes:GetChildren()) do
        if remote:IsA("RemoteEvent") then
            remote.OnClientEvent:Connect(function(...)
                local packed = table.pack(...)
                local found = {}

                for index = 1, packed.n do
                    flatten(packed[index], "", found, 0)
                end

                for _, entry in ipairs(found) do
                    ingestField(entry)
                end
            end)
        end
    end
end

local SUFFIX = { k = 1e3, m = 1e6, b = 1e9, t = 1e12 }

local function parseNumber(text)
    if type(text) ~= "string" then
        return nil
    end

    local cleaned = text:gsub(",", "")
    local digits, suffix = cleaned:match("(%d+%.?%d*)%s*([kKmMbBtT]?)")

    if not digits then
        return nil
    end

    local value = tonumber(digits)
    if not value then
        return nil
    end

    if suffix ~= "" then
        value = value * (SUFFIX[string.lower(suffix)] or 1)
    end

    return value
end

local function findField(patterns)
    for _, pattern in ipairs(patterns) do
        local best = nil

        for _, entry in pairs(fieldByShort) do
            if string.find(string.lower(entry.key), pattern, 1, true) then
                if not best or entry.at > best.at then
                    best = entry
                end
            end
        end

        if best then
            return best
        end
    end

    return nil
end

local function overrideField(name)
    if name == "" then
        return nil
    end

    return fieldByShort[string.lower(name)]
end

local function scanGui()
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not playerGui then
        return nil, nil
    end

    local bestQueue = nil
    local bestSpeed = nil

    for _, descendant in ipairs(playerGui:GetDescendants()) do
        if descendant:IsA("TextLabel") and descendant.Visible then
            local path = descendant:GetFullName()
            local lowered = string.lower(path)

            if not string.find(lowered, "rayfield", 1, true)
                and not string.find(lowered, "scrieopta", 1, true)
            then
                local value = parseNumber(descendant.Text)

                if value then
                    if string.find(lowered, "queue", 1, true)
                        or string.find(lowered, "waiting", 1, true)
                        or string.find(lowered, "pending", 1, true)
                    then
                        if not bestQueue or value > bestQueue.value then
                            bestQueue = { value = value, path = path }
                        end
                    elseif string.find(lowered, "speed", 1, true)
                        or string.find(lowered, "process", 1, true)
                        or string.find(descendant.Text, "/s", 1, true)
                    then
                        if not bestSpeed then
                            bestSpeed = { value = value, path = path }
                        end
                    end
                end
            end
        end
    end

    return bestQueue, bestSpeed
end

local function readData()
    smart.queue = nil
    smart.speed = nil
    smart.queuePath = nil
    smart.speedPath = nil

    local queueEntry = overrideField(queueOverride)
        or findField({ "queuedeggs", "eggqueue", "queue", "queued", "pending", "waiting", "unsold" })
    local speedEntry = overrideField(speedOverride)
        or findField({ "sellspeed", "processspeed", "sellrate", "processrate", "eggspeed", "persecond", "speed" })

    if queueEntry then
        smart.queue = queueEntry.value
        smart.queuePath = "field " .. queueEntry.key
    end

    if speedEntry then
        smart.speed = speedEntry.value
        smart.speedPath = "field " .. speedEntry.key
    end

    if not smart.queue or not smart.speed then
        local guiQueue, guiSpeed = scanGui()

        if not smart.queue and guiQueue then
            smart.queue = guiQueue.value
            smart.queuePath = "gui " .. guiQueue.path
        end

        if not smart.speed and guiSpeed then
            smart.speed = guiSpeed.value
            smart.speedPath = "gui " .. guiSpeed.path
        end
    end
end

local function resolveRemote()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remotefunction")

    if remote and remote:IsA("RemoteFunction") then
        return remote
    end
    return nil
end

local function invokeCommand(command)
    local remote = resolveRemote()
    if not remote then
        return false
    end

    local invoked = pcall(function()
        remote:InvokeServer(command)
    end)

    return invoked
end

local Window = Rayfield:CreateWindow({
    Name = "Smart Sell Speed",
    LoadingTitle = "Smart Sell Speed",
    LoadingSubtitle = "queue-aware upgrades",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Sell", 4483362458)

MainTab:CreateSection("Live data")

local statusParagraph = MainTab:CreateParagraph({
    Title = "Run status",
    Content = "idle — press Read now",
})

local fieldsParagraph = MainTab:CreateParagraph({
    Title = "Detected fields",
    Content = "no numeric fields seen yet",
})

local function updateFields()
    local names = {}
    for key in pairs(fieldByShort) do
        names[#names + 1] = key
    end
    table.sort(names)

    local lines = {}
    for index = 1, math.min(#names, 10) do
        local entry = fieldByShort[names[index]]
        lines[#lines + 1] = string.format("%s = %s", entry.key, tostring(entry.value))
    end

    fieldsParagraph:Set({
        Title = "Detected fields",
        Content = #lines > 0 and table.concat(lines, "\n") or "no numeric fields seen yet",
    })
end

local function updateStatus()
    local target = nil
    if smart.queue then
        target = math.max(1, math.ceil(smart.queue * smart.ratio / 100))
    end

    statusParagraph:Set({
        Title = "Run status",
        Content = string.format(
            "queue: %s%s\nspeed: %s%s\ntarget: %s\nratio: %d%%\nupgrades: %d/%d\nmode: %s",
            smart.queue and tostring(smart.queue) or "?",
            smart.queuePath and ("  (" .. smart.queuePath .. ")") or "",
            smart.speed and tostring(smart.speed) or "?",
            smart.speedPath and ("  (" .. smart.speedPath .. ")") or "",
            target and tostring(target) or "?",
            smart.ratio,
            smart.upgrades,
            smart.upgradeCap,
            smart.dryRun and "dry run" or "live"
        ),
    })
end

local function tick()
    readData()

    if smart.queue and smart.speed then
        local target = math.max(1, math.ceil(smart.queue * smart.ratio / 100))

        if smart.speed < target and smart.upgrades < smart.upgradeCap then
            if not smart.dryRun then
                if invokeCommand("Upgrade Process Level") then
                    smart.upgrades = smart.upgrades + 1
                end
            end
        end
    end

    updateStatus()
    updateFields()
end

local tickThread = nil

local function startTick()
    if tickThread then
        return
    end

    tickThread = task.spawn(function()
        while smart.running do
            tick()
            task.wait(TICK_INTERVAL)
        end
        tickThread = nil
    end)
end

local function stopTick()
    smart.running = false

    if tickThread then
        pcall(task.cancel, tickThread)
        tickThread = nil
    end
end

MainTab:CreateSection("Mapping")

MainTab:CreateInput({
    Name = "Queue field",
    CurrentValue = "",
    PlaceholderText = "exact key from Detected fields",
    Callback = function(text)
        queueOverride = text
    end,
})

MainTab:CreateInput({
    Name = "Speed field",
    CurrentValue = "",
    PlaceholderText = "exact key from Detected fields",
    Callback = function(text)
        speedOverride = text
    end,
})

MainTab:CreateSection("Rule")

MainTab:CreateSlider({
    Name = "Target ratio",
    Range = { 1, 50 },
    Increment = 1,
    Suffix = "%",
    CurrentValue = smart.ratio,
    Flag = "ratio",
    Callback = function(value)
        smart.ratio = math.floor(value)
    end,
})

MainTab:CreateSlider({
    Name = "Upgrade cap",
    Range = { 1, 100 },
    Increment = 1,
    Suffix = "levels",
    CurrentValue = smart.upgradeCap,
    Flag = "cap",
    Callback = function(value)
        smart.upgradeCap = math.floor(value)
    end,
})

MainTab:CreateToggle({
    Name = "Dry run (no upgrades)",
    CurrentValue = true,
    Flag = "dryRun",
    Callback = function(enabled)
        smart.dryRun = enabled
    end,
})

MainTab:CreateButton({
    Name = "Read now",
    Callback = function()
        tick()
    end,
})

MainTab:CreateButton({
    Name = "Reset upgrade count",
    Callback = function()
        smart.upgrades = 0
        updateStatus()
    end,
})

MainTab:CreateToggle({
    Name = "Smart Sell Speed",
    CurrentValue = false,
    Flag = "smartSell",
    Callback = function(enabled)
        smart.running = enabled

        if enabled then
            startTick()
        else
            stopTick()
        end

        Rayfield:Notify({
            Title = "Smart Sell Speed",
            Content = enabled
                and (smart.dryRun and "watching (dry run)" or "upgrading while below target")
                or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateSection("Session")

local function teardown()
    stopTick()

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmSmartSell and shared.ChickenFarmSmartSell.destroy == teardown then
        shared.ChickenFarmSmartSell = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmSmartSell = { destroy = teardown }

watchRemotes()
updateStatus()
updateFields()
