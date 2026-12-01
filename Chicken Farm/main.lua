-- Chicken Farm — main hub (Rayfield UI)
-- Game: Chicken Farm (Skandi Studios), PlaceId 137233438285284
--
-- Every command goes through ReplicatedStorage.Paper.Remotes.__remotefunction:
--   InvokeServer("Deposit Eggs")            auto deposit loop
--   InvokeServer("Collect Cash")            auto collect loop
--   InvokeServer("Merge Chickens")          auto merge loop
--   InvokeServer("Buy Chickens", amount)    auto buy loop, amount 1/5/25/100/1000
--   InvokeServer("Upgrade Process Level")   Upgrade Once + Smart Sell Speed
--   InvokeServer("Upgrade Process Level x10") Smart Sell Speed, rebirth >= 1
-- Eggs are collected by walking the waypoint loop (real touch collection), or
-- by the Eggs tab: __remoteevent:FireServer("Collect Egg", uid), fired from a
-- standing position, a walk-up, or a client-side pull of the egg itself.
-- Obby 2x egg reward is claimed through __remotefunction too:
--   InvokeServer("Claim Obby") -> ok, message, gated on the game's own
--   workspace.Map.EggMultiplierPart.UI.ObbyCd.Available flag

-- Playtime, index and rebirth rewards ride the same remote:
--   InvokeServer("Get Playtime Rewards")         -> ok, Elapsed/Claimed/Rewards
--   InvokeServer("Claim Playtime Reward", index) -> ok, message
--   InvokeServer("Claim Index Reward", milestone) -> ok, message
--   InvokeServer("Rebirth")                      -> ok, message
-- The Rewards tab drives all three. Rebirth only fires while the panel subtitle
-- reads "Requirement:", and the index walk stops as soon as the claim button
-- greys out.

--
-- Smart Sell Speed reads the plot board the game already updates, no require:
--   workspace.Plots[LocalPlayer.Name].Processing.Main.UI.PerSec.Text  speed
--   workspace.Plots[LocalPlayer.Name].Processing.Main.UI.Eggs.Text    queue
--   ...Buttons.UpgradeProcess.Button(.UI.Title/.UI.Cost/.Color)       +1 level
--   ...Buttons.UpgradeProcess10x.Button                               x10
-- Keeps speed at or above N% of the queued eggs and buys the cheapest purchase
-- that closes the gap. There is no purchase cap; it keeps buying until the queue
-- is covered or the button goes red.
--
-- Free money is the group reward pad, paid on the game's own 600s cooldown:
--   workspace.Plots[LocalPlayer.Name].Buttons.CollectGroupReward.Button.Color
--   workspace.Plots[LocalPlayer.Name].GroupReward.Main.UI.Timer.Text  countdown
--   InvokeServer("Claim Group Reward") -> ok, amount
--
-- Buy tier is the purple pad under workspace.Plots[LocalPlayer.Name].Buttons:
--   InvokeServer("Upgrade Buy Tier Level") -> ok, message
-- The game paints its Button purple only when the price is covered and the
-- chicken requirement is met, grey otherwise, and Next reads "[MAX]" at the
-- rebirth cap.
--
-- The Session tab saves every Flag to Scrieopta/ChickenFarmMain.json with its own
-- serialiser (Rayfield only exposes LoadConfiguration, not SaveConfiguration) and
-- can replay it on launch so a re-inject keeps the same settings.
--
-- Smart rebirth measures money gained per second from the cash label and holds
-- spending when the next rebirth price is reachable inside a 1-15 minute window:
--   income/s   PlayerGui.Main.Currencies.Cash.List.Amount  ("$1.23M")
--   price      Modules.Shared.Chickens.GetRebirthReq, mirrored as REBIRTH_REQ
-- While held, buying chickens, sell speed upgrades and buy tier all pause, so
-- the price arrives instead of being spent down. Auto Rebirth still fires the
-- moment the gate opens.
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/main.lua"))()

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService       = game:GetService("HttpService")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

-- Every tuning constant hangs off this table. The main chunk runs close to
-- Luau's 200-local ceiling, and 31 separate top-level constants was a big slice
-- of that budget; one table buys the room back.
local K = {}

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

-- Rayfield schedules its own LoadConfiguration() 4s after injection. That would
-- restore settings whether or not the Session tab's Auto-load toggle is on, and
-- would also switch on its internal per-change auto-save. It is replaced with a
-- no-op so this script owns the save/load lifecycle. Rayfield.Flags still fills
-- in, because registration only depends on ConfigurationSaving.Enabled.
if type(Rayfield.LoadConfiguration) == "function" then
    Rayfield.LoadConfiguration = function() end
end

K.COMMAND_INTERVAL = 1
K.WAYPOINT_TIMEOUT = 12
K.WALK_REACH_DISTANCE = 4

K.WAYPOINTS = {
    Vector3.new(-1, 2, -148),  -- pos1
    Vector3.new(-1, 2, -154),  -- pos2
    Vector3.new(-10, 2, -154), -- pos3
    Vector3.new(-10, 2, -148), -- pos4
}

K.BUY_AMOUNTS = { 1, 5, 25, 100, 1000 }

K.LOOP_KEYS = {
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
    interval = K.COMMAND_INTERVAL,
    buyAmount = 1,
}

-- Sell pipeline state, kept apart from the plain command loops because it reads
-- the plot board and makes a decision per tick instead of repeating one call.
local smart = {
    running = false,
    dryRun = true,
    ratio = 10,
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

-- Set by the income/smart-rebirth section further down. Returns held, reason.
-- Everything that spends cash on a timer asks it first, so one switch can park
-- the buy loops and the sell-speed buyer without stopping them.
local spendGate = nil
K.SPEND_LOOPS = { buyChickens = true, tierUpgrade = true }
local walkStatus = nil

local smartThread = nil
local smartStatus = nil
local smartLog = nil

K.HITBOX_NAME = "ScrieoptaHitbox"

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
            local held = false

            if K.SPEND_LOOPS[key] and spendGate then
                held = spendGate()
            end

            if not held then
                invokeCommand(buildArgs())
            end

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

        if (root.Position - position).Magnitude <= K.WALK_REACH_DISTANCE then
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
            for index, waypoint in ipairs(K.WAYPOINTS) do
                if not state.walking then
                    break
                end

                updateWalkStatus(string.format("walking to pos%d", index))
                local reached = walkTo(waypoint, K.WAYPOINT_TIMEOUT)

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

-- Egg collection -------------------------------------------------------------
-- Eggs sit in workspace.Eggs as Models named with the uid the server wants back:
--   __remoteevent:FireServer("Collect Egg", egg.Name)
-- Attributes on each egg: Tier (always), Type 1 Normal .. 5 Void, Gems, Limited,
-- Weather, and LuckyBlock on dropped lucky blocks (those get skipped).
-- Mode decides how the gap between you and the egg gets closed:
--   Fire - no movement at all, valid when the server trusts the uid alone
--   Walk - Humanoid:MoveTo, valid under distance or line-of-sight checks
--   Pull - egg pivoted onto the character, client side only

K.EGG_PRIORITY = { [1] = 1, [2] = 2, [3] = 3, [4] = 4, [5] = 5 }
K.EGG_PROBE_STATS = { "EggsProcessing", "EggsCollected", "TotalEggs", "Cash" }
K.EGG_TYPE_NAMES = { [1] = "Normal", [2] = "Golden", [3] = "Diamond", [4] = "Rainbow", [5] = "Void" }

local egg = {
    running = false,
    mode = "Walk",
    reach = 250,
    walkStop = 2.5,
    walkTimeout = 5,
    repath = 0.4,
    delay = 0.07,
    ignoreLucky = true,
    ignoreWeather = false,
    destroyLocal = true,
    verify = true,
    verifyDelay = 0.45,
    sent = 0,
    ok = 0,
    no = 0,
    note = "idle",
}

local eggThread = nil
local eggStatus = nil
local eggLog = nil
local eggWalkTarget = nil
local eggWalkStarted = 0
local eggLastFire = 0
local eggSkip = {}
local eggStats = nil

local function updateEggStatus(note)
    if note then
        egg.note = note
    end

    if not eggStatus then
        return
    end

    eggStatus:Set({
        Title = "Egg collector",
        Content = string.format(
            "mode: %s\nstate: %s\nsent: %d  ok: %d  no: %d\nstats probe: %s\n%s",
            egg.mode,
            egg.running and "running" or "stopped",
            egg.sent,
            egg.ok,
            egg.no,
            eggStats and "on" or (eggStats == false and "n/a" or "not loaded"),
            egg.note or "idle"
        ),
    })
end

local function logEgg(message)
    if not eggLog then
        return
    end

    eggLog:Set({
        Title = "Last collect",
        Content = message,
    })
end

local function resolveEggRemote()
    local paper = ReplicatedStorage:FindFirstChild("Paper")
    local remotes = paper and paper:FindFirstChild("Remotes")
    local remote = remotes and remotes:FindFirstChild("__remoteevent")

    if remote and remote:IsA("RemoteEvent") then
        return remote
    end
    return nil
end

-- require(Paper) works in Studio; executors usually refuse it with a capability
-- error, so a failed load turns the probe off instead of the collector.
local function loadEggStats()
    if eggStats ~= nil then
        return eggStats or nil
    end

    local paper = ReplicatedStorage:FindFirstChild("Paper")
    if not paper then
        return nil
    end

    local loaded, module = pcall(require, paper)

    if loaded and type(module) == "table" and module.Stats then
        eggStats = module.Stats
        return eggStats
    end

    eggStats = false
    return nil
end

local function eggSnapshot()
    local snapshot = {}
    local stats = loadEggStats()

    if not stats then
        return snapshot
    end

    for _, name in ipairs(K.EGG_PROBE_STATS) do
        local read, value = pcall(stats.GetValue, stats, name)
        if read and type(value) == "number" then
            snapshot[name] = value
        end
    end

    return snapshot
end

local function eggVerify(before)
    if not egg.verify or next(before) == nil then
        return
    end

    task.delay(egg.verifyDelay, function()
        local after = eggSnapshot()

        for name, value in pairs(before) do
            if after[name] and after[name] ~= value then
                egg.ok = egg.ok + 1
                updateEggStatus()
                return
            end
        end

        egg.no = egg.no + 1
        updateEggStatus()
    end)
end

local function getEggFolder()
    return workspace:FindFirstChild("Eggs")
end

local function getEggPosition(model)
    local part = model.PrimaryPart or model:FindFirstChild("Hitbox")

    if not part then
        part = model:FindFirstChild("Hitbox", true)
    end

    if part and part:IsA("BasePart") then
        return part.Position
    end

    local read, pivot = pcall(function()
        return model:GetPivot()
    end)

    if read and pivot then
        return pivot.Position
    end

    return nil
end

local function isEligibleEgg(model)
    if not model:IsA("Model") then
        return false
    end

    if model:GetAttribute("Tier") == nil then
        return false
    end

    if egg.ignoreLucky and model:GetAttribute("LuckyBlock") ~= nil then
        return false
    end

    if egg.ignoreWeather and model:GetAttribute("Weather") ~= nil then
        return false
    end

    return eggSkip[model] == nil
end

-- Rarest first, nearest first inside a rarity band.
local function eggScan(root, reach)
    local folder = getEggFolder()
    if not folder then
        return {}
    end

    local candidates = {}

    for _, model in ipairs(folder:GetChildren()) do
        if isEligibleEgg(model) then
            local position = getEggPosition(model)

            if position then
                local distance = (root.Position - position).Magnitude

                if distance <= reach then
                    candidates[#candidates + 1] = {
                        model = model,
                        position = position,
                        distance = distance,
                        priority = K.EGG_PRIORITY[model:GetAttribute("Type") or 1] or 1,
                    }
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        if a.priority ~= b.priority then
            return a.priority > b.priority
        end
        return a.distance < b.distance
    end)

    return candidates
