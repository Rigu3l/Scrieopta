-- Defeat Anime RNG - hub (Rayfield UI)
-- Game: Defeat Anime RNG (PlaceId 92606991708989, UniverseId 10552240401)
--
-- Tab 1  Auto Roll   : fires the roll stand's ProximityPrompt on a timer, tracks results
-- Tab 2  Remotes     : live RemoteEvent / RemoteFunction logger (outbound + inbound)
--
-- Why the roll never showed up in RemoteSpy: the client does not fire a remote to
-- roll. The roll stand is a ProximityPrompt on the player's own base; the SERVER
-- owns ProximityPrompt.Triggered and runs the roll from its own side. The only
-- roll remote the client ever fires is ConfirmedRollRequestEvent, and only from
-- the "Roll Anyway" button on the mythic warning popup.
--   Workspace.Bases.<player>.RollStation.Button.RollButton.ProximityPrompt  <- the roll
--   ReplicatedStorage.RemoteEvents.ConfirmedRollRequestEvent:FireServer()   <- continue anyway
--   ReplicatedStorage.RemoteEvents.RollSuspenseEvent                        <- suspense feed
--   ReplicatedStorage.RemoteEvents.RareRollAnnounceEvent                    <- rare announcement
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Defeat%20Anime%20RNG/main.lua"))()

local Players            = game:GetService("Players")
local ReplicatedStorage  = game:GetService("ReplicatedStorage")
local CollectionService  = game:GetService("CollectionService")
local Workspace          = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

if shared.DefeatAnimeRNG then
    pcall(shared.DefeatAnimeRNG.destroy)
    shared.DefeatAnimeRNG = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or type(Rayfield) ~= "table" then
    warn("[defeat-anime-rng] library load failed: " .. tostring(Rayfield))
    return
end

----------------------------------------------------------------------
-- Shared data
----------------------------------------------------------------------

-- Roll display tag, from ReplicatedStorage.Databases.RollDisplayConfig.
local REVEAL_TAG = "FloatingRollDisplay"

-- Rarity ladder from RarityConfig, ordered by BaseWeight (rarest last).
local RARITY_RANK = {
    Common = 1,
    Uncommon = 2,
    Rare = 3,
    Epic = 4,
    Legendary = 5,
    Mythic = 6,
    Secret = 7,
    Divine = 8,
    Cosmic = 9,
    Limited = 10,
    Exclusive = 11,
    Champion = 12,
}

local function rankOf(rarity)
    return RARITY_RANK[rarity] or 0
end

-- Resolved lazily: nothing here waits, so the window opens even if the game is
-- still streaming remotes or bases in.
local confirmedRoll = nil
local suspenseEvent = nil
local rareAnnounce = nil
local remotesResolved = false

local function resolveRemotes()
    if remotesResolved then
        return
    end

    local folder = ReplicatedStorage:FindFirstChild("RemoteEvents")
    if not folder then
        return
    end

    confirmedRoll = folder:FindFirstChild("ConfirmedRollRequestEvent")
    suspenseEvent = folder:FindFirstChild("RollSuspenseEvent")
    rareAnnounce = folder:FindFirstChild("RareRollAnnounceEvent")
    remotesResolved = true
end

local UnitDatabase = nil

do
    local databases = ReplicatedStorage:FindFirstChild("Databases")
    local module = databases and databases:FindFirstChild("UnitDatabase")
    if module then
        local loaded, result = pcall(require, module)
        if loaded and type(result) == "table" then
            UnitDatabase = result
        end
    end
end

----------------------------------------------------------------------
-- Base / prompt resolution
----------------------------------------------------------------------

local Bases = nil

local function getBases()
    if not Bases or not Bases.Parent then
        Bases = Workspace:FindFirstChild("Bases")
    end

    return Bases
end

