-- Cut a Fruit - hub (Rayfield UI)
-- Game: Cut a Fruit (PlaceId 93009544250034, UniverseId 10611276848)
--
-- Everything named below is the game's own naming, read out of its client
-- scripts, so the paths are reference rather than guesses:
--
--   Workspace.Plots.<player>.KniveSlots.<slot>     one model per knife slot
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
-- Crates and the lucky block are both server-owned ProximityPrompts - the game
-- ships no remote for either, so the prompt is the whole interface:
--   Workspace.Plots.<player>.Boxes.BoxStack.<BoxN>.PickupBoxesPrompt
--     hands you a CarriedBoxStack part stack (Box1..Box15, OwnerUserId on the
--     model); BoxStorageConfig.MaxBoxes = 15 is the carry cap
--   Workspace.Plots.<player>.Sell.Rig...SellPrompt
--     sells whatever the carried stack holds
--   Workspace.Plots.<player>.LuckyBlock.Model.PromixityAttachment.LuckyBlockPrompt
--     rolls the block; the prompt is disabled while the spin plays
--   ReplicatedStorage.LuckyBlockRollResult:OnClientEvent(block, kind, name, display)
--     reports what the roll paid out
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

local function resolvePlot()
    local plots = Workspace:FindFirstChild("Plots")

    if not plots then
        return nil
    end

    return plots:FindFirstChild(LocalPlayer.Name)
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
        return "plot not found (Workspace.Plots." .. LocalPlayer.Name .. ")\nwait for the character to spawn"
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
-- Lucky block roll
----------------------------------------------------------------------

local lucky = {
    running = false,
    interval = 1,
    rolls = 0,
    lastReward = "none yet",
    note = "idle",
    thread = nil,
    cooldownUntil = 0,
    rewardConnection = nil,
}

local luckyStatus = nil

local function updateLuckyStatus(note)
    if note then
        lucky.note = note
    end

    if not luckyStatus then
        return
    end

    luckyStatus:Set({
        Title = "Lucky block",
        Content = string.format(
            "state: %s\nrolls: %d\nlast reward: %s\n%s",
            lucky.running and "running" or "stopped",
            lucky.rolls,
            lucky.lastReward,
            lucky.note or "idle"
        ),
    })
end

local function luckyPrompt()
    local plot = resolvePlot()

    if not plot then
        return nil
    end

    local folder = plot:FindFirstChild("LuckyBlock")

    if not folder then
        return nil
    end

    return findPrompt(folder, "LuckyBlockPrompt")
end

local function luckyTick(force)
    if not force and os.clock() < lucky.cooldownUntil then
        updateLuckyStatus("waiting for the spin to finish")
        return
    end

    local prompt = luckyPrompt()

    if not prompt then
        updateLuckyStatus("no lucky block ready on your plot")
        return
    end

    if not firePrompt(prompt) then
        updateLuckyStatus("lucky block prompt refused")
        return
    end

    lucky.rolls = lucky.rolls + 1
    -- Shake + spin + reveal + fly ~4s, and the prompt stays disabled for it.
    lucky.cooldownUntil = os.clock() + 6
    updateLuckyStatus("rolling")
end

local function startLucky()
    if lucky.thread then
        return
    end

    lucky.running = true

    lucky.thread = task.spawn(function()
        while lucky.running do
            local done, err = pcall(luckyTick)

            if not done then
                warn("[cut-a-fruit] lucky roll tick failed: " .. tostring(err))
            end

            task.wait(lucky.interval)
        end

        lucky.thread = nil
    end)
end

local function stopLucky()
    lucky.running = false

    if lucky.thread then
        pcall(task.cancel, lucky.thread)
        lucky.thread = nil
    end

    updateLuckyStatus("stopped")
end

local rollFeed = ReplicatedStorage:FindFirstChild("LuckyBlockRollResult")

if rollFeed and rollFeed:IsA("RemoteEvent") then
    lucky.rewardConnection = rollFeed.OnClientEvent:Connect(function(_, kind, name, displayName)
        lucky.lastReward = tostring(displayName or name or kind or "unknown")
        updateLuckyStatus("got " .. lucky.lastReward)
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
-- Lucky block UI
----------------------------------------------------------------------

CuttingTab:CreateSection("Lucky block")

luckyStatus = CuttingTab:CreateParagraph({
    Title = "Lucky block",
    Content = "idle",
})

CuttingTab:CreateToggle({
    Name = "Auto Roll Lucky Blocks",
    CurrentValue = false,
    Flag = "luckyRoll",
    Callback = function(enabled)
        if enabled then
            startLucky()
        else
            stopLucky()
        end

        Rayfield:Notify({
            Title = "Lucky block",
            Content = enabled and "rolling every lucky block that appears" or "stopped",
            Duration = 2,
            Image = 4483362458,
        })
    end,
})

CuttingTab:CreateButton({
    Name = "Roll lucky block now",
    Callback = function()
        local done, err = pcall(luckyTick, true)

        if not done then
            warn("[cut-a-fruit] lucky roll failed: " .. tostring(err))
        end
    end,
})

----------------------------------------------------------------------
-- Session tab
----------------------------------------------------------------------

local function teardown()
    stopCrates()
    stopLucky()

    if lucky.rewardConnection then
        pcall(function()
            lucky.rewardConnection:Disconnect()
        end)
        lucky.rewardConnection = nil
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
    lucky = lucky,
    startCrates = startCrates,
    stopCrates = stopCrates,
    startLucky = startLucky,
    stopLucky = stopLucky,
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
updateLuckyStatus()

print("[cut-a-fruit] loaded - plot readout, crate farm and lucky roll ready (PlaceId " .. tostring(game.PlaceId) .. ")")