end

local function skipEgg(model, seconds)
    eggSkip[model] = true

    task.delay(seconds or 15, function()
        eggSkip[model] = nil
    end)
end

local function fireEgg(model)
    local remote = resolveEggRemote()

    if not remote then
        warnOnce("egg-remote", "__remoteevent not found; retrying")
        return false
    end

    local before = eggSnapshot()

    local sent, err = pcall(function()
        remote:FireServer("Collect Egg", model.Name)
    end)

    if not sent then
        warnOnce("egg-fire", "Collect Egg failed: " .. tostring(err))
        return false
    end

    eggLastFire = os.clock()
    egg.sent = egg.sent + 1

    logEgg(string.format(
        "%s egg (tier %s) - %s",
        K.EGG_TYPE_NAMES[model:GetAttribute("Type") or 1] or "Normal",
        tostring(model:GetAttribute("Tier")),
        model.Name
    ))

    eggVerify(before)

    if egg.destroyLocal then
        pcall(function()
            model:Destroy()
        end)
    end

    updateEggStatus()
    return true
end

-- Fire: no movement. Correct if the server trusts the uid alone.
local function eggFireStep(root)
    local target = eggScan(root, math.huge)[1]

    if not target then
        updateEggStatus("no eggs up")
        return false
    end

    fireEgg(target.model)
    return true
end

-- Walk: legit travel. Correct if the server checks distance or line of sight.
local function eggWalkStep(root, humanoid)
    local target = eggScan(root, egg.reach)[1]

    if not target then
        eggWalkTarget = nil
        updateEggStatus("no eggs in reach")
        return false
    end

    if target.distance <= egg.walkStop then
        humanoid:MoveTo(root.Position)
        eggWalkTarget = nil
        fireEgg(target.model)
        return true
    end

    if eggWalkTarget ~= target.model or os.clock() - eggWalkStarted > egg.repath then
        eggWalkTarget = target.model
        eggWalkStarted = os.clock()
        humanoid:MoveTo(target.position)

        updateEggStatus(string.format(
            "walking to %s egg, %d studs",
            K.EGG_TYPE_NAMES[target.model:GetAttribute("Type") or 1] or "Normal",
            math.floor(target.distance)
        ))
    end

    if os.clock() - eggWalkStarted > egg.walkTimeout then
        skipEgg(target.model)
        eggWalkTarget = nil
        updateEggStatus("egg unreachable, skipped")
    end

    return true
end

-- Pull: bring the egg to you. Client-side pivot of a client-owned model.
local function eggPullStep(root, humanoid)
    local target = eggScan(root, egg.reach)[1]

    if not target then
        updateEggStatus("no eggs in reach")
        return false
    end

    if target.distance > egg.walkStop then
        local moved = pcall(function()
            target.model:PivotTo(CFrame.new(root.Position + Vector3.new(0, 1.5, 0)))
        end)

        if not moved then
            skipEgg(target.model)
            updateEggStatus("egg pull failed, skipped")
            return true
        end

        task.wait(0.12)
    end

    -- The game's own Touched handler usually fires here too; the uid is consumed
    -- once server-side, so a duplicate fire is a no-op.
    fireEgg(target.model)
    return true
end

local function eggTick()
    local humanoid, root = getHumanoid()

    if not humanoid or not root or humanoid.Health <= 0 then
        updateEggStatus("waiting for character")
        return false
    end

    if egg.mode == "Walk" and state.walking then
        updateEggStatus("paused - Auto Walk owns movement")
        return false
    end

    local pause = egg.delay - (os.clock() - eggLastFire)
    if pause > 0 then
        task.wait(pause)
        return true
    end

    if egg.mode == "Fire" then
        return eggFireStep(root)
    end

    if egg.mode == "Pull" then
        return eggPullStep(root, humanoid)
    end

    return eggWalkStep(root, humanoid)
end

local function startEggCollect()
    if eggThread then
        return
    end

    egg.running = true

    eggThread = task.spawn(function()
        while egg.running do
            local ran, busy = pcall(eggTick)

            if not ran then
                warnOnce("egg-tick", "egg tick failed: " .. tostring(busy))
                task.wait(0.25)
            elseif not busy then
                task.wait(0.15)
            end
        end

        eggThread = nil
    end)
end

local function stopEggCollect()
    egg.running = false

    if eggThread then
        pcall(task.cancel, eggThread)
        eggThread = nil
    end

    eggWalkTarget = nil
    updateEggStatus("stopped")
end

-- Obby 2x egg reward ---------------------------------------------------------
-- workspace.Obby.ClaimReward is the gate; its own UI carries the truth:
--   workspace.Map.EggMultiplierPart.UI.ObbyCd.Available.Enabled   gate is open
--   workspace.Map.EggMultiplierPart.UI.ObbyCd.Text                countdown text
-- The game claims through Paper.Network.InvokeServer -> __remotefunction:
--   __remotefunction:InvokeServer("Claim Obby") -> ok, message
-- The same Available flag is false while the Rebirth gate is locked, so nothing
-- fires early.

K.OBBY_REACH = 8
K.OBBY_MIN_RETRY = 5

local obby = {
    running = false,
    mode = "Fire",
    interval = 2,
    claims = 0,
    tries = 0,
    note = "idle",
    gateText = nil,
    lastResult = "none yet",
    lastTryAt = -K.OBBY_MIN_RETRY,
}

local obbyThread = nil
local obbyStatus = nil
local obbyLog = nil

local function updateObbyStatus(note)
    if note then
        obby.note = note
    end

    if not obbyStatus then
        return
    end

    obbyStatus:Set({
        Title = "Obby reward",
        Content = string.format(
            "mode: %s\nstate: %s\ngate: %s\nclaims: %d  tries: %d\n%s",
            obby.mode,
            obby.running and "running" or "stopped",
            obby.gateText or "not read yet",
            obby.claims,
            obby.tries,
            obby.note or "idle"
        ),
    })
end

local function logObby(message)
    obby.lastResult = message

    if obbyLog then
        obbyLog:Set({
            Title = "Last claim",
            Content = message,
        })
    end
end

local function getObbyClaim()
    local obbyFolder = workspace:FindFirstChild("Obby")
    if not obbyFolder then
        return nil
    end

    return obbyFolder:FindFirstChild("ClaimReward")
end

-- A missing or unreadable gate reads as closed, so a renamed folder never turns
-- into a claim loop against the server.
local function readObbyGate()
    local claim = getObbyClaim()
    if not claim then
        return false, "workspace.Obby.ClaimReward not found"
    end

    local map = workspace:FindFirstChild("Map")
    local multiplier = map and map:FindFirstChild("EggMultiplierPart")
    local gui = multiplier and multiplier:FindFirstChild("UI")
    local cooldown = gui and gui:FindFirstChild("ObbyCd")
    local available = cooldown and cooldown:FindFirstChild("Available")

    if not available then
        return false, "obby cooldown label not found"
    end

    local read, open = pcall(function()
        return available.Enabled
    end)

    if not read then
        return false, "obby gate unreadable"
    end

    local text = cooldown.Text
    if text == nil or text == "" then
        text = open and "available" or "on cooldown"
    end

    return open == true, text
end

local function invokeClaimObby()
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing"
    end

    local called, ok, message = pcall(function()
        return remote:InvokeServer("Claim Obby")
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok)
    end

    if ok then
        return true, tostring(message or "claimed")
    end

    return false, tostring(message or "rejected")
end

-- Walk mode: close the distance with real movement, for a server that checks
-- where the claim came from instead of trusting the remote alone.
local function walkToObbyReward()
    local humanoid, root = getHumanoid()
    local claim = getObbyClaim()

    if not humanoid or not root or not claim then
        return false
    end

    local hitbox = claim:FindFirstChild("Hitbox")
    if not hitbox or not hitbox:IsA("BasePart") then
        return false
    end

    if (root.Position - hitbox.Position).Magnitude <= K.OBBY_REACH then
        humanoid:MoveTo(root.Position)
        return true
    end

    humanoid:MoveTo(hitbox.Position)
    return false
end

local function obbyTick(force)
    local open, text = readObbyGate()
    obby.gateText = text

    if not open then
        updateObbyStatus(text)
        return
    end

    if obby.mode == "Walk" and not walkToObbyReward() then
        updateObbyStatus("walking to the obby reward")
        return
    end

    if not force and os.clock() - obby.lastTryAt < K.OBBY_MIN_RETRY then
        updateObbyStatus("gate open - waiting out the retry floor")
        return
    end

    obby.lastTryAt = os.clock()
    obby.tries = obby.tries + 1

    local ok, message = invokeClaimObby()

    if ok then
        obby.claims = obby.claims + 1
        logObby(string.format("#%d claimed - %s", obby.claims, message))
        updateObbyStatus("claimed - " .. message)
    else
        logObby(string.format("#%d rejected - %s", obby.tries, message))
        updateObbyStatus("claim rejected - " .. message)
    end
end

local function startObby()
    if obbyThread then
        return
    end

    obby.running = true

    obbyThread = task.spawn(function()
        while obby.running do
            local done, err = pcall(obbyTick)

            if not done then
                warnOnce("obby-tick", "obby tick failed: " .. tostring(err))
            end

            task.wait(obby.interval)
        end

        obbyThread = nil
    end)
end

local function stopObby()
    obby.running = false

    if obbyThread then
        pcall(task.cancel, obbyThread)
        obbyThread = nil
    end

    updateObbyStatus("stopped")
end
-- Playtime, index and rebirth rewards ---------------------------------------
-- Three more plain remote calls, each with a gate the client can read:
--   InvokeServer("Get Playtime Rewards") -> ok, { Elapsed, Claimed, Rewards }
--   InvokeServer("Claim Playtime Reward", index) -> ok, message
--   InvokeServer("Claim Index Reward", milestone) -> ok, message
--   InvokeServer("Rebirth") -> ok, message
-- Playtime readiness is the reward table's own Time ladder measured against the
-- Elapsed the server just handed back; the panel itself only redraws while open.
-- Index readiness is the claim button the game repaints ("CLAIM!" once the
-- discovery count covers the next milestone). Claiming wants the milestone
-- number, so a rejected attempt is read as "already claimed" and the walk moves
-- up one. Rebirth readiness is the subtitle the game rewrites on every cash
-- change: "Requirement:" affordable, "Requirement" short, "Max rebirth!" done.

