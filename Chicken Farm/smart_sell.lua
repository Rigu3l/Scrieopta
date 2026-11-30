-- Chicken Farm - Smart Sell Speed (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284
--
-- Keeps processing speed at or above N% of the eggs queued for sale.
--
-- Everything is read from the plot UI the game already updates. No game module
-- is required (require of Paper fails in several executors with a plugin
-- capability error), so this works with nothing but the plot in Workspace.
--
--   workspace.Plots[LocalPlayer.Name].Processing.Main.UI
--       PerSec.Text  -> "12.5K per second"
--       Eggs.Text    -> "48.5K"
--   workspace.Plots[LocalPlayer.Name].Buttons.UpgradeProcess.Button
--       .UI.Title.Text -> "+1.2K per second"  (gain of one level)
--       .UI.Cost.Text  -> "$3.4M"             (price of one level)
--       .Color         -> green when affordable, red when not
--   ...Buttons.UpgradeProcess10x.Button     -> same fields for the x10 button
--
-- Upgrades call the game's own remotes:
--   __remotefunction:InvokeServer("Upgrade Process Level")
--   __remotefunction:InvokeServer("Upgrade Process Level x10")
--
-- Start with Dry run ON. It computes and reports, sends nothing.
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

if not ok or type(Rayfield) ~= "table" then
    warn("[smart-sell] library load failed: " .. tostring(Rayfield) .. " - console mode")
    Rayfield = nil
end

local TICK_INTERVAL = 1

-- Green a button turns when the cost is covered by current cash.
local AFFORDABLE_COLOR = Color3.fromRGB(101, 184, 65)
local COLOR_TOLERANCE = 0.02

local SUFFIXES = {
    k = 1e3, m = 1e6, b = 1e9, t = 1e12,
    qa = 1e15, qi = 1e18, sx = 1e21, sp = 1e24,
    oc = 1e27, no = 1e30, dc = 1e33,
}

local smart = {
    running = false,
    dryRun = true,
    ratio = 10,
    upgradeCap = 50,
    upgrades = 0,
    queue = nil,
    speed = nil,
    gain = nil,
    sourceNote = "not read yet",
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

-- "1,234" -> 1234, "12.5K" -> 12500, "" -> nil, "48.5K per second" -> 48500
local function parseCompact(text)
    if type(text) ~= "string" then
        return nil
    end

    local cleaned = text:gsub(",", ""):gsub("%$", "")
    local digits, suffix = cleaned:match("([%d]+%.?[%d]*)%s*([%a]*)")

    if not digits then
        return nil
    end

    local value = tonumber(digits)
    if not value then
        return nil
    end

    local lowered = string.lower(suffix or "")
    -- Strip trailing words such as "per second" already handled by the [%a]*
    -- capture; only the known short suffixes scale the value.
    local multiplier = SUFFIXES[lowered]
    if multiplier then
        value = value * multiplier
    end

    return value
end

local function getPlot()
    local plots = workspace:FindFirstChild("Plots")
    if not plots then
        return nil
    end

    local plot = plots:FindFirstChild(LocalPlayer.Name)
    if plot then
        return plot
    end

    return nil
end

local function getUI(instance, ...)
    local current = instance
    for _, name in ipairs({ ... }) do
        if not current then
            return nil
        end
        current = current:FindFirstChild(name)
    end
    return current
end

local function getBoard(plot)
    return getUI(plot, "Processing", "Main", "UI")
end

-- Reads one upgrade button part: price and gain come from its UI children, the
-- green/red affordability colour lives on the part itself (Buttons.X.Button.Color).
local function readButton(buttonPart)
    if not buttonPart then
        return nil
    end

    local ui = buttonPart:FindFirstChild("UI")
    if not ui then
        return nil
    end

    local title = ui:FindFirstChild("Title")
    local cost = ui:FindFirstChild("Cost")

    if not title or not cost then
        return nil
    end

    return {
        gain = parseCompact(title.Text),
        cost = parseCompact(cost.Text),
        costText = cost.Text,
        gainText = title.Text,
        buttonColor = buttonPart.Color,
    }
end

-- The game paints the button green exactly when cash covers the price, so the
-- colour is a free affordability check that cannot drift from the server.
local function isAffordable(button)
    if not button then
        return false
    end

    local color = button.buttonColor
    if typeof(color) ~= "Color3" then
        return false
    end

    local diff = math.abs(color.R - AFFORDABLE_COLOR.R)
        + math.abs(color.G - AFFORDABLE_COLOR.G)
        + math.abs(color.B - AFFORDABLE_COLOR.B)

    return diff <= COLOR_TOLERANCE * 3
end

local function readState()
    local plot = getPlot()
    if not plot then
        smart.sourceNote = "waiting for your plot in workspace.Plots"
        return nil
    end

    local board = getBoard(plot)
    if not board then
        smart.sourceNote = "waiting for Plot.Processing.Main.UI"
        return nil
    end

    local perSec = board:FindFirstChild("PerSec")
    local eggs = board:FindFirstChild("Eggs")

    if not perSec then
        smart.sourceNote = "waiting for PerSec label"
        return nil
    end

    smart.speed = parseCompact(perSec.Text)
    smart.queue = eggs and parseCompact(eggs.Text) or 0
    smart.sourceNote = "plot board"

    local singlePart = getUI(plot, "Buttons", "UpgradeProcess", "Button")
    local bulkPart = getUI(plot, "Buttons", "UpgradeProcess10x", "Button")

    smart.single = readButton(singlePart)
    smart.bulk = readButton(bulkPart)

    if smart.single and smart.single.gain then
        smart.gain = smart.single.gain
    end

    return plot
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
        warnOnce("remote", "ReplicatedStorage.Paper.Remotes.__remotefunction not found")
        return false, "remote missing"
    end

    local invoked, result, message = pcall(function()
        return remote:InvokeServer(command)
    end)

    if not invoked then
        warnOnce("invoke-" .. tostring(command), "invoke failed: " .. tostring(result))
        return false, tostring(result)
    end

    if result == false then
        return false, tostring(message)
    end

    return true, nil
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
    if value < 1000 then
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
    smart.lastDecision = decision

    if not statusParagraph then
        return
    end

    local target = targetFor(smart.queue, smart.ratio)

    statusParagraph:Set({
        Title = "Sell pipeline",
        Content = string.format(
            "queued eggs: %s\nspeed: %s /s\ntarget: %s /s\nratio: %d%%\n+1 level gives: %s /s\nsource: %s\npurchases: %d/%d\nmode: %s\n%s",
            formatNumber(smart.queue),
            formatNumber(smart.speed),
            formatNumber(target),
            smart.ratio,
            formatNumber(smart.gain),
            smart.sourceNote,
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
--   1. read queue, speed and both upgrade buttons from the plot UI
--   2. target = ceil(queue * ratio / 100)
--   3. stop when speed covers the target or the purchase cap is hit
--   4. x10 when the gap exceeds one level's gain and the x10 button is green
--   5. otherwise the single level, gated on the button's own green/red state
local function tick()
    local plot = readState()

    if not plot then
        updateStatus("waiting")
        return
    end

    if smart.speed == nil or smart.queue == nil then
        updateStatus("waiting for the board to show numbers")
        return
    end

    local queue = smart.queue
    local speed = smart.speed
    local target = targetFor(queue, smart.ratio)

    if speed >= target then
        updateStatus(string.format(
            "holding - %s/s covers %d%% of %s queued",
            formatNumber(speed),
            smart.ratio,
            formatNumber(queue)
        ))
        return
    end

    if smart.upgrades >= smart.upgradeCap then
        updateStatus(string.format(
            "cap reached (%d) - speed %s below %s",
            smart.upgradeCap,
            formatNumber(speed),
            formatNumber(target)
        ))
        return
    end

    local gap = target - speed
    local singleGain = smart.single and smart.single.gain or smart.gain or 0

    local choice = "+1 level"
    local command = "Upgrade Process Level"
    local costText = smart.single and smart.single.costText or "?"
    local affordable = isAffordable(smart.single)

    if smart.bulk and singleGain > 0 and gap > singleGain and isAffordable(smart.bulk) then
        choice = "x10 levels"
        command = "Upgrade Process Level x10"
        costText = smart.bulk.costText
        affordable = true
    end

    if not affordable then
        updateStatus(string.format(
            "need %s for %s - button is red (gap %s/s)",
            costText,
            choice,
            formatNumber(gap)
        ))
        return
    end

    if smart.dryRun then
        updateStatus(string.format("would buy %s for %s (gap %s/s)", choice, costText, formatNumber(gap)))
        logLine(string.format("dry run - skipped %s, %s", choice, costText))
        return
    end

    local beforeGain = smart.single and smart.single.gainText or "?"

    local pushed, reason = invokeCommand(command)
    if not pushed then
        updateStatus("purchase failed: " .. tostring(reason))
        logLine("failed " .. choice .. ": " .. tostring(reason))
        return
    end

    smart.upgrades = smart.upgrades + 1
    logLine(string.format("bought %s for %s (was %s)", choice, costText, beforeGain))

    readState()
    updateStatus(string.format("bought %s - speed now %s/s", choice, formatNumber(smart.speed)))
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

local teardown = nil

-- The UI library can fail on some executors (capability sandbox, CoreGui
-- restrictions). The purchase logic never depends on it, so a failed build
-- falls through to console mode further down instead of killing the script.
local function buildUI()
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
    Content = "reading...",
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
    Name = "Purchase cap",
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

    local function shutdown()
        stopTick()

        pcall(function()
            Rayfield:Destroy()
        end)

        if shared.ChickenFarmSmartSell and shared.ChickenFarmSmartSell.destroy == shutdown then
            shared.ChickenFarmSmartSell = nil
        end
    end

    teardown = shutdown

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = shutdown,
})

    return true
end

local uiOK, uiErr = pcall(buildUI)

if not uiOK then
    warn("[smart-sell] UI unavailable (" .. tostring(uiErr) .. ") - running console mode")
end

local function consoleLine(decision)
    print(string.format(
        "[smart-sell] queue=%s speed=%s/s target=%s/s ratio=%d%% mode=%s | %s",
        formatNumber(smart.queue),
        formatNumber(smart.speed),
        formatNumber(targetFor(smart.queue, smart.ratio)),
        smart.ratio,
        smart.dryRun and "dry run" or "live",
        decision or smart.sourceNote
    ))
end

if uiOK then
    shared.ChickenFarmSmartSell = { destroy = teardown }
else
    -- Console mode: same decision loop, same dry run default, printed instead
    -- of painted. Toggle live purchases by editing smart.dryRun through
    -- shared.ChickenFarmSmartSell.
    smart.running = true
    smart.dryRun = true

    local consoleThread = task.spawn(function()
        while smart.running do
            local done, err = pcall(function()
                tick()
                consoleLine(smart.lastDecision)
            end)
            if not done then
                warnOnce("console-tick", "tick failed: " .. tostring(err))
            end
            task.wait(TICK_INTERVAL)
        end
    end)

    shared.ChickenFarmSmartSell = {
        destroy = function()
            smart.running = false
            pcall(task.cancel, consoleThread)
            shared.ChickenFarmSmartSell = nil
        end,
        state = smart,
        setDryRun = function(value)
            smart.dryRun = value and true or false
        end,
    }
end

print("[smart-sell] loaded - reading plot board, dry run "
    .. (smart.dryRun and "on" or "off"))

-- Paint the panel once the plot exists.
task.defer(function()
    for _ = 1, 20 do
        task.wait(1)
        if readState() then
            break
        end
    end
    updateStatus()
end)