local function getOwnBase()
    local bases = getBases()
    if not bases then
        return nil
    end

    local userId = tostring(LocalPlayer.UserId)

    for _, base in ipairs(bases:GetChildren()) do
        local owner = base:FindFirstChild("Owner")
        if owner and owner.Value == userId then
            return base
        end
    end

    return nil
end

local function getRollPrompt()
    local base = getOwnBase()
    if not base then
        return nil
    end

    local station = base:FindFirstChild("RollStation")
    if not station then
        return nil
    end

    local button = station:FindFirstChild("Button")
    if not button then
        return nil
    end

    return button:FindFirstChild("ProximityPrompt", true)
end

local function getRollButtonPart()
    local prompt = getRollPrompt()
    local holder = prompt and prompt.Parent

    if not holder then
        return nil
    end

    if holder:IsA("BasePart") then
        return holder
    end

    return holder:FindFirstChildWhichIsA("BasePart", true)
end

----------------------------------------------------------------------
-- Roll engine
----------------------------------------------------------------------

local rollState = {
    running = false,
    interval = 1.2,
    stopAfter = 0,
    method = "Auto",            -- Auto | Prompt | Confirmed event
    keepEnabled = true,
    pauseOnMythic = true,
    fired = 0,
    revealed = 0,
    startedAt = 0,
    rarityCounts = {},
    recent = {},
    bestRarity = nil,
    bestRank = 0,
    lastError = nil,
    generation = 0,
}

local MAX_RECENT = 12

local statusParagraph = nil
local recentParagraph = nil

local function topRarityLabel()
    if not rollState.bestRarity then
        return "none"
    end

    return rollState.bestRarity
end

