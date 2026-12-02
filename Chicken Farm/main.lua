-- Chicken Farm — main hub (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284
--
-- Commands go through ReplicatedStorage.Paper.Remotes. Two channels:
--   __remotefunction:InvokeServer(...)      __remoteevent:FireServer(...)
--   InvokeServer("Deposit Eggs")            auto deposit loop
--   InvokeServer("Collect Cash")            auto collect loop
--   InvokeServer("Merge Chickens")          auto merge loop
--   InvokeServer("Buy Chickens", amount)    auto buy loop, amount 1/5/25/100/1000
--   InvokeServer("Upgrade Process Level")   Upgrade Once + Smart Sell Speed
--   InvokeServer("Upgrade Process Level x10") Smart Sell Speed, rebirth >= 1
--   FireServer("Collect Egg", id)           Auto Collect Eggs
--
-- Eggs are client-side clones under workspace.Eggs, named by their id. Their
-- own Touched handler fires FireServer("Collect Egg", egg.Name) and destroys
-- the local egg, so both calls are made here: the fire and the local destroy.
-- That is why collection works at range - no walking, no touch needed.
--
-- Smart Sell Speed reads the plot board the game already updates, no require:
--   workspace.Plots[LocalPlayer.Name].Processing.Main.UI.PerSec.Text  speed
--   workspace.Plots[LocalPlayer.Name].Processing.Main.UI.Eggs.Text    queue
--   ...Buttons.UpgradeProcess.Button(.UI.Title/.UI.Cost/.Color)       +1 level
--   ...Buttons.UpgradeProcess10x.Button                               x10
-- Keeps speed at or above N% of the queued eggs, buys the cheapest purchase
-- that closes the gap, and stops at the purchase cap.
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
}

local state = {
    depositEggs = false,
    collectCash = false,
    mergeChickens = false,
    buyChickens = false,
    walking = false,
    walkPause = 0.2,
    interval = COMMAND_INTERVAL,
    buyAmount = 1,
}

-- Sell pipeline state, kept apart from the plain command loops because it reads
-- the plot board and makes a decision per tick instead of repeating one call.
local smart = {
    running = false,
    dryRun = true,
    ratio = 10,
    cap = 50,
    purchases = 0,
    queue = nil,
    speed = nil,
    gain = nil,
    single = nil,
    bulk = nil,
    sourceNote = "not read yet",
    lastDecision = nil,
}

local loopThreads = {}
local walkThread = nil
local warned = {}
local walkStatus = nil

local smartThread = nil
local smartStatus = nil
local smartLog = nil

local HITBOX_NAME = "ScrieoptaHitbox"

local hitboxState = {
    enabled = false,
    size = 20,
}
local hitboxPart = nil

local function warnOnce(key, message)
    if warned[key] then
        return
    end
    warned[key] = true
    warn("[chicken-farm-main] " .. message)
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

local function resolveEvent()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remoteevent")

    if remote and remote:IsA("RemoteEvent") then
        return remote
    end
    return nil
end

-- "Collect Egg" travels on __remoteevent, every other command on
-- __remotefunction. Firing an event through the function remote (or the other
-- way round) is silently ignored by the server, so the two stay separate.
local function fireCommand(...)
    local label = tostring(select(1, ...))
    local remote = resolveEvent()

    if not remote then
        warnOnce("missing-event", "ReplicatedStorage.Paper.Remotes.__remoteevent not found; retrying")
        return false
    end

    local params = table.pack(...)
    local fired, err = pcall(function()
        remote:FireServer(table.unpack(params, 1, params.n))
    end)

    if not fired then
        warnOnce("fire-" .. label, label .. " failed: " .. tostring(err))
        return false
    end

    return true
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

-- Egg collection ------------------------------------------------------------
-- The game clones each dropped egg into workspace.Eggs on the client, named by
-- its id, and decorates it with a Touched handler that does two things:
--   Network.FireServer("Collect Egg", egg.Name)
--   egg:Destroy()
-- So collection is a client-side decision the server accepts by id. Doing both
-- calls here collects any egg in range without walking anywhere.
--
-- Range is a filter, not a requirement: the server owns the final say on which
-- ids it honours. A rejected id costs one fire and the egg stays where it is.

