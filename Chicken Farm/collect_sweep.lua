-- Chicken Farm — Collect Egg sweep (Rayfield UI)
-- Fires ReplicatedStorage.Paper.Remotes.__remoteevent:FireServer("Collect Egg", id)
-- as a rolling sweep instead of a single incrementing cursor.
--
-- Why: a plain cursor sends ids faster than the server consumes them, gets some
-- rejected, and moves past those eggs forever — the ones left on the ground.
-- The sweep walks a span (e.g. 50 ids), repeats it `passes` times so every id
-- gets more than one shot, then advances. Re-fired ids that are already
-- collected are ignored by the server, so repeats are harmless.
--
-- Tuning: leftovers still on the ground → raise "Passes per span" or lower
-- "Delay". Eggs going missing without new ones appearing → lower span.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/collect_sweep.lua"))()

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local shared = getgenv and getgenv() or _G

if shared.ChickenFarmSweep then
    pcall(shared.ChickenFarmSweep.destroy)
    shared.ChickenFarmSweep = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm-sweep] library load failed: " .. tostring(Rayfield))
    return
end

local sweep = {
    running = false,
    startId = 2492,
    endId = 3000,
    base = 2492,
    span = 50,
    delay = 0.1,
    passes = 2,
    offset = 0,
    pass = 1,
    fired = 0,
}

local warnedMissing = false
local loopThread = nil
local statusParagraph = nil
local autoToggle = nil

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
            "fired: %d\nrange: %d .. %d\nstop at: %d\npass: %d/%d\nnext id: %d\nstate: %s",
            sweep.fired,
            sweep.base,
            sweep.base + sweep.span - 1,
            sweep.endId,
            sweep.pass,
            sweep.passes,
            sweep.base + sweep.offset,
            sweep.running and "sweeping" or "idle"
        ),
    })
end

local function fireId(id)
    local remote = resolveRemote()
    if not remote then
        if not warnedMissing then
            warnedMissing = true
            warn("[chicken-farm-sweep] ReplicatedStorage.Paper.Remotes.__remoteevent not found; retrying")
        end
        return false
    end

    local sent, err = pcall(function()
        remote:FireServer("Collect Egg", tostring(math.floor(id)))
    end)

    if not sent then
        warn("[chicken-farm-sweep] FireServer failed: " .. tostring(err))
        return false
    end

    sweep.fired = sweep.fired + 1
    return true
end

-- One full pass over the current span. Returns false if the remote vanished.
local function sweepOnce()
    local sentAny = false

    for step = 0, sweep.span - 1 do
        if not sweep.running and sweep.fired > 0 then
            return sentAny
        end

        local id = sweep.base + step
        if fireId(id) then
            sentAny = true
        end

        sweep.offset = step + 1
        if sweep.offset >= sweep.span then
            sweep.offset = 0
        end
        updateStatus()
        task.wait(sweep.delay)
    end

    return sentAny
end

local function advance()
    sweep.offset = 0
    sweep.pass = sweep.pass + 1

    if sweep.pass > sweep.passes then
        sweep.pass = 1
        sweep.base = sweep.base + sweep.span

        if sweep.base > sweep.endId then
            sweep.running = false
            task.defer(function()
                if autoToggle then
                    autoToggle:Set(false)
                end
                Rayfield:Notify({
                    Title = "Sweep complete",
                    Content = "reached " .. sweep.endId,
                    Duration = 4,
                    Image = 4483362458,
                })
            end)
        end
    end
end

local function startLoop()
    if loopThread then
        return
    end

    loopThread = task.spawn(function()
        while sweep.running do
            sweepOnce()

            if sweep.running then
                advance()
                updateStatus()
            end
        end
        loopThread = nil
    end)
end

local function stopLoop()
    sweep.running = false
    if loopThread then
        pcall(task.cancel, loopThread)
        loopThread = nil
    end
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm Sweep",
    LoadingTitle = "Chicken Farm Sweep",
    LoadingSubtitle = "collect egg sweep",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Sweep", 4483362458)

MainTab:CreateSection("Egg sweep")

statusParagraph = MainTab:CreateParagraph({
    Title = "Status",
    Content = "idle",
})

MainTab:CreateInput({
    Name = "Start id",
    CurrentValue = tostring(sweep.startId),
    PlaceholderText = "2492",
    Callback = function(text)
        local value = tonumber(text)

        if value and value >= 0 and value < 1e15 then
            sweep.startId = math.floor(value)
            sweep.base = math.floor(value)
            sweep.offset = 0
            sweep.pass = 1
            updateStatus()
            return
        end

        warn("[chicken-farm-sweep] start id must be a non-negative number")
    end,
})

MainTab:CreateInput({
    Name = "Stop at id",
    CurrentValue = tostring(sweep.endId),
    PlaceholderText = "3000",
    Callback = function(text)
        local value = tonumber(text)

        if value and value >= 0 and value < 1e15 then
            sweep.endId = math.floor(value)
            updateStatus()
            return
        end

        warn("[chicken-farm-sweep] stop id must be a non-negative number")
    end,
})

MainTab:CreateSlider({
    Name = "Span",
    Range = { 5, 200 },
    Increment = 5,
    Suffix = "ids",
    CurrentValue = sweep.span,
    Flag = "span",
    Callback = function(value)
        sweep.span = math.floor(value)
        updateStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Delay",
    Range = { 0.05, 1 },
    Increment = 0.05,
    Suffix = "s",
    CurrentValue = sweep.delay,
    Flag = "delay",
    Callback = function(value)
        sweep.delay = value
        updateStatus()
    end,
})

MainTab:CreateSlider({
    Name = "Passes per span",
    Range = { 1, 3 },
    Increment = 1,
    Suffix = "passes",
    CurrentValue = sweep.passes,
    Flag = "passes",
    Callback = function(value)
        sweep.passes = math.floor(value)
        updateStatus()
    end,
})

autoToggle = MainTab:CreateToggle({
    Name = "Auto Sweep",
    CurrentValue = false,
    Flag = "autoSweep",
    Callback = function(enabled)
        sweep.running = enabled
        if enabled then
            if sweep.base > sweep.endId then
                sweep.base = sweep.startId
                sweep.pass = 1
                sweep.offset = 0
            end
            startLoop()
        else
            stopLoop()
        end

        Rayfield:Notify({
            Title = "Auto Sweep",
            Content = enabled
                and string.format("span %d, %d pass(es), %.2fs", sweep.span, sweep.passes, sweep.delay)
                or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

MainTab:CreateButton({
    Name = "Run one pass",
    Callback = function()
        local wasRunning = sweep.running
        if not wasRunning then
            sweep.running = true
        end
        sweepOnce()
        if not wasRunning then
            sweep.running = false
            advance()
        end
        updateStatus()
    end,
})

MainTab:CreateButton({
    Name = "Reset to start id",
    Callback = function()
        stopLoop()
        sweep.base = sweep.startId
        sweep.offset = 0
        sweep.pass = 1
        sweep.fired = 0
        updateStatus()
    end,
})

MainTab:CreateSection("Session")

local function teardown()
    stopLoop()

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmSweep and shared.ChickenFarmSweep.destroy == teardown then
        shared.ChickenFarmSweep = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmSweep = { destroy = teardown }
