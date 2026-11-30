-- Chicken Farm — remote command probe (Rayfield UI)
-- Captures every remote call the game client sends, so the exact command behind
-- an in-game button (egg collect radius, move speed, egg value, etc.) can be
-- read off and replayed.
--
-- The radius itself lives on the server. The client cannot widen it directly;
-- the game's own upgrade remote has to run. This shows what that remote call is.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/remote_probe.lua"))()

local HttpService = game:GetService("HttpService")

local shared = getgenv and getgenv() or _G

if shared.ChickenFarmProbe then
    pcall(shared.ChickenFarmProbe.destroy)
    shared.ChickenFarmProbe = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or not Rayfield then
    warn("[chicken-farm-probe] library load failed: " .. tostring(Rayfield))
    return
end

local state = {
    active = true,
    paperOnly = true,
}

local MAX_LINES = 10
local lines = {}
local lastCall = nil
local paragraph = nil

local function encodeArgs(...)
    local args = table.pack(...)
    local parts = {}

    for index = 1, args.n do
        local encoded
        local encodedOk, result = pcall(HttpService.JSONEncode, HttpService, args[index])
        if encodedOk and type(result) == "string" then
            encoded = result
        else
            encoded = tostring(args[index])
        end
        parts[#parts + 1] = encoded
    end

    return table.concat(parts, ", ")
end

local function pushLine(text)
    lines[#lines + 1] = "[" .. os.date("%H:%M:%S") .. "] " .. text
    while #lines > MAX_LINES do
        table.remove(lines, 1)
    end

    if paragraph then
        paragraph:Set({
            Title = "Recent remote calls",
            Content = table.concat(lines, "\n"),
        })
    end
end

-- Paper.Remotes.__remotefunction specifically: RemoteFunction, name check plus
-- parent chain so a same-named remote elsewhere never matches.
local function isPaperRemote(remote)
    if typeof(remote) ~= "Instance" or not remote:IsA("RemoteFunction") then
        return false
    end
    if remote.Name ~= "__remotefunction" then
        return false
    end

    local remotes = remote.Parent
    local paper = remotes and remotes.Parent
    return remotes ~= nil
        and remotes.Name == "Remotes"
        and paper ~= nil
        and paper.Name == "Paper"
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm Probe",
    LoadingTitle = "Chicken Farm Probe",
    LoadingSubtitle = "remote command logger",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    ConfigurationSaving = {
        Enabled = false,
    },
    KeySystem = false,
})

local ProbeTab = Window:CreateTab("Probe", 4483362458)

ProbeTab:CreateSection("Live log")

paragraph = ProbeTab:CreateParagraph({
    Title = "Recent remote calls",
    Content = "Nothing captured yet. Click an upgrade in the game.",
})

ProbeTab:CreateToggle({
    Name = "Only Paper remote (less noise)",
    CurrentValue = true,
    Flag = "paperOnly",
    Callback = function(enabled)
        state.paperOnly = enabled
    end,
})

ProbeTab:CreateButton({
    Name = "Copy last call",
    Callback = function()
        if not lastCall then
            Rayfield:Notify({
                Title = "Probe",
                Content = "Nothing captured yet",
                Duration = 2,
                Image = 4483362458,
            })
            return
        end

        local payload = lastCall.name .. ":" .. lastCall.method .. "(" .. lastCall.args .. ")"
        if typeof(setclipboard) == "function" then
            setclipboard(payload)
            Rayfield:Notify({
                Title = "Probe",
                Content = "Copied: " .. payload,
                Duration = 3,
                Image = 4483362458,
            })
        else
            warn("[chicken-farm-probe] setclipboard unavailable: " .. payload)
        end
    end,
})

ProbeTab:CreateButton({
    Name = "Clear log",
    Callback = function()
        table.clear(lines)
        lastCall = nil
        paragraph:Set({
            Title = "Recent remote calls",
            Content = "Log cleared.",
        })
    end,
})

ProbeTab:CreateSection("Session")

local function teardown()
    state.active = false

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmProbe and shared.ChickenFarmProbe.destroy == teardown then
        shared.ChickenFarmProbe = nil
    end
end

ProbeTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmProbe = { destroy = teardown }

-- Hook: the namecall hook stays installed after unload but goes inert, so a
-- second run stacks one pass-through hop and nothing else.
local hooked, hookError = pcall(function()
    local oldNamecall
    oldNamecall = hookmetamethod(game, "__namecall", function(self, ...)
        local method = getnamecallmethod()

        if not state.active
            or (method ~= "InvokeServer" and method ~= "FireServer")
            or typeof(self) ~= "Instance"
            or not (self:IsA("RemoteFunction") or self:IsA("RemoteEvent"))
        then
            return oldNamecall(self, ...)
        end

        if state.paperOnly and not isPaperRemote(self) then
            return oldNamecall(self, ...)
        end

        local argsText = encodeArgs(...)
        lastCall = {
            name = self:GetFullName(),
            method = method,
            args = argsText,
        }

        if method == "InvokeServer" then
            local results = table.pack(oldNamecall(self, ...))
            pushLine(self.Name .. "(" .. argsText .. ") -> " .. encodeArgs(table.unpack(results, 1, results.n)))
            return table.unpack(results, 1, results.n)
        end

        pushLine(self.Name .. "(" .. argsText .. ")")
        return oldNamecall(self, ...)
    end)
end)

if not hooked then
    warn("[chicken-farm-probe] hook failed (needs hookmetamethod + getnamecallmethod): " .. tostring(hookError))
    Rayfield:Notify({
        Title = "Probe",
        Content = "Executor lacks hookmetamethod; log disabled",
        Duration = 6,
        Image = 4483362458,
    })
end

Rayfield:Notify({
    Title = "Chicken Farm Probe",
    Content = "Open the in-game upgrades and click one",
    Duration = 5,
    Image = 4483362458,
})