local function refreshStatus()
    if not statusParagraph then
        return
    end

    local parts = {}
    local order = {}

    for rarity, count in pairs(rollState.rarityCounts) do
        order[#order + 1] = rarity
    end

    table.sort(order, function(a, b)
        return rankOf(a) < rankOf(b)
    end)

    for _, rarity in ipairs(order) do
        parts[#parts + 1] = string.format("%s %d", rarity, rollState.rarityCounts[rarity])
    end

    statusParagraph:Set({
        Title = "Roll stats",
        Content = string.format(
            "state: %s\nmethod: %s\nrolls fired: %d\nreveals seen: %d\nbest: %s\nby rarity: %s%s",
            rollState.running and "running" or "stopped",
            rollState.method,
            rollState.fired,
            rollState.revealed,
            topRarityLabel(),
            #parts > 0 and table.concat(parts, ", ") or "none",
            rollState.lastError and ("\nlast error: " .. rollState.lastError) or ""
        ),
    })
end

local function refreshRecent()
    if not recentParagraph then
        return
    end

    if #rollState.recent == 0 then
        recentParagraph:Set({
            Title = "Recent rolls",
            Content = "nothing yet",
        })
        return
    end

    local lines = {}

    for index = #rollState.recent, math.max(1, #rollState.recent - MAX_RECENT + 1), -1 do
        lines[#lines + 1] = rollState.recent[index]
    end

    recentParagraph:Set({
        Title = "Recent rolls",
        Content = table.concat(lines, "\n"),
    })
end

local function recordRoll(unitName, rarity)
    rollState.revealed = rollState.revealed + 1

    local label = rarity or "Unknown"
    rollState.rarityCounts[label] = (rollState.rarityCounts[label] or 0) + 1

    local rank = rankOf(rarity)
    if rank > rollState.bestRank then
        rollState.bestRank = rank
        rollState.bestRarity = label
    end

    rollState.recent[#rollState.recent + 1] = string.format(
        "#%d  %s  (%s)",
        rollState.revealed,
        unitName,
        label
    )

    while #rollState.recent > 200 do
        table.remove(rollState.recent, 1)
    end

    refreshStatus()
    refreshRecent()
end

-- Same check the game's own RollMythicWarningController runs: a tagged display
-- model on this stand at or above Mythic means rolling again destroys it.
local function uncollectedAtOrAbove(minimumRank)
    local base = getOwnBase()
    if not base then
        return nil
    end

    local station = base:FindFirstChild("RollStation")
    if not station then
        return nil
    end

    for _, tagged in ipairs(CollectionService:GetTagged(REVEAL_TAG)) do
        if tagged:IsDescendantOf(station) then
            local rarity = tagged:GetAttribute("Rarity")
            local rank = rankOf(rarity)

            if rank >= minimumRank then
                return rarity or "Mythic+"
            end
        end
    end

    return nil
end

local function triggerPrompt(prompt)
    prompt.Enabled = true

    local holder = prompt.Parent

    if rollState.keepEnabled and holder then
        local warning = holder:FindFirstChild("MythicWarningPrompt")
        if warning then
            warning.Enabled = false
        end
    end

    local fire = fireproximityprompt

    if type(fire) == "function" then
        local called, result = pcall(fire, prompt)
        if called and result ~= false then
            return true
        end
    end

    return false
end

local function fireConfirmed()
    resolveRemotes()

    if not confirmedRoll then
        return false
    end

    local called = pcall(function()
        confirmedRoll:FireServer()
    end)

    return called
end

local function rollOnce()
    local prompt = getRollPrompt()

    if rollState.pauseOnMythic then
        local held = uncollectedAtOrAbove(RARITY_RANK.Mythic)
        if held then
            rollState.lastError = "paused - uncollected " .. tostring(held) .. " on the stand"
            refreshStatus()
            return false
        end
    end

    local fired = false

    if rollState.method == "Confirmed event" then
        fired = fireConfirmed()
    elseif rollState.method == "Prompt" then
        fired = prompt ~= nil and triggerPrompt(prompt)
    else
        if prompt then
            fired = triggerPrompt(prompt)
        end

        if not fired then
            fired = fireConfirmed()
        end
    end

    if fired then
        rollState.fired = rollState.fired + 1
        rollState.lastError = nil
    else
        rollState.lastError = prompt and "prompt trigger failed" or "no roll prompt found"
    end

    refreshStatus()
    return fired
end

local function rollLoop(generation)
    while rollState.running and rollState.generation == generation do
        rollOnce()

        if rollState.stopAfter > 0 and rollState.fired >= rollState.stopAfter then
            rollState.running = false
            rollState.lastError = "finished " .. tostring(rollState.fired) .. " rolls"
            refreshStatus()
            break
        end

        -- Small jitter keeps the interval off a fixed cadence.
        local jitter = (math.random() * 0.2) - 0.1
        task.wait(math.max(0.1, rollState.interval + jitter))
    end
end

local function startRoll()
    if rollState.running then
        return
    end

    rollState.running = true
    rollState.generation = rollState.generation + 1
    rollState.startedAt = os.clock()
    refreshStatus()

    task.spawn(rollLoop, rollState.generation)
end

local function stopRoll()
    rollState.running = false
    rollState.generation = rollState.generation + 1
    refreshStatus()
end

local function resetStats()
    rollState.fired = 0
    rollState.revealed = 0
    rollState.rarityCounts = {}
    rollState.recent = {}
    rollState.bestRarity = nil
    rollState.bestRank = 0
    rollState.lastError = nil
    refreshStatus()
    refreshRecent()
end

local function goToRoller()
    local part = getRollButtonPart()
    local character = LocalPlayer.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")

    if not part or not root then
        return false
    end

    root.CFrame = part.CFrame * CFrame.new(0, 3, 0)
    return true
end

-- Result feed. The server tags every revealed unit with REVEAL_TAG and sets a
-- "Rarity" attribute; the model's own Name is the unit.
local revealConnection = CollectionService:GetInstanceAddedSignal(REVEAL_TAG):Connect(function(instance)
    local base = getOwnBase()
    if base and not instance:IsDescendantOf(base) then
        return
    end

    local name = instance.Name
    local known = UnitDatabase and UnitDatabase[name] ~= nil

    task.defer(function()
        if not instance.Parent then
            return
        end

        local rarity = instance:GetAttribute("Rarity")

        if not known and UnitDatabase and UnitDatabase[instance.Name] then
            name = instance.Name
        end

        recordRoll(name, rarity)
    end)
end)

local rareAnnounceConnection = nil

local function connectAnnounce()
    resolveRemotes()

    if rareAnnounceConnection or not rareAnnounce then
        return
    end

    rareAnnounceConnection = rareAnnounce.OnClientEvent:Connect(function(...)
        local first = select(1, ...)
        if first ~= nil then
            rollState.recent[#rollState.recent + 1] = "announce: " .. tostring(first)
            refreshRecent()
        end
    end)
end

task.spawn(function()
    local deadline = os.clock() + 30

    while not remotesResolved and os.clock() < deadline do
        resolveRemotes()
        if remotesResolved then
            break
        end
        task.wait(0.5)
    end

    connectAnnounce()
end)

----------------------------------------------------------------------
-- Remote logger (tab 2)
----------------------------------------------------------------------

local MAX_LINES = 14
local MAX_LOG_LINES = 400

local logger = {
    running = true,
    calls = 0,
    lines = {},
    hooksInstalled = false,
}

local logParagraph = nil
local countParagraph = nil

local function trim(text, limit)
    if #text > limit then
        return text:sub(1, limit - 3) .. "..."
    end

    return text
end

local function describeValue(value)
    local kind = typeof(value)

    if kind == "string" then
        return string.format("%q", trim(value, 60))
    elseif kind == "number" or kind == "boolean" or kind == "nil" then
        return tostring(value)
    elseif kind == "Instance" then
        return value:GetFullName()
    elseif kind == "Vector3" then
        return string.format("(%.1f, %.1f, %.1f)", value.X, value.Y, value.Z)
    elseif kind == "CFrame" then
        return string.format("CFrame(%.1f, %.1f, %.1f)", value.Position.X, value.Position.Y, value.Position.Z)
    elseif kind == "table" then
        local parts = {}
        local count = 0

        for key, inner in pairs(value) do
            count = count + 1
            if count > 6 then
                parts[#parts + 1] = "..."
                break
            end
            parts[#parts + 1] = tostring(key) .. "=" .. describeValue(inner)
        end

        return "{" .. table.concat(parts, ", ") .. "}"
    end

    return "<" .. kind .. ">"
end

local function describeArgs(...)
    local count = select("#", ...)
    if count == 0 then
        return ""
    end

    local parts = {}

    for index = 1, count do
        parts[index] = describeValue((select(index, ...)))
    end

    return table.concat(parts, ", ")
end

local function refreshLog()
    if countParagraph then
        countParagraph:Set({
            Title = "Traffic",
            Content = string.format(
                "calls logged: %d\nhooks: %s\nshowing last %d lines",
                logger.calls,
                logger.hooksInstalled and "installed" or "not installed",
                MAX_LINES
            ),
        })
    end

    if not logParagraph then
        return
    end

    local visible = {}
    local first = math.max(1, #logger.lines - MAX_LINES + 1)

    for index = first, #logger.lines do
        visible[#visible + 1] = logger.lines[index]
    end

    logParagraph:Set({
        Title = "Last traffic",
        Content = #visible > 0 and table.concat(visible, "\n") or "nothing yet",
    })
end

local function logLine(direction, remote, args)
    logger.calls = logger.calls + 1
    logger.lines[#logger.lines + 1] = string.format(
        "%s %s %s",
        direction,
        remote:GetFullName(),
        args ~= "" and args or ""
    )

    while #logger.lines > MAX_LOG_LINES do
        table.remove(logger.lines, 1)
    end

    refreshLog()
end

local function isRemote(instance)
    if typeof(instance) ~= "Instance" then
        return false
    end

    return instance:IsA("RemoteEvent") or instance:IsA("RemoteFunction")
end

local function isLocal(instance)
    local called, folder = pcall(function()
        return instance:FindFirstAncestorOfClass("Player")
    end)

    return called and folder == LocalPlayer
end

local watchedIncoming = {}

local function watchIncoming(instance)
    if typeof(instance) ~= "Instance" or not instance:IsA("RemoteEvent") then
        return
    end

    if watchedIncoming[instance] or isLocal(instance) then
        return
    end

    watchedIncoming[instance] = true

    pcall(function()
        instance.OnClientEvent:Connect(function(...)
            if not logger.running then
                return
            end
            pcall(logLine, "->", instance, describeArgs(...))
        end)
    end)
end

local function installHooks()
    if logger.hooksInstalled then
        return true
    end

    local gotMeta, meta = pcall(getrawmetatable, game)

    if not gotMeta or type(meta) ~= "table" then
        warn("[defeat-anime-rng] no metatable access; outbound logging unavailable")
        return false
    end

    local oldNamecall = rawget(meta, "__namecall")

    if type(oldNamecall) ~= "function" then
        warn("[defeat-anime-rng] game metatable has no __namecall")
        return false
    end

    local hookOk = pcall(function()
        setreadonly(meta, false)

        meta.__namecall = newcclosure(function(self, ...)
            local method = getnamecallmethod()

            if (method == "FireServer" or method == "InvokeServer") and isRemote(self) then
                if logger.running and not isLocal(self) then
                    pcall(logLine, "<--", self, describeArgs(...))
                end
            end

            return oldNamecall(self, ...)
        end)

        setreadonly(meta, true)
    end)

    if not hookOk then
        pcall(setreadonly, meta, true)
        warn("[defeat-anime-rng] hook install failed")
        return false
    end

    logger.hooksInstalled = true

    for _, descendant in ipairs(game:GetDescendants()) do
        if descendant:IsA("RemoteEvent") then
            watchIncoming(descendant)
        end
    end

    game.DescendantAdded:Connect(function(descendant)
        if descendant:IsA("RemoteEvent") then
            watchIncoming(descendant)
        end
    end)

    return true
end

local function clearLog()
    logger.lines = {}
    logger.calls = 0
    refreshLog()
end

----------------------------------------------------------------------
-- UI
----------------------------------------------------------------------

local Window = Rayfield:CreateWindow({
    Name = "Defeat Anime RNG",
    LoadingTitle = "Defeat Anime RNG",
    LoadingSubtitle = "auto roll + remote log",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local RollTab = Window:CreateTab("Auto Roll", 4483362458)

RollTab:CreateSection("Roll")

RollTab:CreateToggle({
    Name = "Auto Roll",
    CurrentValue = false,
    Flag = "autoRoll",
    Callback = function(enabled)
        if enabled then
            startRoll()
        else
            stopRoll()
        end
    end,
})

RollTab:CreateSlider({
    Name = "Seconds between rolls",
    Range = { 0.2, 5 },
    Increment = 0.1,
    Suffix = "s",
    CurrentValue = 1.2,
    Flag = "rollInterval",
    Callback = function(value)
        rollState.interval = value
    end,
})

RollTab:CreateSlider({
    Name = "Stop after N rolls (0 = unlimited)",
    Range = { 0, 2000 },
    Increment = 10,
    Suffix = " rolls",
    CurrentValue = 0,
    Flag = "rollCap",
    Callback = function(value)
        rollState.stopAfter = value
    end,
})

RollTab:CreateDropdown({
    Name = "Trigger method",
    Options = { "Auto", "Prompt", "Confirmed event" },
    CurrentOption = { "Auto" },
    Flag = "rollMethod",
    Callback = function(option)
        if type(option) == "table" then
            option = option[1]
        end
        rollState.method = option
    end,
})

RollTab:CreateToggle({
    Name = "Force prompt enabled (skips mythic warning popup)",
    CurrentValue = true,
    Flag = "keepPrompt",
    Callback = function(enabled)
        rollState.keepEnabled = enabled
    end,
})

RollTab:CreateToggle({
    Name = "Pause on uncollected Mythic+ on the stand",
    CurrentValue = true,
    Flag = "pauseMythic",
    Callback = function(enabled)
        rollState.pauseOnMythic = enabled
    end,
})

RollTab:CreateButton({
    Name = "Roll once",
    Callback = function()
        rollOnce()
    end,
})

RollTab:CreateButton({
    Name = "Go to roller",
    Callback = function()
        goToRoller()
    end,
})

RollTab:CreateSection("Stats")

statusParagraph = RollTab:CreateParagraph({
    Title = "Roll stats",
    Content = "idle",
})

recentParagraph = RollTab:CreateParagraph({
    Title = "Recent rolls",
    Content = "nothing yet",
})

RollTab:CreateButton({
    Name = "Reset stats",
    Callback = resetStats,
})

RollTab:CreateButton({
    Name = "Print stats to console",
    Callback = function()
        print(string.format(
            "[defeat-anime-rng] fired %d, revealed %d, best %s",
            rollState.fired,
            rollState.revealed,
            topRarityLabel()
        ))

        for _, line in ipairs(rollState.recent) do
            print(line)
        end
    end,
})

RollTab:CreateSection("Session")

local sessionParagraph = nil

local function sessionText()
    local base = getOwnBase()
    local prompt = getRollPrompt()

    return string.format(
        "user: %s\nbase: %s\nprompt: %s\nfireproximityprompt: %s",
        LocalPlayer.Name,
        base and base.Name or "not resolved yet",
        prompt and prompt:GetFullName() or "not found",
        type(fireproximityprompt) == "function" and "available" or "missing - using fallback"
    )
end

local function refreshSession()
    if sessionParagraph then
        sessionParagraph:Set({
            Title = "Session",
            Content = sessionText(),
        })
    end
end

sessionParagraph = RollTab:CreateParagraph({
    Title = "Session",
    Content = sessionText(),
})

RollTab:CreateButton({
    Name = "Refresh session info",
    Callback = refreshSession,
})

local RemotesTab = Window:CreateTab("Remotes", 6031075938)

RemotesTab:CreateSection("Traffic")

countParagraph = RemotesTab:CreateParagraph({
    Title = "Traffic",
    Content = "starting...",
})

logParagraph = RemotesTab:CreateParagraph({
    Title = "Last traffic",
    Content = "nothing yet",
})

RemotesTab:CreateSection("Control")

RemotesTab:CreateToggle({
    Name = "Logging",
    CurrentValue = true,
    Flag = "logging",
    Callback = function(enabled)
        logger.running = enabled
        refreshLog()
    end,
})

RemotesTab:CreateButton({
    Name = "Clear log",
    Callback = clearLog,
})

RemotesTab:CreateButton({
    Name = "Print log to console",
    Callback = function()
        print("[defeat-anime-rng] " .. #logger.lines .. " lines logged:")

        for _, line in ipairs(logger.lines) do
            print(line)
        end
    end,
})

----------------------------------------------------------------------
-- Teardown
----------------------------------------------------------------------

local function teardown()
    stopRoll()
    logger.running = false

    pcall(function()
        revealConnection:Disconnect()
    end)

    if rareAnnounceConnection then
        pcall(function()
            rareAnnounceConnection:Disconnect()
        end)
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.DefeatAnimeRNG and shared.DefeatAnimeRNG.destroy == teardown then
        shared.DefeatAnimeRNG = nil
    end
end

RemotesTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.DefeatAnimeRNG = {
    destroy = teardown,
    roll = rollState,
    logger = logger,
    rollOnce = rollOnce,
    start = startRoll,
    stop = stopRoll,
}

installHooks()
refreshStatus()
refreshRecent()
refreshLog()

print("[defeat-anime-rng] loaded - auto roll ready, remotes logging")
