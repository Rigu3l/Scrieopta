-- Cut a Fruit - hub (Rayfield UI)
-- Game: Cut a Fruit (PlaceId 93009544250034, UniverseId 10611276848)
--
-- Everything named below is the game's own naming, read out of its client
-- scripts, so the paths are reference rather than guesses:
--
--   Workspace.Plots.<plot>.KniveSlots.<slot>       one model per knife slot
--     Knife (MeshPart)                             the blade the sweep tests
--     Hitbox (Part)                                strike hitbox, welded to Knife
--     Upgrade.SurfaceGui.Frame.Lvl / .Cost         slot level and next price
--     attributes on the slot: Cutting (bool), KniveSlotIndex
--     attributes on the knife tool/slot: KnifeName, KowalTier
--   Workspace.Plots.<player>.Sell.Rig...SellPrompt manual sell (ProximityPrompt)
--   Workspace.Plots.<player>.AutoSell            auto-sell station + SurfaceGui
--   Workspace.Plots.<player>.BoxStack            StockpileValue, EarningsGui.Earned
--   LocalPlayer attribute DataFullyLoaded        set once the server data lands
--
-- Plot lookup: plot folders are named "1", "6", ... - never after the player,
-- so Workspace.Plots.<player> never matches. The server stores the player's plot
-- name in the AssignedPlotName attribute and stamps every plot with OwnerUserId
-- (ReplicatedStorage.PlotOwnership), which is what resolvePlot compares.
--
-- Cutting flow (KniveSlotCutting.local):
--   fruit PrimaryPart carries CurrentHP / SpawnId / Tier, slot carries Cutting
--   damage = KnifeData.GetEffectiveDamage(KnifeName, KowalTier) (x2 with the
--   gamepass attribute), CurrentHP is written client-side, and only when the
--   fruit dies does the client fire:
--     ReplicatedStorage.RequestCutFruit:FireServer(spawnId, knifeTool)
--   The cash answer arrives on ReplicatedStorage.CutRewardGranted. The hp number
--   is cosmetic - the server decides the payout from spawnId + knife - so an
--   auto-cut has to go through RequestCutFruit, never through the attribute.
--
-- Other remotes worth knowing (all directly under ReplicatedStorage):
--   RequestUpgradeHand, RequestUpgradeSpawn, RequestRebirth, RequestLevelSkip,
--   RequestRewardSkip, RequestBuyKnife, RequestBuyMerchantItem,
--   RequestKowalUpgrade, ClaimFreeReward, RequestClaimIndexGem,
--   RequestClaimAllIndexGems, RequestUGCClaim, ClaimDailyReward (RemoteFunction)
--   FruitRemotes: RequestPickup, RequestDrop, RequestMerge, RequestInsertFruit
--
-- Crates and the knife roulette are both server-owned ProximityPrompts - the
-- game ships no remote for either, so the prompt is the whole interface:
--   Workspace.Plots.<plot>.Boxes.BoxStack.<BoxN>.PickupBoxesPrompt
--     hands you a CarriedBoxStack part stack (Box1..Box15, OwnerUserId on the
--     model); BoxStorageConfig.MaxBoxes = 15 is the carry cap
--   Workspace.Plots.<plot>.Sell.Rig...SellPrompt
--     sells whatever the carried stack holds
--   Workspace.Plots.<plot>.KinfeRoulette.Lever.Attachment.RollPrompt
--     the knife roulette lever (game spells the folder "KinfeRoulette"); one
--     pull rolls a random knife. KnifeRoulette_LocalScript disables the prompt
--     for the roll and re-enables it after GetRollDuration() + 0.5s (1.8 + 0.5).
--   ReplicatedStorage.KnifeRouletteRemotes.KnifeRollResult:OnClientEvent(lever, name, ...)
--     reports the knife that was rolled
--
-- Usage:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Cut%20a%20Fruit/main.lua"))()

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
local shared = getgenv and getgenv() or _G

if shared.CutAFruit then
    pcall(shared.CutAFruit.destroy)
    shared.CutAFruit = nil