K.PLAYTIME_TIMES = {
    60, 180, 300, 600, 900, 1320, 1800, 2400, 3000, 3600, 4500, 5100, 6000, 7200, 10800,
}
K.PLAYTIME_REFRESH = 30
K.INDEX_MILESTONE_COUNT = 26
K.INDEX_STEP = 5
K.INDEX_ATTEMPTS_PER_TICK = 3
K.INDEX_SPECIALS = {
    "Golden", "Spooky", "Pumpkin", "Pie", "Corn", "Scarecrow", "Pilgrim", "Turkey",
}
K.REBIRTH_MIN_RETRY = 5

local playtime = {
    running = false,
    interval = 10,
    claims = 0,
    tries = 0,
    elapsed = nil,
    fetchedAt = 0,
    claimed = {},
    note = "idle",
    lastResult = "none yet",
}

local indexRewards = {
    running = false,
    interval = 6,
    claims = 0,
    tries = 0,
    discovered = nil,
    claimed = {},
    gateText = nil,
    note = "idle",
    lastResult = "none yet",
}

local rebirth = {
    running = false,
    interval = 10,
    count = 0,
    tries = 0,
    gateText = nil,
    progressText = nil,
    note = "idle",
    lastResult = "none yet",
    lastTryAt = -K.REBIRTH_MIN_RETRY,
}

local playtimeThread = nil
local indexThread = nil
local rebirthThread = nil
local playtimeStatus = nil
local playtimeLog = nil
local indexStatus = nil
local indexLog = nil
local rebirthStatus = nil
local rebirthLog = nil

local function formatClock(seconds)
    local total = math.max(0, math.ceil(seconds or 0))
    local hours = total // 3600
    local minutes = total % 3600 // 60
    local secs = total % 60

    if hours > 0 then
        return string.format("%d:%02d:%02d", hours, minutes, secs)
    end

    return string.format("%d:%02d", minutes, secs)
end

local function getPlayerGui()
    return LocalPlayer:FindFirstChild("PlayerGui")
end

-- Playtime ------------------------------------------------------------------

local function playtimeElapsed()
    if playtime.elapsed == nil then
        return nil
    end

    return playtime.elapsed + (os.clock() - playtime.fetchedAt)
end

local function fetchPlaytime()
    local remote = resolveRemote()
    if not remote then
        return false
    end

    local called, ok, data = pcall(function()
        return remote:InvokeServer("Get Playtime Rewards")
    end)

    if not called or not ok or type(data) ~= "table" then
        return false
    end

    playtime.elapsed = tonumber(data.Elapsed) or playtime.elapsed
    playtime.fetchedAt = os.clock()
    playtime.claimed = {}

    local claimed = data.Claimed
    if type(claimed) == "table" then
        for _, value in ipairs(claimed) do
            local index = tonumber(value)
            if index then
                playtime.claimed[index] = true
            end
        end

        for key, value in pairs(claimed) do
            if type(key) == "string" and value then
                local index = tonumber(key)
                if index then
                    playtime.claimed[index] = true
                end
            end
        end
    end

    return true
end

local function invokePlaytime(index)
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing"
    end

    local called, ok, message = pcall(function()
        return remote:InvokeServer("Claim Playtime Reward", index)
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok)
    end

    if ok then
        return true, tostring(message or "claimed")
    end

    return false, tostring(message or "rejected")
end

local function logPlaytime(message)
    playtime.lastResult = message

    if playtimeLog then
        playtimeLog:Set({
            Title = "Last playtime claim",
            Content = message,
        })
    end
end

local function updatePlaytimeStatus(note)
    if note then
        playtime.note = note
    end

    if not playtimeStatus then
        return
    end

    local elapsed = playtimeElapsed() or 0
    local nextIndex = nil
    local remaining = 0

    for index, seconds in ipairs(K.PLAYTIME_TIMES) do
        if not playtime.claimed[index] then
            nextIndex = index
            remaining = seconds - elapsed
            break
        end
    end

    local nextText = "all claimed"

    if nextIndex then
        if remaining > 0 then
            nextText = string.format("#%d in %s", nextIndex, formatClock(remaining))
        else
            nextText = string.format("#%d ready", nextIndex)
        end
    end

    playtimeStatus:Set({
        Title = "Playtime rewards",
        Content = string.format(
            "state: %s\nclaimed: %d  tries: %d\nelapsed: %s\nnext: %s\n%s",
            playtime.running and "running" or "stopped",
            playtime.claims,
            playtime.tries,
            formatClock(elapsed),
            nextText,
            playtime.note or "idle"
        ),
    })
end

local function playtimeTick(force)
    if force or playtime.elapsed == nil or os.clock() - playtime.fetchedAt > K.PLAYTIME_REFRESH then
        fetchPlaytime()
    end

    local elapsed = playtimeElapsed()

    if elapsed == nil then
        updatePlaytimeStatus("Get Playtime Rewards returned nothing")
        return
    end

    for index, seconds in ipairs(K.PLAYTIME_TIMES) do
        if not playtime.claimed[index] then
            if elapsed + 0.5 < seconds then
                break
            end

            playtime.tries = playtime.tries + 1
            local ok, message = invokePlaytime(index)

            if not ok then
                logPlaytime(string.format("#%d rejected - %s", index, message))
                updatePlaytimeStatus("claim rejected - " .. message)
                return
            end

            playtime.claimed[index] = true
            playtime.claims = playtime.claims + 1
            logPlaytime(string.format("#%d claimed - %s", index, message))
            updatePlaytimeStatus("claimed #" .. index)
        end
    end

    updatePlaytimeStatus()
end

-- Index ---------------------------------------------------------------------

local function readIndexGate()
    local gui = getPlayerGui()
    local screen = gui and gui:FindFirstChild("Index")
    local frame = screen and screen:FindFirstChild("Frame")
    local rewards = frame and frame:FindFirstChild("Rewards")

    if not rewards then
        return nil, "index panel not found"
    end

    local claim = rewards:FindFirstChild("Claim")
    local main = claim and claim:FindFirstChild("Main")
    local labelFrame = main and main:FindFirstChild("LabelFrame")
    local label = labelFrame and labelFrame:FindFirstChild("Label")

    if not claim or not label then
        return nil, "index claim button not found"
    end

    local text = tostring(label.Text or "")

    -- The button is hidden once every milestone is claimed; its label keeps
    -- the last text, so visibility is part of the gate.
    if claim.Visible == false then
        return false, text
    end

    return text == "CLAIM!", text
end

-- Paper.Stats is the clean source, but executors refuse require(Paper) with a
-- capability error, so a failed read leaves the count unknown rather than off.
local function readIndexCounts()
    local stats = loadEggStats()

    if not stats then
        return nil
    end

    local readClaimed, claimedValue = pcall(stats.GetValue, stats, "IndexRewardsClaimed")
    if readClaimed and type(claimedValue) == "table" then
        for key, value in pairs(claimedValue) do
            local milestone = tonumber(key)
            if milestone and value then
                indexRewards.claimed[milestone] = true
            end
        end
    end

    local count = 0
    local readChicken, chickenIndex = pcall(stats.GetValue, stats, "ChickenIndex")

    if readChicken and type(chickenIndex) == "table" then
        local seen = {}

        for key, value in pairs(chickenIndex) do
            local tier = tonumber(key)
            if tier and value and not seen[tier] then
                seen[tier] = true
                count = count + 1
            end
        end
    end

    local readSpecial, specialIndex = pcall(stats.GetValue, stats, "SpecialIndex")

    if readSpecial and type(specialIndex) == "table" then
        for _, key in ipairs(K.INDEX_SPECIALS) do
            if specialIndex[key] then
                count = count + 1
            end
        end
    end

    if not (readChicken or readSpecial) then
        return nil
    end

    return count
end

local function invokeIndexClaim(milestone)
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing"
    end

    local called, ok, message = pcall(function()
        return remote:InvokeServer("Claim Index Reward", milestone)
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok)
    end

    if ok then
        return true, tostring(message or "claimed")
    end

    return false, tostring(message or "rejected")
end

local function logIndex(message)
    indexRewards.lastResult = message

    if indexLog then
        indexLog:Set({
            Title = "Last index claim",
            Content = message,
        })
    end
end

local function nextIndexMilestone()
    for milestone = 1, K.INDEX_MILESTONE_COUNT do
        if not indexRewards.claimed[milestone] then
            return milestone
        end
    end

    return nil
end

local function updateIndexStatus(note)
    if note then
        indexRewards.note = note
    end

    if not indexStatus then
        return
    end

    local target = nextIndexMilestone()

    indexStatus:Set({
        Title = "Index rewards",
        Content = string.format(
            "state: %s\nclaimed: %d  tries: %d\ndiscovered: %s\nnext: %s\ngate: %s\n%s",
            indexRewards.running and "running" or "stopped",
            indexRewards.claims,
            indexRewards.tries,
            indexRewards.discovered and tostring(indexRewards.discovered) or "unknown",
            target and string.format("#%d needs %d", target, target * K.INDEX_STEP) or "all claimed",
            indexRewards.gateText or "not read yet",
            indexRewards.note or "idle"
        ),
    })
end

local function indexTick()
    local ready, gateText = readIndexGate()
    indexRewards.gateText = gateText

    if ready == nil then
        updateIndexStatus(gateText)
        return
    end

    if not ready then
        updateIndexStatus("nothing ready - " .. (gateText or "closed"))
        return
    end

    indexRewards.discovered = readIndexCounts() or indexRewards.discovered

    for _ = 1, K.INDEX_ATTEMPTS_PER_TICK do
        local target = nextIndexMilestone()

        if not target then
            updateIndexStatus("all milestone rewards claimed")
            return
        end

        indexRewards.tries = indexRewards.tries + 1
        local ok, message = invokeIndexClaim(target)

        if ok then
            indexRewards.claimed[target] = true
            indexRewards.claims = indexRewards.claims + 1
            logIndex(string.format("#%d claimed - %s", target, message))
            updateIndexStatus("claimed #" .. target)
        else
            -- The button said something is claimable, so a rejection here means
            -- this milestone was already taken: step over it and try the next.
            indexRewards.claimed[target] = true
            logIndex(string.format("#%d rejected - %s", target, message))
        end
    end

    updateIndexStatus()
end

-- Rebirth -------------------------------------------------------------------