local EGG_TICK = 0.1

local eggState = {
    running = false,
    radius = 120,   -- 0 = no distance filter
    rate = 10,      -- collects per second, capped
    collected = 0,
    lastScan = 0,
}

local eggThread = nil
local eggStatus = nil

local function updateEggStatus(note)
    if not eggStatus then
        return
    end

    eggStatus:Set({
        Title = "Egg collection",
        Content = string.format(
            "collected this session: %d\nin range: %d\nradius: %s\nrate: %d /s\n%s",
            eggState.collected,
            eggState.lastScan,
            eggState.radius == 0 and "anywhere" or (eggState.radius .. " studs"),
            eggState.rate,
            note or (eggState.running and "running" or "idle")
        ),
    })
end

-- Returns the egg's world position, or nil when the model has no part to read.
local function eggPosition(egg)
    local primary = egg.PrimaryPart

    if not primary then
        for _, child in ipairs(egg:GetDescendants()) do
            if child:IsA("BasePart") and child.Name == "Hitbox" then
                primary = child
                break
            end
        end
    end

    if not primary then
        return nil
    end

    return primary.Position
end

local function collectEggs()
    local folder = workspace:FindFirstChild("Eggs")
    if not folder then
        eggState.lastScan = 0
        updateEggStatus("waiting for workspace.Eggs")
        return
    end

    local _, root = getHumanoid()

    -- Budget per tick keeps the fire rate under the slider regardless of how
    -- many eggs are sitting on the plot.
    local budget = math.max(1, math.floor(eggState.rate * EGG_TICK))
    local inRange = 0
    local collected = 0

    local eggs = folder:GetChildren()

    for _, egg in ipairs(eggs) do
        if not eggState.running then
            break
        end

        local position = eggPosition(egg)

        if position then
            local within = eggState.radius == 0
                or not root
                or (position - root.Position).Magnitude <= eggState.radius

            if within then
                inRange = inRange + 1

                if collected < budget then
                    if fireCommand("Collect Egg", egg.Name) then
                        -- Same pair the game's own handler performs: fire, then
                        -- remove the local clone so it is not collected twice.
                        pcall(function()
                            egg:Destroy()
                        end)

                        collected = collected + 1
                        eggState.collected = eggState.collected + 1
                    end
                end
            end
        end
    end

    eggState.lastScan = inRange

    if collected > 0 then
        updateEggStatus(string.format("collected %d this tick", collected))
    else
        updateEggStatus()
    end
end

local function startEggs()
    if eggThread then
        return
    end

    eggThread = task.spawn(function()
        while eggState.running do
            local done, err = pcall(collectEggs)
            if not done then
                warnOnce("egg-tick", "egg collect failed: " .. tostring(err))
            end
            task.wait(EGG_TICK)
        end
        eggThread = nil
    end)
end

local function stopEggs()
    eggState.running = false

    if eggThread then
        pcall(task.cancel, eggThread)
        eggThread = nil
    end

    updateEggStatus("idle")
end

-- Sell pipeline -------------------------------------------------------------
-- Everything here reads the plot UI the game already updates, so it works
-- without require(Paper) (executors refuse that with a capability error).

local SMART_TICK = 1
local AFFORDABLE_COLOR = Color3.fromRGB(101, 184, 65)
local COLOR_TOLERANCE = 0.02

local SUFFIXES = {
    k = 1e3, m = 1e6, b = 1e9, t = 1e12,
    qa = 1e15, qi = 1e18, sx = 1e21, sp = 1e24,
    oc = 1e27, no = 1e30, dc = 1e33,
}

-- "1,234" -> 1234, "12.5K" -> 12500, "12.5K per second" -> 12500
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

    local multiplier = SUFFIXES[string.lower(suffix or "")]
    if multiplier then
        value = value * multiplier
    end

    return value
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

local function getSmartPlot()
    local plots = workspace:FindFirstChild("Plots")
    return plots and plots:FindFirstChild(LocalPlayer.Name) or nil
end

-- Price and gain live under the button's UI folder; the green/red affordability
-- colour is a property of the button part itself.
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
        color = buttonPart.Color,
    }
end