end

local ok, Rayfield = pcall(function()
    return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or type(Rayfield) ~= "table" then
    warn("[cut-a-fruit] library load failed: " .. tostring(Rayfield))
    return
end

----------------------------------------------------------------------
-- Plot / slot reads
----------------------------------------------------------------------

local plotCache = nil

local function plotIsMine(plot)
    local owner = plot:GetAttribute("OwnerUserId")

    if typeof(owner) ~= "number" then
        return false
    end

    return owner == LocalPlayer.UserId
end

-- Plot folders are numbered ("1", "6", ...), so the player's plot is found by
-- ownership, not by name: AssignedPlotName first, then an OwnerUserId sweep.
local function resolvePlot()
    if plotCache and plotCache.Parent and plotIsMine(plotCache) then
        return plotCache
    end

    plotCache = nil

    local plots = Workspace:FindFirstChild("Plots")

    if not plots then
        return nil
    end

    local assigned = LocalPlayer:GetAttribute("AssignedPlotName")

    if typeof(assigned) == "string" then
        local plot = plots:FindFirstChild(assigned)

        if plot and plotIsMine(plot) then
            plotCache = plot
            return plot
        end
    end

    for _, plot in ipairs(plots:GetChildren()) do
        if plotIsMine(plot) then
            plotCache = plot
            return plot
        end
    end

    -- Servers that still name the plot after the player.
    plotCache = plots:FindFirstChild(LocalPlayer.Name)

    return plotCache
end

local function resolveSlots()
    local plot = resolvePlot()
    local slots = plot and plot:FindFirstChild("KniveSlots")

    if not slots then
        return {}, nil
    end

    local list = {}

    for _, slot in ipairs(slots:GetChildren()) do
        if slot:IsA("Model") then
            list[#list + 1] = slot
        end
    end

    table.sort(list, function(a, b)
        return (tonumber(a.Name) or 0) < (tonumber(b.Name) or 0)
    end)

    return list, slots
end

-- Level and next price both live in the slot's upgrade SurfaceGui, so the text
-- the player already sees is the value - no config duplication.
local function readSlot(slot)
    local info = {
        name = slot.Name,
        cutting = slot:GetAttribute("Cutting") == true,
        knife = nil,
        tier = nil,
        level = nil,
        cost = nil,
    }

    local knife = slot:FindFirstChild("Knife")

    if knife then
        info.knife = knife:GetAttribute("KnifeName")
        info.tier = knife:GetAttribute("KowalTier")
    end

    local upgrade = slot:FindFirstChild("Upgrade")
    local gui = upgrade and upgrade:FindFirstChild("UpgradeGui")
    local frame = gui and gui:FindFirstChild("Frame")

    if frame then
        local lvl = frame:FindFirstChild("Lvl")
        local cost = frame:FindFirstChild("Cost")

        info.level = lvl and lvl.Text or nil
        info.cost = cost and cost.Text or nil
    end

    return info
end

local function plotSummary()
    local plot = resolvePlot()

    if not plot then
        return "plot not found\nno Workspace.Plots entry has OwnerUserId "
            .. LocalPlayer.UserId
            .. "\nwait for the character to spawn"
    end

    local slots = resolveSlots()

    if #slots == 0 then
        return "plot: " .. plot:GetFullName() .. "\nno knife slots yet"
    end

    local lines = {
        "plot: " .. plot:GetFullName(),
        "slots: " .. #slots,
    }

    for index, slot in ipairs(slots) do
        if index > 6 then
            lines[#lines + 1] = "+" .. (#slots - 6) .. " more"
            break
        end

        local info = readSlot(slot)
        lines[#lines + 1] = string.format(
            "#%s %s lvl %s -> %s%s",
            info.name,
            info.knife or "no knife",
            info.level or "?",
            info.cost or "?",
            info.cutting and "  [cutting]" or ""
        )
    end

    local dataLoaded = LocalPlayer:GetAttribute("DataFullyLoaded")

    lines[#lines + 1] = "data loaded: " .. tostring(dataLoaded)

    return table.concat(lines, "\n")
end

----------------------------------------------------------------------
-- Window
----------------------------------------------------------------------

----------------------------------------------------------------------
-- Prompt plumbing
----------------------------------------------------------------------

-- fireproximityprompt is what executors expose; the fallback drives the
-- prompt's own hold input, which is the same interaction a player performs.
local function firePrompt(prompt)
    if typeof(prompt) ~= "Instance" or not prompt:IsA("ProximityPrompt") then
        return false
    end

    if typeof(fireproximityprompt) == "function" then
        local fired = pcall(fireproximityprompt, prompt)

        if fired then
            return true
        end
    end

    return (pcall(function()
        prompt:InputHoldBegin()

        if (prompt.HoldDuration or 0) > 0 then
            task.wait(prompt.HoldDuration)
        end

        prompt:InputHoldEnd()
    end))
end

local function findPrompt(root, promptName)
    if not root then
        return nil
    end

    for _, item in ipairs(root:GetDescendants()) do
        if item:IsA("ProximityPrompt") and item.Name == promptName and item.Enabled then
            return item
        end
    end

    return nil
end

----------------------------------------------------------------------
-- Crates
----------------------------------------------------------------------

local CRATE_MAX = 15

local crate = {
    running = false,
    interval = 1,
    pickups = 0,
    sells = 0,
    soldBoxes = 0,
    note = "idle",
    thread = nil,
}

local crateStatus = nil

local function carriedStack()
    for _, item in ipairs(Workspace:GetChildren()) do
        if item.Name == "CarriedBoxStack" and item:GetAttribute("OwnerUserId") == LocalPlayer.UserId then
            return item
        end
    end

    return nil
end

-- Same test the game's own animations use: a box only counts while a child part
-- is actually visible.
local function carriedCount()
    local stack = carriedStack()

    if not stack then
        return 0
    end

    local count = 0

    for _, part in ipairs(stack:GetChildren()) do
        if part:IsA("BasePart") and part.Transparency < 1 then
            count = count + 1
        end
    end

    return count
end

local function updateCrateStatus(note)
    if note then
        crate.note = note
    end

    if not crateStatus then
        return
    end

    crateStatus:Set({
        Title = "Crates",
        Content = string.format(
            "state: %s\ncarried: %d / %d\npickups: %d  sells: %d  boxes sold: %d\n%s",
            crate.running and "running" or "stopped",
            carriedCount(),
            CRATE_MAX,
            crate.pickups,
            crate.sells,
            crate.soldBoxes,
            crate.note or "idle"
        ),
    })
end

local function sellCrates()
    local plot = resolvePlot()
    local sell = findPrompt(plot and plot:FindFirstChild("Sell"), "SellPrompt")

    if not sell then
        updateCrateStatus("sell prompt not found")
        return false
    end

    local boxes = carriedCount()

    if not firePrompt(sell) then
        updateCrateStatus("sell prompt refused")
        return false
    end

    crate.sells = crate.sells + 1
    crate.soldBoxes = crate.soldBoxes + boxes
    updateCrateStatus(string.format("sold %d boxes", boxes))

    return true
end

-- Fill the stack first, then sell: pickup prompts disappear once the carry cap
-- is reached, so "no prompt" with boxes in hand means it is time to sell.
local function crateTick()
    local carried = carriedCount()

    if carried >= CRATE_MAX then
        sellCrates()
        return
    end

    local plot = resolvePlot()
    local pickup = findPrompt(plot and plot:FindFirstChild("Boxes"), "PickupBoxesPrompt")

    if pickup then
        if firePrompt(pickup) then
            crate.pickups = crate.pickups + 1
            updateCrateStatus(string.format("picked up (carrying %d)", carried + 1))
        else
            updateCrateStatus("pickup prompt refused")
        end

        return
    end

    if carried > 0 then
        sellCrates()
        return
    end

    updateCrateStatus("no crates on your plot")
end

local function startCrates()
    if crate.thread then
        return
    end

    crate.running = true

    crate.thread = task.spawn(function()
        while crate.running do
            local done, err = pcall(crateTick)

            if not done then
                warn("[cut-a-fruit] crate tick failed: " .. tostring(err))
            end

            task.wait(crate.interval)
        end

        crate.thread = nil
    end)
end

local function stopCrates()
    crate.running = false

    if crate.thread then
        pcall(task.cancel, crate.thread)
        crate.thread = nil
    end

    updateCrateStatus("stopped")
end

----------------------------------------------------------------------
-- Knife roll (roulette lever)
----------------------------------------------------------------------

local roll = {
    running = false,
    interval = 1,
    rolls = 0,
    lastKnife = "none yet",
    note = "idle",
    thread = nil,
    cooldownUntil = 0,
    rewardConnection = nil,
}

local rollStatus = nil

local function updateRollStatus(note)
    if note then
        roll.note = note
    end

    if not rollStatus then
        return
    end

    rollStatus:Set({
        Title = "Knife roll",
        Content = string.format(
            "state: %s\nrolls: %d\nlast knife: %s\n%s",
            roll.running and "running" or "stopped",
            roll.rolls,
            roll.lastKnife,
            roll.note or "idle"
        ),
    })
end

local function rollPrompt()
    local plot = resolvePlot()

    if not plot then
        return nil
    end

    local roulette = plot:FindFirstChild("KinfeRoulette")

    if not roulette then
        return nil
    end

    return findPrompt(roulette, "RollPrompt")
end

local function rollTick(force)
    if not force and os.clock() < roll.cooldownUntil then
        updateRollStatus("waiting for the lever to reset")
        return
    end

    local prompt = rollPrompt()

    if not prompt then
        updateRollStatus("no knife roulette lever on your plot")
        return
    end

    if not firePrompt(prompt) then
        updateRollStatus("roll prompt refused")
        return
    end

    roll.rolls = roll.rolls + 1
    -- The game disables RollPrompt for GetRollDuration() (1.8s) + 0.5s.
    roll.cooldownUntil = os.clock() + 2.6
    updateRollStatus("rolling")
end

local function startRoll()
    if roll.thread then
        return
    end

    roll.running = true

    roll.thread = task.spawn(function()
        while roll.running do
            local done, err = pcall(rollTick)

            if not done then
                warn("[cut-a-fruit] knife roll tick failed: " .. tostring(err))
            end

            task.wait(roll.interval)
        end

        roll.thread = nil
    end)
end

local function stopRoll()
    roll.running = false

    if roll.thread then
        pcall(task.cancel, roll.thread)
        roll.thread = nil
    end

    updateRollStatus("stopped")
end

-- KnifeRollResult.OnClientEvent(lever, knifeName, ...) - the second argument is
-- the knife the roulette landed on.
local rollFeed = ReplicatedStorage:FindFirstChild("KnifeRouletteRemotes")

rollFeed = rollFeed and rollFeed:FindFirstChild("KnifeRollResult")

if rollFeed and rollFeed:IsA("RemoteEvent") then
    roll.rewardConnection = rollFeed.OnClientEvent:Connect(function(_, knifeName)
        if typeof(knifeName) ~= "string" then
            return
        end

        roll.lastKnife = knifeName
        updateRollStatus("rolled " .. knifeName)
    end)
end

local Window = Rayfield:CreateWindow({
    Name = "Scrieopta | Cut a Fruit",
    LoadingTitle = "Cut a Fruit",
    LoadingSubtitle = "by Scrieopta",
    ConfigurationSaving = {
        Enabled = false,
        FolderName = "Scrieopta",
        FileName = "CutAFruit",
    },
    KeySystem = false,
})

local CuttingTab = Window:CreateTab("Cutting", 4483362458)
local SessionTab = Window:CreateTab("Session", 4483362458)

----------------------------------------------------------------------
-- Cutting tab
----------------------------------------------------------------------

CuttingTab:CreateSection("Plot")

local plotStatus = CuttingTab:CreateParagraph({
    Title = "State",
    Content = "reading...",
})

local function refreshStatus()
    plotStatus:Set({
        Title = "State",
        Content = plotSummary(),
    })
end

CuttingTab:CreateButton({
    Name = "Refresh",
    Callback = function()
        refreshStatus()
    end,
})

CuttingTab:CreateSection("Notes")

CuttingTab:CreateParagraph({
    Title = "How cutting pays",
    Content = "The fruit's CurrentHP is written by the client and is cosmetic. "
        .. "Cash is granted by the server when RequestCutFruit(spawnId, knife) "
        .. "is fired, so any automation has to travel through that remote.",
})

----------------------------------------------------------------------
-- Crates UI
----------------------------------------------------------------------

CuttingTab:CreateSection("Crates")

crateStatus = CuttingTab:CreateParagraph({
    Title = "Crates",
    Content = "idle",
})

CuttingTab:CreateToggle({
    Name = "Auto Collect & Sell Crates",
    CurrentValue = false,
    Flag = "crateFarm",
    Callback = function(enabled)
        if enabled then
            startCrates()
        else
            stopCrates()
        end

        Rayfield:Notify({
            Title = "Crates",
            Content = enabled and "collecting crates and selling the stack" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

CuttingTab:CreateSlider({
    Name = "Crate loop interval",
    Range = { 0.4, 3 },
    Increment = 0.2,
    Suffix = "s",
    CurrentValue = crate.interval,
    Flag = "crateInterval",
    Callback = function(value)
        crate.interval = value
        updateCrateStatus()
    end,
})

----------------------------------------------------------------------
-- Knife roll UI
----------------------------------------------------------------------

CuttingTab:CreateSection("Knife roll")

rollStatus = CuttingTab:CreateParagraph({
    Title = "Knife roll",
    Content = "idle",
})

CuttingTab:CreateToggle({
    Name = "Auto Roll Knives",
    CurrentValue = false,
    Flag = "knifeRoll",
    Callback = function(enabled)
        if enabled then
            startRoll()
        else
            stopRoll()
        end

        Rayfield:Notify({
            Title = "Knife roll",
            Content = enabled and "pulling the roulette lever" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

CuttingTab:CreateButton({
    Name = "Pull lever now",
    Callback = function()
        local done, err = pcall(rollTick, true)

        if not done then
            warn("[cut-a-fruit] knife roll failed: " .. tostring(err))
        end
    end,
})

----------------------------------------------------------------------
-- Session tab
----------------------------------------------------------------------

local function teardown()
    stopCrates()
    stopRoll()

    if roll.rewardConnection then
        pcall(function()
            roll.rewardConnection:Disconnect()
        end)
        roll.rewardConnection = nil
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.CutAFruit and shared.CutAFruit.destroy == teardown then
        shared.CutAFruit = nil
    end
end

SessionTab:CreateSection("Game")

SessionTab:CreateParagraph({
    Title = "Identifiers",
    Content = "PlaceId 93009544250034\nUniverseId 10611276848\n"
        .. "cutting remote: ReplicatedStorage.RequestCutFruit\n"
        .. "reward feed: ReplicatedStorage.CutRewardGranted",
})

SessionTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.CutAFruit = {
    destroy = teardown,
    resolvePlot = resolvePlot,
    resolveSlots = resolveSlots,
    readSlot = readSlot,
    refreshStatus = refreshStatus,
    crate = crate,
    roll = roll,
    startCrates = startCrates,
    stopCrates = stopCrates,
    startRoll = startRoll,
    stopRoll = stopRoll,
    firePrompt = firePrompt,
}

refreshStatus()

-- The plot is built after the character loads, so repaint once it exists.
task.spawn(function()
    for _ = 1, 30 do
        task.wait(1)
        refreshStatus()

        if resolvePlot() then
            break
        end
    end
end)

updateCrateStatus()
updateRollStatus()

print("[cut-a-fruit] loaded - plot readout, crate farm and knife roll ready (PlaceId " .. tostring(game.PlaceId) .. ")")