local function readRebirthGate()
    local gui = getPlayerGui()
    local screen = gui and gui:FindFirstChild("Rebirth")
    local frame = screen and screen:FindFirstChild("Frame")
    local main = frame and frame:FindFirstChild("Main")

    if not main then
        return false, "rebirth panel not found", nil
    end

    local subtitle = main:FindFirstChild("Subtitle")
    local progress = main:FindFirstChild("Progress")
    local amount = progress and progress:FindFirstChild("Amount")
    local text = subtitle and tostring(subtitle.Text or "") or ""
    local progressText = amount and tostring(amount.Text or "") or nil

    if text == "Max rebirth!" then
        return false, "max rebirth", progressText
    end

    if text == "Requirement:" then
        return true, "requirement met", progressText
    end

    return false, "need more cash", progressText
end

local function invokeRebirth()
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing"
    end

    local called, ok, message = pcall(function()
        return remote:InvokeServer("Rebirth")
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok)
    end

    if ok then
        return true, tostring(message or "rebirthed")
    end

    return false, tostring(message or "rejected")
end

local function logRebirth(message)
    rebirth.lastResult = message

    if rebirthLog then
        rebirthLog:Set({
            Title = "Last rebirth",
            Content = message,
        })
    end
end

local function updateRebirthStatus(note)
    if note then
        rebirth.note = note
    end

    if not rebirthStatus then
        return
    end

    rebirthStatus:Set({
        Title = "Rebirth",
        Content = string.format(
            "state: %s\nrebirths: %d  tries: %d\ngate: %s\nprogress: %s\n%s",
            rebirth.running and "running" or "stopped",
            rebirth.count,
            rebirth.tries,
            rebirth.gateText or "not read yet",
            rebirth.progressText or "not read yet",
            rebirth.note or "idle"
        ),
    })
end

local function rebirthTick(force)
    local open, gateText, progressText = readRebirthGate()
    rebirth.gateText = gateText
    rebirth.progressText = progressText

    if not open then
        updateRebirthStatus(gateText)
        return
    end

    if not force and os.clock() - rebirth.lastTryAt < K.REBIRTH_MIN_RETRY then
        updateRebirthStatus("ready - waiting out the retry floor")
        return
    end

    rebirth.lastTryAt = os.clock()
    rebirth.tries = rebirth.tries + 1

    local ok, message = invokeRebirth()

    if ok then
        rebirth.count = rebirth.count + 1
        logRebirth(string.format("#%d done - %s", rebirth.count, message))
        updateRebirthStatus("rebirthed - " .. message)
    else
        logRebirth(string.format("#%d rejected - %s", rebirth.tries, message))
        updateRebirthStatus("rebirth rejected - " .. message)
    end
end

-- Threads -------------------------------------------------------------------

local function startPlaytime()
    if playtimeThread then
        return
    end

    playtime.running = true

    playtimeThread = task.spawn(function()
        while playtime.running do
            local done, err = pcall(playtimeTick)

            if not done then
                warnOnce("playtime-tick", "playtime tick failed: " .. tostring(err))
            end

            task.wait(playtime.interval)
        end

        playtimeThread = nil
    end)
end

local function stopPlaytime()
    playtime.running = false

    if playtimeThread then
        pcall(task.cancel, playtimeThread)
        playtimeThread = nil
    end

    updatePlaytimeStatus("stopped")
end

local function startIndex()
    if indexThread then
        return
    end

    indexRewards.running = true

    indexThread = task.spawn(function()
        while indexRewards.running do
            local done, err = pcall(indexTick)

            if not done then
                warnOnce("index-tick", "index tick failed: " .. tostring(err))
            end

            task.wait(indexRewards.interval)
        end

        indexThread = nil
    end)
end

local function stopIndex()
    indexRewards.running = false

    if indexThread then
        pcall(task.cancel, indexThread)
        indexThread = nil
    end

    updateIndexStatus("stopped")
end

local function startRebirth()
    if rebirthThread then
        return
    end

    rebirth.running = true

    rebirthThread = task.spawn(function()
        while rebirth.running do
            local done, err = pcall(rebirthTick)

            if not done then
                warnOnce("rebirth-tick", "rebirth tick failed: " .. tostring(err))
            end

            task.wait(rebirth.interval)
        end

        rebirthThread = nil
    end)
end

local function stopRebirth()
    rebirth.running = false

    if rebirthThread then
        pcall(task.cancel, rebirthThread)
        rebirthThread = nil
    end

    updateRebirthStatus("stopped")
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
    part.Name = K.HITBOX_NAME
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

-- Sell pipeline -------------------------------------------------------------
-- Everything here reads the plot UI the game already updates, so it works
-- without require(Paper) (executors refuse that with a capability error).

K.SMART_TICK = 1
K.AFFORDABLE_COLOR = Color3.fromRGB(101, 184, 65)
K.COLOR_TOLERANCE = 0.02

-- Mirrors ReplicatedStorage.Paper.Shared.Number: K, M, B, T then two-letter
-- groups, every step x1000. Reading the game's own labels depends on this being
-- exact, so the list is kept in order instead of hand-written pairs.
K.NUMBER_NAMES = {
    "K", "M", "B", "T", "Qd", "Qn", "Sx", "Sp", "Oc", "No", "De",
    "UDe", "DDe", "TDe", "QdDe", "QnDe", "SxDe", "SpDe", "OcDe", "NoDe",
    "Vt", "UVt", "DVt", "TVt", "QdVt", "QnVt", "SxVt", "SpVt", "OcVt", "NoVt",
    "Tg", "UTg", "DTg", "TTg", "QdTg", "QnTg", "SxTg", "SpTg", "OcTg", "NoTg",
}

K.SUFFIXES = {}

for index, name in ipairs(K.NUMBER_NAMES) do
    K.SUFFIXES[string.lower(name)] = 1000 ^ index
end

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

    local multiplier = K.SUFFIXES[string.lower(suffix or "")]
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
local function matchesColor(color, target)
    if typeof(color) ~= "Color3" or typeof(target) ~= "Color3" then
        return false
    end

    local diff = math.abs(color.R - target.R)
        + math.abs(color.G - target.G)
        + math.abs(color.B - target.B)

    return diff <= K.COLOR_TOLERANCE * 3
end

local function isAffordableColor(color)
    return matchesColor(color, K.AFFORDABLE_COLOR)
end

local function isAffordable(button)
    return button ~= nil and isAffordableColor(button.color)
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

    local index = 0
    local scaled = value

    while scaled >= 1000 and index < #K.NUMBER_NAMES do
        scaled = scaled / 1000
        index = index + 1
    end

    return string.format("%.2f%s", scaled, K.NUMBER_NAMES[index])
end