-- The game paints the button green exactly when cash covers the price, so the
-- colour is an affordability check that cannot drift from the server.
local function isAffordable(button)
    if not button or typeof(button.color) ~= "Color3" then
        return false
    end

    local color = button.color
    local diff = math.abs(color.R - AFFORDABLE_COLOR.R)
        + math.abs(color.G - AFFORDABLE_COLOR.G)
        + math.abs(color.B - AFFORDABLE_COLOR.B)

    return diff <= COLOR_TOLERANCE * 3
end

local function readSmart()
    local plot = getSmartPlot()
    if not plot then
        smart.sourceNote = "waiting for your plot in workspace.Plots"
        return nil
    end

    local board = getUI(plot, "Processing", "Main", "UI")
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

    smart.single = readButton(getUI(plot, "Buttons", "UpgradeProcess", "Button"))
    smart.bulk = readButton(getUI(plot, "Buttons", "UpgradeProcess10x", "Button"))

    if smart.single and smart.single.gain then
        smart.gain = smart.single.gain
    end

    return plot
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

    local names = { "K", "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No", "Dc" }
    local index = 0
    local scaled = value

    while scaled >= 1000 and index < #names do
        scaled = scaled / 1000
        index = index + 1
    end

    return string.format("%.2f%s", scaled, names[index])
end

local function updateSmartStatus(decision)
    smart.lastDecision = decision

    if not smartStatus then
        return
    end

    smartStatus:Set({
        Title = "Sell pipeline",
        Content = string.format(
            "queued eggs: %s\nspeed: %s /s\ntarget: %s /s\nratio: %d%%\n+1 level gives: %s /s\nsource: %s\npurchases: %d/%d\nmode: %s\n%s",
            formatNumber(smart.queue),
            formatNumber(smart.speed),
            formatNumber(targetFor(smart.queue, smart.ratio)),
            smart.ratio,
            formatNumber(smart.gain),
            smart.sourceNote,
            smart.purchases,
            smart.cap,
            smart.dryRun and "dry run" or "live",
            decision or "idle"
        ),
    })
end

local function logSmart(message)
    if not smartLog then
        return
    end

    smartLog:Set({
        Title = "Last actions",
        Content = message,
    })
end

