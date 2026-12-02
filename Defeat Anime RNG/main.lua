-- Defeat Anime RNG - remote logger (Rayfield UI)
-- Game: Defeat Anime RNG (PlaceId 92606991708989, UniverseId 10552240401)
--
-- First tool for a game with no source dump yet: every RemoteEvent and
-- RemoteFunction the client touches is logged, with its full path and the
-- arguments it was called with. That is the map everything else gets built on.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Defeat%20Anime%20RNG/main.lua"))()
--
-- Read it like this:
--   <-- means the client sent it (FireServer / InvokeServer)
--   ->  means the server sent it (OnClientEvent)
--   [local] marks a BindableEvent or a remote under the local player.

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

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

local MAX_LINES = 18
local MAX_LOG_LINES = 400

local logger = {
    running = true,
    remoteOnly = true,
    calls = 0,
    lines = {},
    hooksInstalled = false,
}

local logParagraph = nil
local countParagraph = nil

local function trim(value, limit)
    local text = tostring(value)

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

local function refreshPanel()
    if countParagraph then
        countParagraph:Set({
            Title = "Traffic",
            Content = string.format(
                "calls logged: %d\nmode: %s\nhooks: %s\nshowing last %d lines",
                logger.calls,
                logger.remoteOnly and "game remotes only" or "everything",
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
    local kind = remote.ClassName
    local path = remote:GetFullName()

    logger.calls = logger.calls + 1
    logger.lines[#logger.lines + 1] = string.format(
        "%s %s (%s) %s",
        direction,
        path,
        kind,
        args ~= "" and args or ""
    )

    while #logger.lines > MAX_LOG_LINES do
        table.remove(logger.lines, 1)
    end

    refreshPanel()
end

local function isRemote(instance)
    if typeof(instance) ~= "Instance" then
        return false
    end

    return instance:IsA("RemoteEvent") or instance:IsA("RemoteFunction")
end

local function isLocal(instance)
    local okParent, localPlayerFolder = pcall(function()
        return instance:FindFirstAncestorOfClass("Player")
    end)

    return okParent and localPlayerFolder == LocalPlayer
end

-- Hooks are best effort: an executor without metatable access still gets the
-- panel, it just stays empty, and the reason is printed once.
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
        warn("[defeat-anime-rng] no metatable access; remote logging unavailable")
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
                if logger.running and (not logger.remoteOnly or not isLocal(self)) then
                    pcall(logLine, "<--", self, describeArgs(...))
                end
            end

            return oldNamecall(self, ...)
        end)

        setreadonly(meta, true)
    end)

    if not hookOk then
        pcall(setreadonly, meta, true)
        warn("[defeat-anime-rng] hook install failed; remote logging unavailable")
        return false
    end

    logger.hooksInstalled = true

    -- Incoming traffic: one listener per RemoteEvent already in the tree, plus
    -- anything replicated later. Connecting is read-only and does not replace
    -- the game's own handlers.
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
    refreshPanel()
end

local Window = Rayfield:CreateWindow({
    Name = "Defeat Anime RNG",
    LoadingTitle = "Defeat Anime RNG",
    LoadingSubtitle = "remote logger",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local MainTab = Window:CreateTab("Remotes", 4483362458)

MainTab:CreateSection("Traffic")

countParagraph = MainTab:CreateParagraph({
    Title = "Traffic",
    Content = "starting...",
})

logParagraph = MainTab:CreateParagraph({
    Title = "Last traffic",
    Content = "nothing yet",
})

MainTab:CreateSection("Control")

MainTab:CreateToggle({
    Name = "Logging",
    CurrentValue = true,
    Flag = "logging",
    Callback = function(enabled)
        logger.running = enabled
        refreshPanel()
    end,
})

MainTab:CreateToggle({
    Name = "Game remotes only (skip LocalPlayer remotes)",
    CurrentValue = true,
    Flag = "remoteOnly",
    Callback = function(enabled)
        logger.remoteOnly = enabled
        refreshPanel()
    end,
})

MainTab:CreateButton({
    Name = "Clear log",
    Callback = clearLog,
})

MainTab:CreateButton({
    Name = "Print log to console",
    Callback = function()
        print("[defeat-anime-rng] " .. #logger.lines .. " lines logged:")

        for _, line in ipairs(logger.lines) do
            print(line)
        end
    end,
})

MainTab:CreateSection("Session")

MainTab:CreateParagraph({
    Title = "Game",
    Content = string.format(
        "PlaceId: %d\nUniverseId: %d\njob: %s",
        game.PlaceId,
        game.GameId,
        game.JobId ~= "" and game.JobId or "single player / no job id"
    ),
})

local function teardown()
    logger.running = false

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.DefeatAnimeRNG and shared.DefeatAnimeRNG.destroy == teardown then
        shared.DefeatAnimeRNG = nil
    end
end

MainTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.DefeatAnimeRNG = {
    destroy = teardown,
    logger = logger,
}

installHooks()
refreshPanel()
print("[defeat-anime-rng] loaded - logging remotes")