local function updateSmartStatus(decision)
    smart.lastDecision = decision

    if not smartStatus then
        return
    end

    smartStatus:Set({
        Title = "Sell pipeline",
        Content = string.format(
            "queued eggs: %s\nspeed: %s /s\ntarget: %s /s\nratio: %d%%\n+1 level gives: %s /s\nsource: %s\npurchases: %d (no cap)\nmode: %s\n%s",
            formatNumber(smart.queue),
            formatNumber(smart.speed),
            formatNumber(targetFor(smart.queue, smart.ratio)),
            smart.ratio,
            formatNumber(smart.gain),
            smart.sourceNote,
            smart.purchases,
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
--   3. hold when speed already covers the target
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

    local held, holdReason = nil, nil
    if spendGate then
        held, holdReason = spendGate()
    end

    if held then
        updateSmartStatus(string.format(
            "holding %s (%s) - %s",
            choice,
            costText,
            holdReason or "saving for rebirth"
        ))
        return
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
            task.wait(K.SMART_TICK)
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

-- Income + smart rebirth ------------------------------------------------------
-- Cash comes from the label the game rewrites on every change:
--   PlayerGui.Main.Currencies.Cash.List.Amount   "$1.23M"
-- The price of the next rebirth comes from a mirror of
-- Modules.Shared.Chickens.GetRebirthReq (a static table; executors cannot
-- require it), with the panel copy "$1.2M / 5M" in Rebirth.Frame.Main.Progress
-- as the fallback so a table change cannot leave this blind.
--
-- Money gained per second is an exponential average of the positive steps of the
-- cash label. Negative steps are spending, so they fade the estimate instead of
-- dragging it down; that keeps the number close to gross income whether or not
-- the buy loops are running.
--
-- While the hold is on, the buy-chicken loop, the buy-tier loop and the sell
-- speed buyer all skip their purchases, so cash only goes up until the rebirth
-- price is met.
--
-- Wrapped in a closure on purpose: the main chunk sits right under Luau's 200
-- local ceiling, so this block keeps its working state in its own register
-- window and the rest of the script only sees the sr.* handle.

local sr = (function()
local M = {}

-- Index is rebirth + 2 (entry 1 is the placeholder), same as GetRebirthReq.
local REBIRTH_REQ = {
    0, 1e6, 5e8, 7.5e10, 2e13, 8e14, 4e16, 1.5e18, 7.5e19, 2.5e21,
    9e22, 3e24, 1.5e26, 5e27, 2e29, 2.5e31, 5e33, 8e35, 1.5e38, 3e40,
    2.35e42, 2.25e44, 2.25e46, 2.35e48, 2.7e50, 3.25e52, 4.2e54, 5.85e56,
    8.2e58, 1.4e61, 2.45e63, 4.5e65, 8.65e67, 1.75e70, 3.7e72, 8.1e74,
    1.86e77, 4.45e79, 1.1e82, 2.8e84, 7.45e86,
}

local INCOME_SAMPLE = 1
local INCOME_ALPHA = 0.25
-- Spending seconds must not drag the estimate down (that is what makes the hold
-- under-trigger), so only a real drought erodes it.
local INCOME_STALE_AFTER = 30
local INCOME_STALE_DECAY = 0.9

local income = {
    perSec = 0,
    samples = 0,
    cash = nil,
    lastCash = nil,
    lastAt = 0,
    lastGainAt = 0,
}

local rebirthSmart = {
    enabled = false,
    waitMinutes = 15,
    held = false,
    reason = "off",
    cash = nil,
    cost = nil,
    remaining = nil,
    eta = nil,
}

M.status = nil

local function readCash()
    local gui = getPlayerGui()
    local main = gui and gui:FindFirstChild("Main")
    local amount = main and getUI(main, "Currencies", "Cash", "List", "Amount")

    if not amount then
        return nil
    end

    return parseCompact(amount.Text)
end

local function readRebirthCount()
    local gui = getPlayerGui()
    local main = gui and gui:FindFirstChild("Main")
    local amount = main and getUI(main, "Currencies", "Rebirths", "Amount")

    if not amount then
        return nil
    end

    local value = parseCompact(amount.Text)

    return value and math.floor(value) or nil
end

-- "$1.23M / 5.67M" -> 1.23e6, 5.67e6
local function readPanelRebirth()
    local gui = getPlayerGui()
    local screen = gui and gui:FindFirstChild("Rebirth")
    local main = screen and getUI(screen, "Frame", "Main")
    local amount = main and getUI(main, "Progress", "Amount")
    local text = amount and tostring(amount.Text or "") or ""
    local left, right = text:match("([%d%.%,%a]+)%s*/%s*([%d%.%,%a]+)")

    if not left then
        return nil, nil
    end

    return parseCompact(left), parseCompact(right)
end

local function readRebirthCost()
    local count = readRebirthCount()

    if count then
        local cost = REBIRTH_REQ[count + 2]

        if cost and cost > 0 then
            return cost
        end
    end

    local _, panelCost = readPanelRebirth()

    return panelCost
end

local function sampleIncome()
    local cash = readCash()

    if not cash then
        return
    end

    local now = os.clock()

    if income.lastCash and income.lastAt > 0 then
        local delta = cash - income.lastCash
        local elapsed = now - income.lastAt

        if elapsed > 0 then
            if delta > 0 then
                local instant = delta / elapsed
                local alpha = income.samples < 2 and 1 or INCOME_ALPHA

                income.perSec = income.perSec + (instant - income.perSec) * alpha
                income.samples += 1
                income.lastGainAt = now
            elseif now - income.lastGainAt > INCOME_STALE_AFTER then
                -- nothing gained for a while: the old rate is a lie, erode it
                income.perSec = income.perSec * INCOME_STALE_DECAY
            end
        end
    end

    income.lastCash = cash
    income.lastAt = now
    income.cash = cash
end

local function refreshRebirthSmart()
    local cash = income.cash
    local cost = readRebirthCost()

    rebirthSmart.cash = cash
    rebirthSmart.cost = cost
    rebirthSmart.remaining = (cost and cash) and (cost - cash) or nil

    if not rebirthSmart.enabled then
        rebirthSmart.held = false
        rebirthSmart.reason = "off"
        return
    end

    if not rebirth.running then
        rebirthSmart.held = false
        rebirthSmart.reason = "auto rebirth is off"
        return
    end

    if not cost or not cash then
        rebirthSmart.held = false
        rebirthSmart.reason = "waiting for the cash / rebirth readout"
        return
    end

    local remaining = rebirthSmart.remaining

    if remaining <= 0 then
        rebirthSmart.held = false
        rebirthSmart.eta = 0
        rebirthSmart.reason = "price is met - spending allowed"
        return
    end

    local rate = income.perSec

    if rate <= 0 then
        rebirthSmart.held = false
        rebirthSmart.eta = nil
        rebirthSmart.reason = "no income measured yet"
        return
    end

    local eta = remaining / rate
    rebirthSmart.eta = eta

    if eta <= rebirthSmart.waitMinutes * 60 then
        rebirthSmart.held = true
        rebirthSmart.reason = string.format(
            "holding - rebirth in %s, inside the %dm window",
            formatClock(eta),
            rebirthSmart.waitMinutes
        )
    else
        rebirthSmart.held = false
        rebirthSmart.reason = string.format(
            "spending - rebirth is %s away, outside the %dm window",
            formatClock(eta),
            rebirthSmart.waitMinutes
        )
    end
end

local function updateSmartRebirthStatus()
    if not M.status then
        return
    end

    -- Below 1/s the integer formatter would just say "0", which reads as broken.
    local rateText = income.perSec >= 1
        and formatNumber(income.perSec)
        or string.format("%.2f", income.perSec)

    M.status:Set({
        Title = "Smart rebirth",
        Content = string.format(
            "income: %s/s  (%d samples)\ncash: %s   price: %s\nleft: %s   eta: %s\n%s",
            rateText,
            income.samples,
            formatNumber(rebirthSmart.cash),
            formatNumber(rebirthSmart.cost),
            formatNumber(rebirthSmart.remaining),
            rebirthSmart.eta and formatClock(rebirthSmart.eta) or "?",
            rebirthSmart.held
                and ("HOLDING - " .. tostring(rebirthSmart.reason))
                or tostring(rebirthSmart.reason)
        ),
    })
end

spendGate = function()
    return rebirthSmart.held, rebirthSmart.reason
end

local incomeThread = nil

local function startIncomeMonitor()
    if incomeThread then
        return
    end

    incomeThread = task.spawn(function()
        while true do
            local done, err = pcall(function()
                sampleIncome()
                refreshRebirthSmart()
                updateSmartRebirthStatus()
            end)

            if not done then
                warnOnce("income-tick", "income tick failed: " .. tostring(err))
            end

            task.wait(INCOME_SAMPLE)
        end
    end)
end

M.income = income
M.state = rebirthSmart
M.refresh = refreshRebirthSmart
M.updateStatus = updateSmartRebirthStatus
M.start = startIncomeMonitor

return M
end)()

-- Free money: group reward ------------------------------------------------
-- The pad pays on the game's own 600s cooldown (Tables/IncomeRewards:
-- Group.Cooldown = 600) and the game paints its Button green exactly while the
-- claim is open, so the colour is the gate and the remote is the claim.
--   InvokeServer("Claim Group Reward") -> ok, amount
-- The timer label also spells out the state: "Claim now!", a countdown, or
-- "Finish the tutorial!" while the pad is still locked.

K.GROUP_COOLDOWN = 600
K.GROUP_RETRY_FLOOR = 5
K.GROUP_REJECT_BACKOFF = 60

local groupReward = {
    running = false,
    interval = 5,
    claims = 0,
    tries = 0,
    total = 0,
    rejects = 0,
    gateText = nil,
    nextAt = nil,
    note = "idle",
    lastResult = "none yet",
    lastTryAt = -K.GROUP_RETRY_FLOOR,
}

local groupThread = nil
local groupStatus = nil
local groupLog = nil

local function getGroupPad()
    local plot = getSmartPlot()
    local buttons = plot and plot:FindFirstChild("Buttons")

    if not buttons then
        return nil
    end

    return buttons:FindFirstChild("CollectGroupReward")
end

-- Missing or unreadable pieces read as closed, so a renamed pad can never turn
-- into a claim loop against the server.
local function readGroupGate()
    local pad = getGroupPad()

    if not pad then
        return false, "group reward pad not found"
    end

    local button = pad:FindFirstChild("Button")

    if not button then
        return false, "group reward button not found"
    end

    local plot = getSmartPlot()
    local timer = plot and getUI(plot, "GroupReward", "Main", "UI", "Timer")
    local text = timer and tostring(timer.Text or "") or ""

    if text:find("tutorial", 1, true) then
        return false, "finish the tutorial first"
    end

    if isAffordableColor(button.Color) then
        return true, text ~= "" and text or "ready"
    end

    return false, text ~= "" and text or "on cooldown"
end

local function groupCountdown()
    if not groupReward.nextAt then
        return "next: waiting for the gate"
    end

    local left = groupReward.nextAt - os.clock()

    if left <= 0 then
        return "next: due now"
    end

    return "next: in " .. formatClock(left)
end

local function updateGroupStatus(note)
    if note then
        groupReward.note = note
    end

    if not groupStatus then
        return
    end

    groupStatus:Set({
        Title = "Free money (group reward)",
        Content = string.format(
            "state: %s\nclaims: %d  tries: %d\ntotal: $%s\ngate: %s\n%s\n%s",
            groupReward.running and "running" or "stopped",
            groupReward.claims,
            groupReward.tries,
            formatNumber(groupReward.total),
            groupReward.gateText or "not read yet",
            groupCountdown(),
            groupReward.note or "idle"
        ),
    })
end

local function logGroup(message)
    groupReward.lastResult = message

    if groupLog then
        groupLog:Set({
            Title = "Last free money claim",
            Content = message,
        })
    end
end

local function invokeGroupClaim()
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing", 0
    end

    local called, ok, amount = pcall(function()
        return remote:InvokeServer("Claim Group Reward")
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok), 0
    end

    local value = tonumber(amount) or 0

    if ok then
        return true, string.format("claimed $%s", formatNumber(value)), value
    end

    return false, tostring(amount or "rejected"), 0
end

-- One claim per tick, gated on the pad's own colour. The first reject is retried
-- quickly; a second one means the group or tutorial condition is off, so it backs
-- off instead of hammering the remote.
local function groupTick(force)
    local open, text = readGroupGate()
    groupReward.gateText = text

    if not open then
        updateGroupStatus(text)
        return
    end

    if not force and os.clock() - groupReward.lastTryAt < K.GROUP_RETRY_FLOOR then
        updateGroupStatus("ready - waiting out the retry floor")
        return
    end

    groupReward.lastTryAt = os.clock()
    groupReward.tries = groupReward.tries + 1

    local ok, message, amount = invokeGroupClaim()

    if ok then
        groupReward.claims = groupReward.claims + 1
        groupReward.total = groupReward.total + amount
        groupReward.rejects = 0
        groupReward.nextAt = os.clock() + K.GROUP_COOLDOWN
        logGroup(string.format("#%d %s", groupReward.claims, message))
        updateGroupStatus("claimed - " .. message)
        return
    end

    groupReward.rejects = groupReward.rejects + 1
    groupReward.nextAt = os.clock() + (groupReward.rejects >= 2 and K.GROUP_REJECT_BACKOFF or K.GROUP_RETRY_FLOOR)
    logGroup(string.format("#%d rejected - %s", groupReward.tries, message))
    updateGroupStatus("rejected - " .. message)
end

local function startGroupReward()
    if groupThread then
        return
    end

    groupReward.running = true

    groupThread = task.spawn(function()
        while groupReward.running do
            local done, err = pcall(groupTick)

            if not done then
                warnOnce("group-tick", "group reward tick failed: " .. tostring(err))
            end

            task.wait(groupReward.interval)
        end

        groupThread = nil
    end)
end

local function stopGroupReward()
    groupReward.running = false

    if groupThread then
        pcall(task.cancel, groupThread)
        groupThread = nil
    end

    updateGroupStatus("stopped")
end

-- Buy tier ------------------------------------------------------------------
-- The pad carries the whole state in its own colours and labels:
--   Button.Color        purple (176,61,184) = price covered + chickens met
--                       grey   (105,112,113) = waiting
--   Button.UI.Cur       current tier name
--   Button.UI.Next      next tier name, or "[MAX]" at the rebirth cap
--   Button.UI.Cost      "$price", or "[REQ: Rebirth N]" once the cap is hit
--   InvokeServer("Upgrade Buy Tier Level") -> ok, message

K.TIER_READY_COLOR = Color3.fromRGB(176, 61, 184)
K.TIER_RETRY_FLOOR = 1
K.TIER_REJECT_BACKOFF = 10

local tier = {
    running = false,
    interval = 1,
    level = nil,
    nextLevel = nil,
    buys = 0,
    tries = 0,
    rejects = 0,
    gateText = nil,
    maxed = false,
    note = "idle",
    lastResult = "none yet",
    lastTryAt = -K.TIER_RETRY_FLOOR,
}

local tierThread = nil
local tierStatus = nil
local tierLog = nil

local function getTierPad()
    local plot = getSmartPlot()
    local buttons = plot and plot:FindFirstChild("Buttons")

    if not buttons then
        return nil
    end

    return buttons:FindFirstChild("UpgradeBuyTier")
end

-- Anything unreadable reads as closed, so a renamed pad never turns into a
-- purchase loop against the server.
local function readTierGate()
    local pad = getTierPad()

    if not pad then
        return false, "buy tier pad not found"
    end

    local button = pad:FindFirstChild("Button")
    local ui = button and button:FindFirstChild("UI")

    if not ui then
        return false, "buy tier button not found"
    end

    local curLabel = ui:FindFirstChild("Cur")
    local nextLabel = ui:FindFirstChild("Next")
    local costLabel = ui:FindFirstChild("Cost")

    local curText = curLabel and tostring(curLabel.Text or "") or ""
    local nextText = nextLabel and tostring(nextLabel.Text or "") or ""

    if curText ~= "" then
        tier.level = curText
    end

    if nextText:find("[MAX]", 1, true) then
        tier.nextLevel = nil
        return false, "max tier reached"
    end

    if nextText ~= "" then
        tier.nextLevel = nextText
    end

    if matchesColor(button.Color, K.TIER_READY_COLOR) then
        return true, string.format("%s -> %s", curText ~= "" and curText or "?", nextText ~= "" and nextText or "?")
    end

    local costText = costLabel and tostring(costLabel.Text or "") or ""
    costText = costText:gsub("<[^>]->", "")

    if costText ~= "" then
        return false, costText
    end

    return false, "not ready"
end

local function updateTierStatus(note)
    if note then
        tier.note = note
    end

    if not tierStatus then
        return
    end

    tierStatus:Set({
        Title = "Buy tier",
        Content = string.format(
            "state: %s\ncur: %s\nnext: %s\nbuys: %d  tries: %d\ngate: %s\n%s",
            tier.running and "running" or "stopped",
            tier.level or "unknown",
            tier.maxed and "maxed for this rebirth" or (tier.nextLevel or "unknown"),
            tier.buys,
            tier.tries,
            tier.gateText or "not read yet",
            tier.note or "idle"
        ),
    })
end

local function logTier(message)
    tier.lastResult = message

    if tierLog then
        tierLog:Set({
            Title = "Last tier upgrade",
            Content = message,
        })
    end
end

local function invokeTier()
    local remote = resolveRemote()

    if not remote then
        return false, "remote missing"
    end

    local called, ok, message = pcall(function()
        return remote:InvokeServer("Upgrade Buy Tier Level")
    end)

    if not called then
        return false, "invoke failed: " .. tostring(ok)
    end

    if ok then
        return true, tostring(message or "upgraded")
    end

    return false, tostring(message or "rejected")
end

-- One buy per tick while the pad stays purple. A reject means the game disagrees
-- with the pad (cash spent between frames, cap reached), so it backs off instead
-- of retrying every second.
local function tierTick(force)
    local open, text = readTierGate()
    tier.gateText = text
    tier.maxed = text == "max tier reached"

    if not open then
        updateTierStatus(text)
        return
    end

    if not force and spendGate then
        local held, reason = spendGate()

        if held then
            updateTierStatus("paused - " .. tostring(reason or "saving for rebirth"))
            return
        end
    end

    if not force and os.clock() - tier.lastTryAt < K.TIER_RETRY_FLOOR then
        updateTierStatus("ready - waiting out the retry floor")
        return
    end

    tier.lastTryAt = os.clock()
    tier.tries = tier.tries + 1

    local ok, message = invokeTier()

    if ok then
        tier.buys = tier.buys + 1
        tier.rejects = 0
        logTier(string.format("#%d %s", tier.buys, message))
        updateTierStatus("bought - " .. message)
        return
    end

    tier.rejects = tier.rejects + 1
    tier.lastTryAt = os.clock() + (tier.rejects >= 2 and K.TIER_REJECT_BACKOFF or 0)
    logTier(string.format("#%d rejected - %s", tier.tries, message))
    updateTierStatus("rejected - " .. message)
end

local function startTier()
    if tierThread then
        return
    end

    tier.running = true

    tierThread = task.spawn(function()
        while tier.running do
            local done, err = pcall(tierTick)

            if not done then
                warnOnce("tier-tick", "tier tick failed: " .. tostring(err))
            end

            task.wait(tier.interval)
        end

        tierThread = nil
    end)
end

local function stopTier()
    tier.running = false

    if tierThread then
        pcall(task.cancel, tierThread)
        tierThread = nil
    end

    updateTierStatus("stopped")
end

local Window = Rayfield:CreateWindow({
    Name = "Chicken Farm",
    LoadingTitle = "Chicken Farm",
    LoadingSubtitle = "main hub",
    Theme = "Default",
    DisableRayfieldPrompts = true,
    DisableBuildWarnings = true,
    -- Must stay true: Rayfield only registers an element in Rayfield.Flags when
    -- ConfigurationSaving.Enabled is set, and the Session tab saves by reading
    -- that table. The file name below is a decoy we never read - the library also
    -- auto-loads its own file 4s after injection, which would override the
    -- Session tab's Auto-load toggle, so it is pointed at a throwaway path.
    ConfigurationSaving = {
        Enabled = true,
        FolderName = "Scrieopta",
        FileName = "ChickenFarmLibraryCache",
    },
    KeySystem = false,
})

local FarmTab = Window:CreateTab("Farm", 4483362458)
local EggTab = Window:CreateTab("Eggs")
local RewardsTab = Window:CreateTab("Rewards")
local SessionTab = Window:CreateTab("Session")

FarmTab:CreateSection("Loops")

FarmTab:CreateSlider({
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
    return FarmTab:CreateToggle({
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

FarmTab:CreateSection("Chickens")

local amountOptions = {}
for _, amount in ipairs(K.BUY_AMOUNTS) do
    amountOptions[#amountOptions + 1] = tostring(amount)
end

FarmTab:CreateDropdown({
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

FarmTab:CreateSection("Sell speed")

FarmTab:CreateButton({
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

smartStatus = FarmTab:CreateParagraph({
    Title = "Sell pipeline",
    Content = "reading...",
})

smartLog = FarmTab:CreateParagraph({
    Title = "Last actions",
    Content = "none yet",
})

FarmTab:CreateToggle({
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

FarmTab:CreateSlider({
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

FarmTab:CreateToggle({
    Name = "Dry run (no purchases)",
    CurrentValue = true,
    Flag = "smartDryRun",
    Callback = function(enabled)
        smart.dryRun = enabled
        updateSmartStatus()
    end,
})

FarmTab:CreateButton({
    Name = "Read pipeline now",
    Callback = function()
        local done, err = pcall(smartTick)
        if not done then
            warn("[chicken-farm-main] read failed: " .. tostring(err))
        end
    end,
})

FarmTab:CreateButton({
    Name = "Reset purchase count",
    Callback = function()
        smart.purchases = 0
        updateSmartStatus()
    end,
})

FarmTab:CreateSection("Buy tier")

tierStatus = FarmTab:CreateParagraph({
    Title = "Buy tier",
    Content = "idle",
})

tierLog = FarmTab:CreateParagraph({
    Title = "Last tier upgrade",
    Content = "none yet",
})

FarmTab:CreateToggle({
    Name = "Auto Upgrade Tier",
    CurrentValue = false,
    Flag = "tierUpgrade",
    Callback = function(enabled)
        if enabled then
            startTier()
        else
            stopTier()
        end

        Rayfield:Notify({
            Title = "Auto Upgrade Tier",
            Content = enabled and "buying the tier pad while it is purple" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

FarmTab:CreateSlider({
    Name = "Tier check interval",
    Range = { 0.5, 5 },
    Increment = 0.5,
    Suffix = "s",
    CurrentValue = tier.interval,
    Flag = "tierInterval",
    Callback = function(value)
        tier.interval = value
        updateTierStatus()
    end,
})

FarmTab:CreateButton({
    Name = "Upgrade tier now",
    Callback = function()
        local done, err = pcall(tierTick, true)

        if not done then
            warn("[chicken-farm-main] tier upgrade failed: " .. tostring(err))
        end
    end,
})

EggTab:CreateSection("Eggs")

eggStatus = EggTab:CreateParagraph({
    Title = "Egg collector",
    Content = "idle",
})

eggLog = EggTab:CreateParagraph({
    Title = "Last collect",
    Content = "none yet",
})

EggTab:CreateToggle({
    Name = "Auto Collect Eggs",
    CurrentValue = false,
    Flag = "eggCollect",
    Callback = function(enabled)
        if enabled then
            startEggCollect()
        else
            stopEggCollect()
        end

        Rayfield:Notify({
            Title = "Auto Collect Eggs",
            Content = string.format("%s - %s mode", enabled and "on" or "stopped", egg.mode),
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

EggTab:CreateDropdown({
    Name = "Reach mode",
    Options = { "Fire (no movement)", "Walk (move to egg)", "Pull (egg to you)" },
    CurrentOption = { "Walk (move to egg)" },
    Flag = "eggMode",
    Callback = function(options)
        local pick = options[1] or ""

        if pick:find("Fire") then
            egg.mode = "Fire"
        elseif pick:find("Pull") then
            egg.mode = "Pull"
        else
            egg.mode = "Walk"
        end

        updateEggStatus()
    end,
})

EggTab:CreateSlider({
    Name = "Collect delay",
    Range = { 0.05, 1 },
    Increment = 0.05,
    Suffix = "s",
    CurrentValue = egg.delay,
    Flag = "eggDelay",
    Callback = function(value)
        egg.delay = value
    end,
})

EggTab:CreateSlider({
    Name = "Max reach",
    Range = { 5, 500 },
    Increment = 5,
    Suffix = "studs",
    CurrentValue = egg.reach,
    Flag = "eggReach",
    Callback = function(value)
        egg.reach = math.floor(value)
    end,
})

EggTab:CreateSlider({
    Name = "Walk stop distance",
    Range = { 1, 8 },
    Increment = 0.5,
    Suffix = "studs",
    CurrentValue = egg.walkStop,
    Flag = "eggWalkStop",
    Callback = function(value)
        egg.walkStop = value
    end,
})

EggTab:CreateSlider({
    Name = "Walk timeout",
    Range = { 2, 20 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = egg.walkTimeout,
    Flag = "eggWalkTimeout",
    Callback = function(value)
        egg.walkTimeout = math.floor(value)
    end,
})

EggTab:CreateSection("Egg filters")

EggTab:CreateToggle({
    Name = "Skip lucky blocks",
    CurrentValue = true,
    Flag = "eggSkipLucky",
    Callback = function(enabled)
        egg.ignoreLucky = enabled
    end,
})

EggTab:CreateToggle({
    Name = "Skip weather eggs",
    CurrentValue = false,
    Flag = "eggSkipWeather",
    Callback = function(enabled)
        egg.ignoreWeather = enabled
    end,
})

EggTab:CreateToggle({
    Name = "Hide egg locally after firing",
    CurrentValue = true,
    Flag = "eggDestroyLocal",
    Callback = function(enabled)
        egg.destroyLocal = enabled
    end,
})

EggTab:CreateToggle({
    Name = "Server accept probe",
    CurrentValue = true,
    Flag = "eggVerify",
    Callback = function(enabled)
        egg.verify = enabled
        updateEggStatus()
    end,
})

EggTab:CreateButton({
    Name = "Reset counters",
    Callback = function()
        egg.sent, egg.ok, egg.no = 0, 0, 0
        updateEggStatus()
    end,
})

EggTab:CreateButton({
    Name = "Probe one egg now",
    Callback = function()
        local humanoid, root = getHumanoid()
        if not root then
            return
        end

        local target = eggScan(root, math.huge)[1]

        if not target then
            logEgg("no eggs up to probe")
            return
        end

        fireEgg(target.model)
    end,
})

EggTab:CreateSection("Obby reward")

obbyStatus = EggTab:CreateParagraph({
    Title = "Obby reward",
    Content = "idle",
})

obbyLog = EggTab:CreateParagraph({
    Title = "Last claim",
    Content = "none yet",
})

EggTab:CreateToggle({
    Name = "Auto Claim 2x Egg Reward (Obby)",
    CurrentValue = false,
    Flag = "obbyClaim",
    Callback = function(enabled)
        if enabled then
            startObby()
        else
            stopObby()
        end

        Rayfield:Notify({
            Title = "Auto Claim Obby",
            Content = string.format("%s - %s mode", enabled and "on" or "stopped", obby.mode),
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

EggTab:CreateDropdown({
    Name = "Obby claim mode",
    Options = { "Fire (claim anywhere)", "Walk (walk to the obby first)" },
    CurrentOption = { "Fire (claim anywhere)" },
    Flag = "obbyMode",
    Callback = function(options)
        local pick = options[1] or ""

        if pick:find("Walk") then
            obby.mode = "Walk"
        else
            obby.mode = "Fire"
        end

        updateObbyStatus()
    end,
})

EggTab:CreateSlider({
    Name = "Obby check interval",
    Range = { 0.5, 10 },
    Increment = 0.5,
    Suffix = "s",
    CurrentValue = obby.interval,
    Flag = "obbyInterval",
    Callback = function(value)
        obby.interval = value
    end,
})

EggTab:CreateButton({
    Name = "Claim obby now",
    Callback = function()
        local done, err = pcall(obbyTick, true)

        if not done then
            warn("[chicken-farm-main] obby claim failed: " .. tostring(err))
        end
    end,
})
EggTab:CreateSection("Movement")

walkStatus = EggTab:CreateParagraph({
    Title = "Walk status",
    Content = "idle",
})

EggTab:CreateSlider({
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

EggTab:CreateToggle({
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

EggTab:CreateSection("Hitbox")

EggTab:CreateSlider({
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

EggTab:CreateToggle({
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
RewardsTab:CreateSection("Playtime rewards")

playtimeStatus = RewardsTab:CreateParagraph({
    Title = "Playtime rewards",
    Content = "idle",
})

playtimeLog = RewardsTab:CreateParagraph({
    Title = "Last playtime claim",
    Content = "none yet",
})

RewardsTab:CreateToggle({
    Name = "Auto Claim Playtime Rewards",
    CurrentValue = false,
    Flag = "playtimeClaim",
    Callback = function(enabled)
        if enabled then
            startPlaytime()
        else
            stopPlaytime()
        end

        Rayfield:Notify({
            Title = "Playtime rewards",
            Content = enabled and "claiming every ready milestone" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

RewardsTab:CreateSlider({
    Name = "Playtime check interval",
    Range = { 2, 60 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = playtime.interval,
    Flag = "playtimeInterval",
    Callback = function(value)
        playtime.interval = math.floor(value)
    end,
})

RewardsTab:CreateButton({
    Name = "Claim playtime now",
    Callback = function()
        local done, err = pcall(playtimeTick, true)

        if not done then
            warn("[chicken-farm-main] playtime claim failed: " .. tostring(err))
        end
    end,
})

RewardsTab:CreateSection("Index rewards")

indexStatus = RewardsTab:CreateParagraph({
    Title = "Index rewards",
    Content = "idle",
})

indexLog = RewardsTab:CreateParagraph({
    Title = "Last index claim",
    Content = "none yet",
})

RewardsTab:CreateToggle({
    Name = "Auto Claim Index Rewards",
    CurrentValue = false,
    Flag = "indexClaim",
    Callback = function(enabled)
        if enabled then
            startIndex()
        else
            stopIndex()
        end

        Rayfield:Notify({
            Title = "Index rewards",
            Content = enabled and "claiming while the button is green" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

RewardsTab:CreateSlider({
    Name = "Index check interval",
    Range = { 2, 60 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = indexRewards.interval,
    Flag = "indexInterval",
    Callback = function(value)
        indexRewards.interval = math.floor(value)
    end,
})

RewardsTab:CreateButton({
    Name = "Claim index now",
    Callback = function()
        local done, err = pcall(indexTick)

        if not done then
            warn("[chicken-farm-main] index claim failed: " .. tostring(err))
        end
    end,
})

RewardsTab:CreateSection("Rebirth")

rebirthStatus = RewardsTab:CreateParagraph({
    Title = "Rebirth",
    Content = "idle",
})

rebirthLog = RewardsTab:CreateParagraph({
    Title = "Last rebirth",
    Content = "none yet",
})

RewardsTab:CreateToggle({
    Name = "Auto Rebirth",
    CurrentValue = false,
    Flag = "autoRebirth",
    Callback = function(enabled)
        if enabled then
            startRebirth()
        else
            stopRebirth()
        end

        Rayfield:Notify({
            Title = "Auto Rebirth",
            Content = enabled and "rebirthing the moment the cost is met" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

RewardsTab:CreateSlider({
    Name = "Rebirth check interval",
    Range = { 2, 60 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = rebirth.interval,
    Flag = "rebirthInterval",
    Callback = function(value)
        rebirth.interval = math.floor(value)
    end,
})

RewardsTab:CreateButton({
    Name = "Rebirth now",
    Callback = function()
        local done, err = pcall(rebirthTick, true)

        if not done then
            warn("[chicken-farm-main] rebirth failed: " .. tostring(err))
        end
    end,
})

RewardsTab:CreateSection("Smart rebirth")

sr.status = RewardsTab:CreateParagraph({
    Title = "Smart rebirth",
    Content = "idle",
})

RewardsTab:CreateToggle({
    Name = "Hold spending to save for rebirth",
    CurrentValue = false,
    Flag = "smartRebirth",
    Callback = function(enabled)
        sr.state.enabled = enabled
        sr.refresh()
        sr.updateStatus()

        Rayfield:Notify({
            Title = "Smart rebirth",
            Content = enabled
                and string.format(
                    "buying chickens, sell speed and buy tier pause while rebirth is within %dm of income",
                    sr.state.waitMinutes
                )
                or "spending is no longer held",
            Duration = 3,
            Image = 4483362458,
        })
    end,
})

RewardsTab:CreateSlider({
    Name = "Save-for-rebirth window",
    Range = { 1, 15 },
    Increment = 1,
    Suffix = "m",
    CurrentValue = sr.state.waitMinutes,
    Flag = "smartRebirthWindow",
    Callback = function(value)
        sr.state.waitMinutes = math.floor(value)
        sr.refresh()
        sr.updateStatus()
    end,
})

RewardsTab:CreateSection("Free money")

groupStatus = RewardsTab:CreateParagraph({
    Title = "Free money (group reward)",
    Content = "idle",
})

groupLog = RewardsTab:CreateParagraph({
    Title = "Last free money claim",
    Content = "none yet",
})

RewardsTab:CreateToggle({
    Name = "Auto Claim Free Money (group reward)",
    CurrentValue = false,
    Flag = "groupRewardClaim",
    Callback = function(enabled)
        if enabled then
            startGroupReward()
        else
            stopGroupReward()
        end

        Rayfield:Notify({
            Title = "Free money",
            Content = enabled and "claiming every 10 minutes when the pad is green" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

RewardsTab:CreateSlider({
    Name = "Free money check interval",
    Range = { 2, 60 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = groupReward.interval,
    Flag = "groupRewardInterval",
    Callback = function(value)
        groupReward.interval = math.floor(value)
        updateGroupStatus()
    end,
})

RewardsTab:CreateButton({
    Name = "Claim free money now",
    Callback = function()
        local done, err = pcall(groupTick, true)

        if not done then
            warn("[chicken-farm-main] group reward claim failed: " .. tostring(err))
        end
    end,
})

-- Session: saved settings ----------------------------------------------------
-- Rayfield only exposes LoadConfiguration; its SaveConfiguration is a file-local
-- function inside the library, so Rayfield:SaveConfiguration() threw "attempt to
-- call missing method 'SaveConfiguration'". The flags are serialised here instead,
-- in the same shape the library's own loader expects, to a path this script owns.
--
-- Closure for the same reason as the income block: these helpers are ~20 locals
-- the main chunk cannot afford. cfg.* is the whole public surface.

local cfg = (function()
local M = {}

local CONFIG_FOLDER = "Scrieopta"
local CONFIG_FILE = "ChickenFarmMain"
local CONFIG_PATH = CONFIG_FOLDER .. "/" .. CONFIG_FILE .. ".json"
-- The library's own file, from before this script serialised flags itself. Still
-- read so those settings are not lost, and migrated on first load.
local LEGACY_PATH = CONFIG_FOLDER .. "/" .. CONFIG_FILE .. ".rfld"
-- Throwaway target for the library's ConfigurationSaving (see CreateWindow).
local DECOY_PATH = CONFIG_FOLDER .. "/ChickenFarmLibraryCache.rfld"
local AUTOLOAD_PATH = CONFIG_FOLDER .. "/" .. CONFIG_FILE .. ".autoload"

-- "{}" is what a save writes when no flag was registered - treat it as no save.
local MIN_CONFIG_BYTES = 3

M.status = nil

local function fileSize(path)
    local read, size = pcall(function()
        return #readfile(path)
    end)

    if read and type(size) == "number" then
        return size
    end

    return nil
end

local function fileExists(path)
    local done, exists = pcall(function()
        return isfile(path)
    end)

    return done and exists == true
end

local function isUsableConfig(path)
    if not fileExists(path) then
        return false
    end

    local size = fileSize(path)

    return size ~= nil and size > MIN_CONFIG_BYTES
end

-- Own file first, library file as fallback. Empty files are skipped so a bad
-- save can never mask a good one.
local function pickConfigPath()
    for _, path in ipairs({ CONFIG_PATH, LEGACY_PATH }) do
        if isUsableConfig(path) then
            return path
        end
    end

    return nil
end

local function configFileSize()
    local path = pickConfigPath()

    return path and fileSize(path) or nil
end

local function configAutoloadEnabled()
    local read, value = pcall(function()
        return readfile(AUTOLOAD_PATH)
    end)

    return read and value == "1" or false
end

local function setConfigAutoload(enabled)
    local done, err = pcall(function()
        if enabled then
            if not isfolder(CONFIG_FOLDER) then
                makefolder(CONFIG_FOLDER)
            end
            writefile(AUTOLOAD_PATH, "1")
        else
            delfile(AUTOLOAD_PATH)
        end
    end)

    if not done then
        warn("[chicken-farm-main] auto-load toggle failed: " .. tostring(err))
    end
end

-- Flags are the live element tables: CurrentValue for toggles/sliders/inputs,
-- CurrentKeybind for keybinds, CurrentOption for dropdowns, Color for pickers.
local function packFlags()
    local flags = Rayfield and Rayfield.Flags

    if type(flags) ~= "table" then
        return nil, "library exposes no Flags table"
    end

    local data, count = {}, 0

    for name, flag in pairs(flags) do
        if type(flag) == "table" and type(name) == "string" then
            local value

            if flag.Type == "ColorPicker" then
                local color = flag.Color

                if typeof(color) == "Color3" then
                    value = {
                        R = math.round(color.R * 255),
                        G = math.round(color.G * 255),
                        B = math.round(color.B * 255),
                    }
                end
            else
                value = flag.CurrentValue

                if value == nil then value = flag.CurrentKeybind end
                if value == nil then value = flag.CurrentOption end
                if value == nil then value = flag.Color end
            end

            if typeof(value) == "Color3" then
                value = {
                    R = math.round(value.R * 255),
                    G = math.round(value.G * 255),
                    B = math.round(value.B * 255),
                }
            end

            if value ~= nil then
                data[name] = value
                count += 1
            end
        end
    end

    return data, count
end

-- Replaying through Flag:Set is what fires each element's Callback, which is how
-- loading turns the loops back on.
local function applyFlags(data)
    local flags = Rayfield and Rayfield.Flags
    local applied, skipped = 0, 0

    if type(flags) ~= "table" then
        return 0, 0, "library exposes no Flags table"
    end

    for name, value in pairs(data) do
        local flag = flags[name]

        if type(flag) == "table" and type(flag.Set) == "function" then
            local done = pcall(function()
                if type(value) == "table" and value.R and value.G and value.B then
                    flag:Set(Color3.fromRGB(
                        tonumber(value.R) or 255,
                        tonumber(value.G) or 255,
                        tonumber(value.B) or 255
                    ))
                else
                    flag:Set(value)
                end
            end)

            if done then
                applied += 1
            else
                skipped += 1
            end
        else
            skipped += 1
        end
    end

    return applied, skipped
end

-- Number of elements the library actually registered. If this is 0 the panel was
-- built without ConfigurationSaving.Enabled and there is nothing to save.
local function liveFlagCount()
    local flags = Rayfield and Rayfield.Flags
    local count = 0

    if type(flags) == "table" then
        for _ in pairs(flags) do
            count += 1
        end
    end

    return count
end

-- Exposed as shared.ChickenFarmMain.configInfo() - one call tells you which file
-- the panel is reading, how big it is, and how many flags the library registered.
local function configInfo()
    return {
        using = pickConfigPath(),
        path = CONFIG_PATH,
        pathBytes = fileSize(CONFIG_PATH),
        legacyPath = LEGACY_PATH,
        legacyBytes = fileSize(LEGACY_PATH),
        decoyBytes = fileSize(DECOY_PATH),
        flags = liveFlagCount(),
        autoload = configAutoloadEnabled(),
    }
end

local function writeConfig()
    local data, count = packFlags()

    if not data then
        return false, count
    end

    -- Never trade a good file for an empty one.
    if count == 0 then
        return false, "library registered 0 flags - check ConfigurationSaving.Enabled"
    end

    if not isfolder(CONFIG_FOLDER) then
        makefolder(CONFIG_FOLDER)
    end

    writefile(CONFIG_PATH, HttpService:JSONEncode(data))

    return true, count
end

local function updateConfigStatus(note)
    if not M.status then
        return
    end

    local path = pickConfigPath() or CONFIG_PATH
    local size = configFileSize()

    M.status:Set({
        Title = "Saved settings",
        Content = string.format(
            "file: %s\nsaved: %s\n%s",
            path,
            size and string.format("%d bytes", size) or "none yet",
            note or "save once to lock your settings in"
        ),
    })
end

local function saveConfig(quiet)
    local done, written, count = pcall(writeConfig)

    if not done then
        local err = written
        updateConfigStatus("save failed - " .. tostring(err))
        warn("[chicken-farm-main] save settings failed: " .. tostring(err))

        if not quiet then
            Rayfield:Notify({
                Title = "Save settings",
                Content = "failed - see console",
                Duration = 3,
                Image = 4483362458,
            })
        end

        return false
    end

    if not written then
        -- count holds the reason packFlags bailed out with
        updateConfigStatus("save failed - " .. tostring(count))
        warn("[chicken-farm-main] save settings failed: " .. tostring(count))

        if not quiet then
            Rayfield:Notify({
                Title = "Save settings",
                Content = "failed - see console",
                Duration = 3,
                Image = 4483362458,
            })
        end

        return false
    end

    updateConfigStatus(string.format("written just now - %d flags", count))

    if not quiet then
        Rayfield:Notify({
            Title = "Save settings",
            Content = string.format("%d settings written to %s", count, CONFIG_PATH),
            Duration = 3,
            Image = 4483362458,
        })
    end

    return true
end

local function loadConfig(quiet)
    local path = pickConfigPath()

    if not path then
        updateConfigStatus("nothing saved yet")

        if not quiet then
            Rayfield:Notify({
                Title = "Load settings",
                Content = "no saved settings - use Save first",
                Duration = 3,
                Image = 4483362458,
            })
        end

        return false
    end

    local decoded, data = pcall(function()
        return HttpService:JSONDecode(readfile(path))
    end)

    if not decoded or type(data) ~= "table" or next(data) == nil then
        local err = decoded and "file is empty or not a settings table" or data
        updateConfigStatus("load failed - " .. tostring(err))
        warn("[chicken-farm-main] load settings failed: " .. tostring(err))

        if not quiet then
            Rayfield:Notify({
                Title = "Load settings",
                Content = "failed - see console",
                Duration = 3,
                Image = 4483362458,
            })
        end

        return false
    end

    local savedCount = 0
    for _ in pairs(data) do
        savedCount += 1
    end

    local applied, skipped, reason = applyFlags(data)

    if applied == 0 then
        local err = reason or string.format(
            "0 of %d saved settings matched (panel registered %d flags)",
            savedCount,
            liveFlagCount()
        )
        updateConfigStatus("load failed - " .. tostring(err))
        warn("[chicken-farm-main] load settings failed: " .. tostring(err))

        if not quiet then
            Rayfield:Notify({
                Title = "Load settings",
                Content = "failed - see console",
                Duration = 3,
                Image = 4483362458,
            })
        end

        return false
    end

    -- Settings from the library-owned file get copied to this script's own path
    -- the first time they are replayed.
    if path == LEGACY_PATH then
        pcall(writeConfig)
    end

    updateConfigStatus(string.format(
        "restored just now - %d applied%s",
        applied,
        skipped > 0 and string.format(", %d unknown", skipped) or ""
    ))

    if not quiet then
        Rayfield:Notify({
            Title = "Load settings",
            Content = string.format("%d settings restored", applied),
            Duration = 3,
            Image = 4483362458,
        })
    end

    return true
end

local function deleteConfig()
    local done, err = pcall(function()
        for _, path in ipairs({ CONFIG_PATH, LEGACY_PATH, DECOY_PATH }) do
            if fileExists(path) then
                delfile(path)
            end
        end
    end)

    if done then
        updateConfigStatus("deleted")
    else
        updateConfigStatus("delete failed - " .. tostring(err))
    end

    Rayfield:Notify({
        Title = "Delete settings",
        Content = done and "saved settings removed" or "failed - see console",
        Duration = 3,
        Image = 4483362458,
    })
end

M.save = saveConfig
M.load = loadConfig
M.delete = deleteConfig
M.autoloadOn = configAutoloadEnabled
M.setAutoload = setConfigAutoload
M.currentSize = configFileSize
M.info = configInfo
M.updateStatus = updateConfigStatus

return M
end)()

SessionTab:CreateSection("Settings")

cfg.status = SessionTab:CreateParagraph({
    Title = "Saved settings",
    Content = "reading...",
})

SessionTab:CreateButton({
    Name = "Save current settings",
    Callback = function()
        cfg.save(false)
    end,
})

SessionTab:CreateButton({
    Name = "Load saved settings",
    Callback = function()
        cfg.load(false)
    end,
})

SessionTab:CreateToggle({
    Name = "Auto-load settings on launch",
    CurrentValue = cfg.autoloadOn(),
    Flag = "configAutoload",
    Callback = cfg.setAutoload,
})

SessionTab:CreateButton({
    Name = "Delete saved settings",
    Callback = cfg.delete,
})

SessionTab:CreateSection("Session")

local function teardown()
    -- Auto-load users get their live settings flushed on unload, so re-injecting
    -- without pressing Save still keeps the panel the way it was left.
    if cfg.autoloadOn() then
        pcall(function()
            cfg.save(true)
        end)
    end

    stopWalking()
    stopEggCollect()
    stopObby()
    stopPlaytime()
    stopIndex()
    stopRebirth()
    stopSmart()
    stopGroupReward()
    stopTier()
    removeHitbox()

    local keys = {}
    for key in pairs(loopThreads) do
        keys[#keys + 1] = key
    end
    for _, key in ipairs(keys) do
        stopLoop(key)
    end

    for _, key in ipairs(K.LOOP_KEYS) do
        state[key] = false
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.ChickenFarmMain and shared.ChickenFarmMain.destroy == teardown then
        shared.ChickenFarmMain = nil
    end
end

SessionTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.ChickenFarmMain = {
    destroy = teardown,
    state = state,
    smart = smart,
    egg = egg,
    obby = obby,
    playtime = playtime,
    indexRewards = indexRewards,
    rebirth = rebirth,
    groupReward = groupReward,
    tier = tier,
    saveConfig = cfg.save,
    loadConfig = cfg.load,
    configInfo = cfg.info,
    income = sr.income,
    rebirthSmart = sr.state,
}

print("[chicken-farm-main] loaded - tabs: Farm | Eggs | Rewards | Session, tier + group reward + smart rebirth + saved settings ready")

-- Runs for the whole session: it measures income even while the hold is off, so
-- the first decision after enabling smart rebirth is not blind.
sr.start()

cfg.updateStatus()

-- Auto-load runs after every element exists, so the replayed flags land on real
-- controls and their callbacks start the loops they belong to.
if cfg.autoloadOn() then
    if cfg.currentSize() then
        if cfg.load(true) then
            cfg.updateStatus("restored on launch")
        else
            cfg.updateStatus("auto-load failed - see console")
        end
    else
        cfg.updateStatus("auto-load is on, nothing saved yet")
    end
end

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
