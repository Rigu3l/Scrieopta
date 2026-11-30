-- Chicken Farm â€” Smart Sell Speed (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284
--
-- Keeps processing speed at or above N% of the eggs queued for sale.
--
-- Numbers come straight from the game's own modules, so nothing is guessed:
--   queue  = Paper.Stats.GetValue("EggsProcessing")
--   speed  = floor(GetProcessAmount(level, rebirth) * multipliers)
--   target = ceil(queue * ratio / 100)
-- where
--   GetProcessAmount(lvl, reb) = floor( floor(1.035^lvl * (lvl*0.5*(lvl+1)))
--                                      ^ (reb < 2 and 1.1 or 1.025) * 1.75 ) + 1
--   multipliers                = (1 + Friends*0.3) * GlobalEvents processing boost
--                                * (1 + 0.1 * ProcessSpeedUpgrade)
--
-- Upgrades use the game's own buttons:
--   __remotefunction:InvokeServer("Upgrade Process Level")      +1 level
--   __remotefunction:InvokeServer("Upgrade Process Level x10")  +10 levels (Rebirth >= 1)
--   __remotefunction:InvokeServer("Purchase Upgrade", "ProcessSpeedUpgrade")
--                                                               cheaper speed multiplier
-- Costs come from the same functions the buttons use, so the cash gate is exact.
--
-- Start with Dry run ON. It prints everything and sends nothing.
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
local PROCESS_SPEED_MAX_LEVEL = 70
local PROCESS_BULK_LEVELS = 10
local PROCESS_BULK_REBIRTH = 1

local smart = {
    running = false,
    dryRun = true,
    ratio = 10,
    upgradeCap = 50,
    upgrades = 0,
    buySpeedUpgrade = false,
    queue = nil,
    speed = nil,
    level = nil,
    rebirth = nil,
    friends = nil,
}

local warned = {}
local tickThread = nil
local statusParagraph = nil
local logParagraph = nil


local function warnOnce(key, message)
    if warned[key] then
        return
    end
    warned[key] = true
    warn("[smart-sell] " .. message)
end

-- Paper is the game's own client library; requiring it returns the live table
-- the game itself uses (module cache), not a copy.
local function getPaper()
    local cached = shared.__smartSellPaper
    if cached then
        return cached
    end

    local okRequire, paper = pcall(function()
        return require(ReplicatedStorage:WaitForChild("Paper", 10))
    end)

    if okRequire and type(paper) == "table" and paper.Stats then
        shared.__smartSellPaper = paper
        return paper
    end

    warnOnce("paper", "could not require ReplicatedStorage.Paper: " .. tostring(paper))
    return nil
end

local function getChickens()
    local cached = shared.__smartSellChickens
    if cached then
        return cached
    end

    local okRequire, chickens = pcall(function()
        return require(ReplicatedStorage:WaitForChild("Modules"):WaitForChild("Shared"):WaitForChild("Chickens", 10))
    end)

    if okRequire and type(chickens) == "table" then
        shared.__smartSellChickens = chickens
        return chickens
    end

    warnOnce("chickens", "could not require Modules.Shared.Chickens: " .. tostring(chickens))
    return nil
end

local function statValue(paper, name)
    if not paper then
        return nil
    end

    local got, value = pcall(function()
        return paper.Stats.GetValue(name)
    end)

    if got then
        return value
    end
    return nil
end

-- Local mirrors of the game's own formula functions, used when the Chickens
-- module cannot be required. Kept identical to Modules.Shared.Chickens.
local function fallbackProcessAmount(level, rebirth)
    local base = 1.035 ^ level * (level * 0.5 * (level + 1))
    local exponent = (rebirth and rebirth < 2) and 1.1 or 1.025
    return math.floor(math.floor(base) ^ exponent * 1.75) + 1
end

local function fallbackProcessCost(level)
    local a = 1.05 ^ level * 10
    local b = level * 0.25 * (level + 1)
    return math.floor(a * math.max(1, b))
end

local function processAmount(chickens, level, rebirth)
    if chickens and chickens.GetProcessAmount then
        local got, value = pcall(chickens.GetProcessAmount, level, rebirth)
        if got and type(value) == "number" then
            return value
        end
    end
    return fallbackProcessAmount(level, rebirth)
end

local function processCost(chickens, level)
    if chickens and chickens.GetProcessCost then
        local got, value = pcall(chickens.GetProcessCost, level)
        if got and type(value) == "number" then
            return value
        end
    end
    return fallbackProcessCost(level)
end

local function processBulkCost(chickens, level, levels)
    if chickens and chickens.GetProcessBulkCost then
        local got, value = pcall(chickens.GetProcessBulkCost, level, levels)
        if got and type(value) == "number" then
            return value
        end
    end

    local total = 0
    for step = level, level + levels - 1 do
        total = total + processCost(chickens, step)
    end
    return total
end

-- Total multiplier applied on top of GetProcessAmount, same factors the game
-- uses in the processing board: friend boost, event boost, upgrade boost.
local function speedMultiplier(paper, chickens)
    local friends = statValue(paper, "Friends") or 0
    local upgradeLevel = statValue(paper, "ProcessSpeedUpgrade") or 0

    local eventBoost = 1
    if paper and paper.GlobalEvents and paper.GlobalEvents.GetBoost then
        local got, value = pcall(paper.GlobalEvents.GetBoost, "ProcessingSpeed")
        if got and type(value) == "number" then
            eventBoost = value
        end
    end

    local upgradeBoost = 1
    if chickens and chickens.GetUpgradeBoost then
        local got, value = pcall(chickens.GetUpgradeBoost, "ProcessSpeedUpgrade", upgradeLevel)
        if got and type(value) == "number" then
            upgradeBoost = value
        end
    else
        upgradeBoost = 1 + 0.1 * upgradeLevel
    end

    return (1 + friends * 0.3) * eventBoost * upgradeBoost
end

local function currentSpeed(paper, chickens, level, rebirth)
    local perLevel = processAmount(chickens, level, rebirth)
    local mult = speedMultiplier(paper, chickens)
    return math.max(1, math.floor(perLevel * mult)), perLevel, mult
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

local function invokeCommand(...)
    local remote = resolveRemote()
    if not remote then
        warnOnce("remote", "ReplicatedStorage.Paper.Remotes.__remotefunction not found")
        return false, "remote missing"
    end

    local params = table.pack(...)
    local invoked, result, message = pcall(function()
        return remote:InvokeServer(table.unpack(params, 1, params.n))
    end)

    if not invoked then
        warnOnce("invoke-" .. tostring(params[1]), "invoke failed: " .. tostring(result))
        return false, tostring(result)
    end

    -- The game returns (true) on success, (false, reason) on failure.
    if result == false then
        return false, tostring(message)
    end

    return true, nil
end

local function readState()
    local paper = getPaper()
    local chickens = getChickens()

    smart.queue = statValue(paper, "EggsProcessing")
    smart.level = statValue(paper, "ProcessingLevel")
    smart.rebirth = statValue(paper, "Rebirth") or 0
    smart.friends = statValue(paper, "Friends") or 0

    if smart.level then
        smart.speed = currentSpeed(paper, chickens, smart.level, smart.rebirth)
    else
        smart.speed = nil
    end

    return paper, chickens
end

local function targetFor(queue, ratio)
    if not queue then
        return nil
    end
    return math.max(1, math.ceil(queue * ratio / 100))
end

local function formatNumber(value)
    if type(value) ~= "number" then
        return "?"
    end
    if value < 1e6 then
        return string.format("%d", math.floor(value))
    end

    local suffixes = { "K", "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No", "Dc" }
    local index = 0
    local scaled = value

    while scaled >= 1000 and index < #suffixes do
        scaled = scaled / 1000
        index = index + 1
    end

    return string.format("%.2f%s", scaled, suffixes[index])
end

local function updateStatus(decision)
    if not statusParagraph then
        return
    end

    local queue = smart.queue
    local speed = smart.speed
    local target = targetFor(queue, smart.ratio)
    local levelText = smart.level and tostring(math.floor(smart.level)) or "?"

    statusParagraph:Set({
        Title = "Sell pipeline",
        Content = string.format(
            "queued eggs: %s\nspeed: %s /s\ntarget: %s /s\nratio: %d%%\nlevel: %s   rebirth: %s\nupgrades: %d/%d\nmode: %s\n%s",
            formatNumber(queue),
            formatNumber(speed),
            formatNumber(target),
            smart.ratio,
            levelText,
            tostring(math.floor(smart.rebirth or 0)),
            smart.upgrades,
            smart.upgradeCap,
            smart.dryRun and "dry run" or "live",
            decision or "idle"
        ),
    })
end

local function logLine(message)
    if not logParagraph then
        return
    end

    logParagraph:Set({
        Title = "Last actions",
        Content = message,
    })
end

-- One decision per tick:
--   1. read queue, level, speed
--   2. target = ceil(queue * ratio / 100)
--   3. stop if speed >= target or upgrade cap reached
--   4. pick the cheaper of +1 level, +10 levels, or the ProcessSpeedUpgrade
--   5. gate on cash using the game's own cost functions
local function tick()
    local paper, chickens = readState()

    if not paper then
        updateStatus("waiting for Paper.Stats")
        return
    end

    if smart.level == nil or smart.queue == nil then
        updateStatus("waiting for stats to replicate")
        return
    end

    local queue = smart.queue
    local speed = smart.speed
    local target = targetFor(queue, smart.ratio)

    if speed >= target then
        updateStatus(string.format("holding â€” %s/s covers %s%% of %s queued", formatNumber(speed), smart.ratio, formatNumber(queue)))
        return
    end

    if smart.upgrades >= smart.upgradeCap then
        updateStatus(string.format("cap reached (%d) â€” speed %s below %s", smart.upgradeCap, formatNumber(speed), formatNumber(target)))
        return
    end

    local level = math.floor(smart.level)
    local rebirth = smart.rebirth or 0
    local cash = statValue(paper, "Cash") or 0

    local singleCost = processCost(chickens, level)
    local singleGain = processAmount(chickens, level + 1, rebirth) - processAmount(chickens, level, rebirth)

    local bulkCost = processBulkCost(chickens, level, PROCESS_BULK_LEVELS)
    local bulkGain = processAmount(chickens, level + PROCESS_BULK_LEVELS, rebirth) - processAmount(chickens, level, rebirth)
    local bulkAllowed = rebirth >= PROCESS_BULK_REBIRTH

    local speedLevel = math.floor(statValue(paper, "ProcessSpeedUpgrade") or 0)
    local speedCost = nil
    local speedAllowed = speedLevel < PROCESS_SPEED_MAX_LEVEL

    if speedAllowed and chickens and chickens.GetUpgradeCost then
        local got, value = pcall(chickens.GetUpgradeCost, "ProcessSpeedUpgrade", speedLevel)
        if got then
            speedCost = value
        end
    end

    local choice = "none"
    local choiceCost = nil
    local choiceCommand = nil

    -- Batch first: 10 levels in one round-trip when the gap is wide enough and
    -- the cash covers the batch; otherwise fall back to a single level.
    if bulkAllowed and bulkGain > 0 and (target - speed) > singleGain and cash >= bulkCost then
        choice = string.format("+%d levels", PROCESS_BULK_LEVELS)
        choiceCost = bulkCost
        choiceCommand = "Upgrade Process Level x10"
    else
        choice = "+1 level"
        choiceCost = singleCost
        choiceCommand = "Upgrade Process Level"
    end

    -- Cheaper speed multiplier wins when it buys more speed per dollar.
    if smart.buySpeedUpgrade and speedAllowed and type(speedCost) == "number" and speedCost > 0 then
        local levelEfficiency = singleGain / math.max(1, singleCost)
        local speedEfficiency = (processAmount(chickens, level, rebirth) * 0.1) / math.max(1, speedCost)

        if speedEfficiency > levelEfficiency then
            choice = "ProcessSpeedUpgrade"
            choiceCost = speedCost
            choiceCommand = { "Purchase Upgrade", "ProcessSpeedUpgrade" }
        end
    end

    if type(choiceCommand) == "string" then
        choiceCommand = { choiceCommand }
    end

    local affordable = type(choiceCost) == "number" and cash >= choiceCost
    local gap = target - speed

    if not affordable then
        updateStatus(string.format(
            "need $%s for %s â€” have $%s (gap %s/s)",
            formatNumber(choiceCost),
            choice,
            formatNumber(cash),
            formatNumber(gap)
        ))
        return
    end

    if smart.dryRun then
        updateStatus(string.format("would buy %s for $%s (gap %s/s)", choice, formatNumber(choiceCost), formatNumber(gap)))
        logLine(string.format("dry run â€” skipped %s, $%s", choice, formatNumber(choiceCost)))
        return
    end

    local pushed, reason = invokeCommand(table.unpack(choiceCommand))
    if not pushed then
        updateStatus("purchase failed: " .. tostring(reason))
        logLine("failed " .. choice .. ": " .. tostring(reason))
        return
    end

    smart.upgrades = smart.upgrades + 1
    logLine(string.format("bought %s for $%s", choice, formatNumber(choiceCost)))

    readState()
    updateStatus(string.format("bought %s â€” speed now %s/s", choice, formatNumber(smart.speed)))
end

local function startTick()
    if tickThread then
        return
    end

    tickThread = task.spawn(function()
        while smart.running do
            local done, err = pcall(tick)
            if not done then
                warnOnce("tick-error", "tick failed: " .. tostring(err))
            end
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

local Window = Rayfield:CreateWindow({
    Name = "Smart Sell Speed",
    LoadingTitle = "Smart Sell Speed",
    LoadingSubtitle = "queue-aware upgrades",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = true,
        FolderName = "Scrieopta",
        FileName = "ChickenFarmSmartSell",
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Sell", 4483362458)

MainTab:CreateSection("Live data")

statusParagraph = MainTab:CreateParagraph({
    Title = "Sell pipeline",
    Content = "readingâ€¦",
})

logParagraph = MainTab:CreateParagraph({
    Title = "Last actions",
    Content = "none yet",
})

MainTab:CreateSection("Rule")

MainTab:CreateSlider({
    Name = "Target ratio",
    Range = { 1, 50 },
    Increment = 1,
    Suffix = "% of queue",
    CurrentValue = smart.ratio,
    Flag = "ratio",
    Callback = function(value)
        smart.ratio = math.floor(value)
        updateStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Upgrade cap",
    Range = { 1, 200 },
    Increment = 1,
    Suffix = "purchases",
    CurrentValue = smart.upgradeCap,
    Flag = "upgradeCap",
    Callback = function(value)
        smart.upgradeCap = math.floor(value)
        updateStatus()
    end,
})

MainTab:CreateToggle({
    Name = "Also buy ProcessSpeedUpgrade when cheaper",
    CurrentValue = false,
    Flag = "buySpeedUpgrade",
    Callback = function(enabled)
        smart.buySpeedUpgrade = enabled
    end,
})

MainTab:CreateToggle({
    Name = "Dry run (no purchases)",
    CurrentValue = true,
    Flag = "dryRun",
    Callback = function(enabled)
        smart.dryRun = enabled
    end,
})

MainTab:CreateButton({
    Name = "Read now",
    Callback = function()
        local done, err = pcall(tick)
        if not done then
            warn("[smart-sell] read failed: " .. tostring(err))
        end
    end,
})

MainTab:CreateButton({
    Name = "Reset purchase count",
    Callback = function()
        smart.upgrades = 0
        updateStatus()
    end,
})

MainTab:CreateSection("Run")

MainTab:CreateToggle({
    Name = "Smart Sell Speed",
    CurrentValue = false,
    Flag = "running",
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

-- Auto-load: paint the panel once stats have replicated.
task.defer(function()
    task.wait(4)
    readState()
    updateStatus()
end)