-- One decision per tick:
--   1. read queue, speed and both upgrade buttons from the plot board
--   2. target = ceil(queue * ratio / 100)
--   3. hold when speed covers the target or the purchase cap is reached
--   4. x10 when the gap exceeds one level's gain and the x10 button is green
--   5. otherwise a single level, gated on the button's own green/red state
local function smartTick()
    local plot = readSmart()

    if not plot then
        updateSmartStatus("waiting")
        return
    end

    if smart.speed == nil or smart.queue == nil then
        updateSmartStatus("waiting for the board to show numbers")
        return
    end

    local queue = smart.queue
    local speed = smart.speed
    local target = targetFor(queue, smart.ratio)

    if speed >= target then
        updateSmartStatus(string.format(
            "holding - %s/s covers %d%% of %s queued",
            formatNumber(speed),
            smart.ratio,
            formatNumber(queue)
        ))
        return
    end

    if smart.purchases >= smart.cap then
        updateSmartStatus(string.format(
            "cap reached (%d) - speed %s below %s",
            smart.cap,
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
        updateSmartStatus(string.format(
            "need %s for %s - button is red (gap %s/s)",
            costText,
            choice,
            formatNumber(gap)
        ))
        return
    end

    if smart.dryRun then
        updateSmartStatus(string.format("would buy %s for %s (gap %s/s)", choice, costText, formatNumber(gap)))
        logSmart(string.format("dry run - skipped %s, %s", choice, costText))
        return
    end

    local beforeGain = smart.single and smart.single.gainText or "?"

    local pushed = invokeCommand(command)
    if not pushed then
        updateSmartStatus("purchase failed - see console")
        logSmart("failed " .. choice .. " - " .. costText)
        return
    end

    smart.purchases = smart.purchases + 1
    logSmart(string.format("bought %s for %s (was %s)", choice, costText, beforeGain))

    readSmart()
    updateSmartStatus(string.format("bought %s - speed now %s/s", choice, formatNumber(smart.speed)))
end

local function startSmart()
    if smartThread then
        return
    end

    smartThread = task.spawn(function()
        while smart.running do
            local done, err = pcall(smartTick)
            if not done then
                warnOnce("smart-tick", "smart tick failed: " .. tostring(err))
            end
            task.wait(SMART_TICK)
        end
        smartThread = nil
    end)
end

local function stopSmart()
    smart.running = false

    if smartThread then
        pcall(task.cancel, smartThread)
        smartThread = nil
    end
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
            Content = upgraded and "sent" or "failed - see console",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

smartStatus = MainTab:CreateParagraph({
    Title = "Sell pipeline",
    Content = "reading...",
})

smartLog = MainTab:CreateParagraph({
    Title = "Last actions",
    Content = "none yet",
})

MainTab:CreateToggle({
    Name = "Smart Sell Speed",
    CurrentValue = false,
    Flag = "smartSell",
    Callback = function(enabled)
        smart.running = enabled

        if enabled then
            startSmart()
        else
            stopSmart()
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

MainTab:CreateSlider({
    Name = "Target ratio",
    Range = { 1, 50 },
    Increment = 1,
    Suffix = "% of queue",
    CurrentValue = smart.ratio,
    Flag = "smartRatio",
    Callback = function(value)
        smart.ratio = math.floor(value)
        updateSmartStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Purchase cap",
    Range = { 1, 200 },
    Increment = 1,
    Suffix = "purchases",
    CurrentValue = smart.cap,
    Flag = "smartCap",
    Callback = function(value)
        smart.cap = math.floor(value)
        updateSmartStatus()
    end,
})

MainTab:CreateToggle({
    Name = "Dry run (no purchases)",
    CurrentValue = true,
    Flag = "smartDryRun",
    Callback = function(enabled)
        smart.dryRun = enabled
        updateSmartStatus()
    end,
})

MainTab:CreateButton({
    Name = "Read pipeline now",
    Callback = function()
        local done, err = pcall(smartTick)
        if not done then
            warn("[chicken-farm-main] read failed: " .. tostring(err))
        end
    end,
})

MainTab:CreateButton({
    Name = "Reset purchase count",
    Callback = function()
        smart.purchases = 0
        updateSmartStatus()
    end,
})

MainTab:CreateSection("Eggs")

eggStatus = MainTab:CreateParagraph({
    Title = "Egg collection",
    Content = "idle",
})

MainTab:CreateToggle({
    Name = "Auto Collect Eggs",
    CurrentValue = false,
    Flag = "eggAuto",
    Callback = function(enabled)
        eggState.running = enabled

        if enabled then
            startEggs()
        else
            stopEggs()
        end

        Rayfield:Notify({
            Title = "Auto Collect Eggs",
            Content = enabled
                and (eggState.radius == 0
                    and "collecting every egg on the plot"
                    or string.format("collecting within %d studs", eggState.radius))
                or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateSlider({
    Name = "Collect radius",
    Range = { 0, 500 },
    Increment = 10,
    Suffix = "studs (0 = anywhere)",
    CurrentValue = eggState.radius,
    Flag = "eggRadius",
    Callback = function(value)
        eggState.radius = math.floor(value)
        updateEggStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Collect rate",
    Range = { 1, 30 },
    Increment = 1,
    Suffix = "eggs / second",
    CurrentValue = eggState.rate,
    Flag = "eggRate",
    Callback = function(value)
        eggState.rate = math.floor(value)
        updateEggStatus()
    end,
})

MainTab:CreateButton({
    Name = "Collect Once",
    Callback = function()
        local done, err = pcall(collectEggs)
        if not done then
            warn("[chicken-farm-main] collect failed: " .. tostring(err))
        end
    end,
})

MainTab:CreateButton({
    Name = "Reset egg count",
    Callback = function()
        eggState.collected = 0
        updateEggStatus()
    end,
})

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
    stopEggs()
    stopSmart()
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

shared.ChickenFarmMain = {
    destroy = teardown,
    state = state,
    smart = smart,
}

-- Paint the pipeline panel once the plot board exists.
task.defer(function()
    for _ = 1, 20 do
        task.wait(1)
        if readSmart() then
            break
        end
    end
    updateSmartStatus()
end)
