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
-- Lag / client-side cleanup (Performance tab):
--   Everything there is local to this client - other plots are hidden with
--   LocalTransparencyModifier and frozen (no collision, no physics), their
--   effects are disabled, decor models are dropped, other plots' fruit and cut
--   pieces (CollectionService tags "Fruit" / "CutPiece" / "ConvoyerMovable")
--   are pruned, and shadows/quality are render settings. A sweep runs every
--   few seconds because the game keeps spawning parts and re-enabling what was
--   turned off. Nothing is fired at the server, so your own plot keeps cutting,
--   picking up and selling normally.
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

-- Same search, ignoring Enabled: the game's SellPrompt script flips the prompt
-- on and off around a sale, and a prompt that is off for a moment is still the
-- one to use. The hub enables it locally for the single trigger.
local function findPromptAny(root, promptName)
    if not root then
        return nil
    end

    for _, item in ipairs(root:GetDescendants()) do
        if item:IsA("ProximityPrompt") and item.Name == promptName then
            return item
        end
    end

    return nil
end

----------------------------------------------------------------------
-- Crates
----------------------------------------------------------------------

local CRATE_MAX = 15
local SELL_SETTLE = 6     -- seconds to wait for the server to clear the stack
                          -- (the game's own sell animation takes ~3s for 15 boxes)
local SELL_ROUNDS = 3     -- extra sell triggers allowed when a stack survives
local CLEAR_RETRY = 8     -- seconds between attempts to clear a leftover stack
local EMPTY_DROP = 6      -- seconds an empty stack is given before it is dropped

local crate = {
    running = false,
    interval = 1,
    pickups = 0,
    sells = 0,
    soldBoxes = 0,
    note = "idle",
    thread = nil,
    clearAt = 0,
    emptySince = nil,
    stuckCleared = 0,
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

-- Exactly the rule the game's own sell animation uses: a carried box is a child
-- named Box<number> that is still visible. Anything else in the stack cannot be
-- sold, so counting it would leave the hub stuck on a box that is not there.
local function carriedParts()
    local stack = carriedStack()
    local parts = {}

    if not stack then
        return parts
    end

    for _, part in ipairs(stack:GetChildren()) do
        if part:IsA("BasePart") and part.Transparency < 1 and part.Name:match("^Box%d+$") then
            parts[#parts + 1] = part
        end
    end

    return parts
end

local function carriedCount()
    return #carriedParts()
end

-- Every Box part in the stack, visible or not. This separates "the game is
-- still animating a sale" (parts are there but hidden for a moment) from "the
-- stack is really empty and the server never destroyed it".
local function stackBoxParts()
    local stack = carriedStack()
    local parts = {}

    if not stack then
        return parts
    end

    for _, part in ipairs(stack:GetChildren()) do
        if part:IsA("BasePart") and part.Name:match("^Box%d+$") then
            parts[#parts + 1] = part
        end
    end

    return parts
end

local function updateCrateStatus(note)
    if note then
        crate.note = note
    end

    if not crateStatus then
        return
    end

    local leftover = carriedStack() ~= nil and carriedCount() == 0
    local hint = leftover and "\nempty carried stack still on you - clearing it" or ""

    crateStatus:Set({
        Title = "Crates",
        Content = string.format(
            "state: %s\ncarried: %d / %d\npickups: %d  sells: %d  boxes sold: %d\n"
                .. "stuck stacks cleared: %d\n%s%s",
            crate.running and "running" or "stopped",
            carriedCount(),
            CRATE_MAX,
            crate.pickups,
            crate.sells,
            crate.soldBoxes,
            crate.stuckCleared,
            crate.note or "idle",
            hint
        ),
    })
end

local function findSellPrompt()
    local plot = resolvePlot()
    local sell = plot and plot:FindFirstChild("Sell")

    return findPrompt(sell, "SellPrompt") or findPromptAny(sell, "SellPrompt")
end

local function triggerSell(sell)
    if not sell then
        return false
    end

    -- SellPrompt.Enabled is driven by the game (a carried stack exists and the
    -- plot is ours). If it is momentarily off, turn it on for this one trigger.
    local wasEnabled = sell.Enabled

    if not wasEnabled then
        pcall(function()
            sell.Enabled = true
        end)
    end

    local fired = firePrompt(sell)

    if not wasEnabled then
        task.delay(0.3, function()
            pcall(function()
                if sell.Parent then
                    sell.Enabled = false
                end
            end)
        end)
    end

    if not fired then
        return false
    end

    crate.sells = crate.sells + 1

    return true
end

local function waitForCarryClear()
    local waited = 0

    while carriedStack() and waited < SELL_SETTLE do
        task.wait(0.2)
        waited = waited + 0.2
    end

    return carriedStack() == nil
end

-- The bug this fixes: one trigger sells the boxes, but the server can leave the
-- carried stack alive. The game then still reports a box in hand that is not
-- visible, and only walking to the seller and selling again clears it. Keep
-- pulling the prompt until the stack is really gone instead of leaving it.
local function clearCarry()
    if waitForCarryClear() then
        return true
    end

    for _ = 1, SELL_ROUNDS do
        if not carriedStack() then
            return true
        end

        -- No box is left in the stack, so there is nothing more to sell: firing
        -- the prompt again only replays the game's sell animation on nothing.
        if carriedCount() == 0 then
            return false
        end

        if not triggerSell(findSellPrompt()) then
            return false
        end

        if waitForCarryClear() then
            return true
        end
    end

    return false
end

-- Last resort for the leftover stack: the server emptied it but never
-- destroyed the model, so the game still thinks a box is in hand and pickups
-- stay off. With no box parts left there is nothing to sell, so the empty model
-- is dropped on this client and the carry resets - exactly what walking back to
-- the seller and selling by hand did.
local function dropStuckStack()
    local stack = carriedStack()

    if not stack or #stackBoxParts() > 0 then
        return false
    end

    stack:Destroy()
    crate.stuckCleared = crate.stuckCleared + 1
    updateCrateStatus("dropped the empty carried stack - carry is 0 again")

    return true
end

local function sellCrates()
    local sell = findSellPrompt()

    if not sell then
        updateCrateStatus("sell prompt not found - carrying no boxes")
        return false
    end

    local boxes = carriedCount()

    if not triggerSell(sell) then
        updateCrateStatus("sell prompt refused")
        return false
    end

    crate.soldBoxes = crate.soldBoxes + boxes

    if not clearCarry() then
        updateCrateStatus(string.format("sold %d boxes, but the carried stack will not clear - sell manually once", boxes))
        return false
    end

    updateCrateStatus(string.format("sold %d boxes, carry cleared", boxes))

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

    -- Nothing visible in hand but the stack still exists: the leftover the sell
    -- should have destroyed.
    if carriedStack() then
        local now = os.clock()

        if #stackBoxParts() == 0 then
            crate.emptySince = crate.emptySince or now

            if now - crate.emptySince >= EMPTY_DROP then
                local dropped = dropStuckStack()

                if not dropped and now >= crate.clearAt then
                    crate.clearAt = now + CLEAR_RETRY
                    sellCrates()
                end
            elseif now >= crate.clearAt then
                crate.clearAt = now + CLEAR_RETRY
                sellCrates()

                if carriedStack() and #stackBoxParts() == 0 then
                    updateCrateStatus("empty carried stack - dropping it in a moment")
                end
            else
                updateCrateStatus("empty carried stack - clearing it shortly")
            end

            return
        end

        crate.emptySince = nil

        if now >= crate.clearAt then
            crate.clearAt = now + CLEAR_RETRY
            sellCrates()
        else
            updateCrateStatus("leftover carried boxes - selling them")
        end

        return
    end

    crate.emptySince = nil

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

----------------------------------------------------------------------
-- Performance (client-side only)
----------------------------------------------------------------------

-- Other plots are hidden, not deleted: parts get LocalTransparencyModifier, so
-- the server-side plot keeps running while this client stops drawing it. Every
-- switch remembers what it changed and puts it back when turned off.
local Lighting = game:GetService("Lighting")
local CollectionService = game:GetService("CollectionService")

local perf = {
    hidePlots = false,
    hidePlayers = false,
    stripEffects = false,
    lowGraphics = false,
    pruneProducts = false,
    plotsHidden = 0,
    effectsStripped = 0,
    decorRemoved = 0,
    productsRemoved = 0,
    sweeps = 0,
}

local perfStatus = nil

local originalEnabled = setmetatable({}, { __mode = "k" })
local originalPhysics = setmetatable({}, { __mode = "k" })
local originalShadows = nil
local originalEnvironment = nil
local watchedPlots = {}
local playerConnections = {}
local playerAddedConnection = nil
local plotsFolderConnection = nil

local function toggleEffect(item, hidden)
    if hidden then
        if originalEnabled[item] == nil then
            originalEnabled[item] = item.Enabled
        end

        item.Enabled = false
    elseif originalEnabled[item] ~= nil then
        item.Enabled = originalEnabled[item]
        originalEnabled[item] = nil
    end
end

local function applyVisibility(item, hidden)
    if item:IsA("BasePart") then
        item.LocalTransparencyModifier = hidden and 1 or 0

        if hidden then
            item.CastShadow = false

            if originalPhysics[item] == nil then
                originalPhysics[item] = {
                    anchored = item.Anchored,
                    collide = item.CanCollide,
                    query = item.CanQuery,
                    touch = item.CanTouch,
                }
            end

            -- A hidden plot should not cost physics, collision or touch events
            -- every frame; freezing its parts is where most of the gain is.
            pcall(function()
                item.CanCollide = false
                item.CanQuery = false
                item.CanTouch = false
                item.Anchored = true
            end)
        elseif originalPhysics[item] ~= nil then
            local saved = originalPhysics[item]
            originalPhysics[item] = nil

            pcall(function()
                item.Anchored = saved.anchored
                item.CanCollide = saved.collide
                item.CanQuery = saved.query
                item.CanTouch = saved.touch
            end)
        end
    elseif item:IsA("BillboardGui") or item:IsA("SurfaceGui") or item:IsA("ScreenGui") then
        toggleEffect(item, hidden)
    elseif item:IsA("ParticleEmitter") or item:IsA("Beam") or item:IsA("Trail")
        or item:IsA("Smoke") or item:IsA("Fire") or item:IsA("Sparkles")
        or item:IsA("Light") then
        toggleEffect(item, hidden)
    end
end

local function updatePerfStatus()
    if not perfStatus then
        return
    end

    perfStatus:Set({
        Title = "Performance",
        Content = string.format(
            "other plots hidden/frozen: %s (%d plots)\nother players hidden: %s\n"
                .. "effects stripped: %s (%d)\nlow graphics: %s\ndecor removed: %d\n"
                .. "fruit and pieces pruned: %s (%d)\nsweeps run: %d",
            perf.hidePlots and "yes" or "no",
            perf.plotsHidden,
            perf.hidePlayers and "yes" or "no",
            perf.stripEffects and "yes" or "no",
            perf.effectsStripped,
            perf.lowGraphics and "yes" or "no",
            perf.decorRemoved,
            perf.pruneProducts and "yes" or "no",
            perf.productsRemoved,
            perf.sweeps
        ),
    })
end

local function watchPlot(plot)
    if not plot or watchedPlots[plot] then
        return
    end

    watchedPlots[plot] = plot.DescendantAdded:Connect(function(item)
        if perf.hidePlots and plot ~= resolvePlot() then
            applyVisibility(item, true)
        end
    end)
end

local function setOtherPlotsHidden(hidden)
    perf.hidePlots = hidden

    local plots = Workspace:FindFirstChild("Plots")
    local mine = resolvePlot()

    if not plots then
        perf.plotsHidden = 0
        updatePerfStatus()
        return 0
    end

    -- A plot handed to a player who joins later shows up as a new child.
    if hidden and not plotsFolderConnection then
        plotsFolderConnection = plots.ChildAdded:Connect(function(plot)
            if not perf.hidePlots or plot == resolvePlot() then
                return
            end

            for _, item in ipairs(plot:GetDescendants()) do
                applyVisibility(item, true)
            end

            watchPlot(plot)
            perf.plotsHidden = perf.plotsHidden + 1
            updatePerfStatus()
        end)
    end

    if not mine then
        perf.plotsHidden = 0
        updatePerfStatus()
        return 0
    end

    local touched = 0

    for _, plot in ipairs(plots:GetChildren()) do
        if plot ~= mine then
            for _, item in ipairs(plot:GetDescendants()) do
                applyVisibility(item, hidden)
            end

            watchPlot(plot)
            touched = touched + 1
        end
    end

    perf.plotsHidden = touched
    updatePerfStatus()

    return touched
end

local function setCharacterHidden(character, hidden)
    if not character then
        return
    end

    for _, item in ipairs(character:GetDescendants()) do
        applyVisibility(item, hidden)
    end
end

local function trackPlayer(player)
    if player == LocalPlayer or playerConnections[player] then
        return
    end

    setCharacterHidden(player.Character, perf.hidePlayers)

    playerConnections[player] = player.CharacterAdded:Connect(function(character)
        task.wait(0.1)
        setCharacterHidden(character, perf.hidePlayers)
    end)
end

local function setOtherPlayersHidden(hidden)
    perf.hidePlayers = hidden

    for _, player in ipairs(Players:GetPlayers()) do
        if player ~= LocalPlayer then
            trackPlayer(player)
            setCharacterHidden(player.Character, hidden)
        end
    end

    updatePerfStatus()
end

local function setEffectsStripped(hidden)
    perf.stripEffects = hidden

    local count = 0

    for _, item in ipairs(Workspace:GetDescendants()) do
        if item:IsA("ParticleEmitter") or item:IsA("Beam") or item:IsA("Trail")
            or item:IsA("Smoke") or item:IsA("Fire") or item:IsA("Sparkles")
            or item:IsA("Light") then
            toggleEffect(item, hidden)
            count = count + 1
        end
    end

    perf.effectsStripped = count
    updatePerfStatus()

    return count
end

-- One-way (the models are client copies, the server still has them): the map's
-- trees, flower patches and the game's leftover DebugDraw wireframes.
local DECOR_PATTERN = "^S%d+%s*SMALL_"

local function removeDecor()
    local removed = 0

    for _, item in ipairs(Workspace:GetChildren()) do
        local isDecor = (item:IsA("Model") or item:IsA("BasePart"))
            and item.Name:match(DECOR_PATTERN) ~= nil

        if isDecor or item.Name == "DebugDraw" then
            item:Destroy()
            removed = removed + 1
        end
    end

    perf.decorRemoved = perf.decorRemoved + removed
    updatePerfStatus()

    return removed
end

local function setLowGraphics(enabled)
    perf.lowGraphics = enabled

    local ok, Rendering = pcall(function()
        return settings().Rendering
    end)

    if ok and Rendering then
        pcall(function()
            Rendering.QualityLevel = enabled and Enum.QualityLevel.Level01
                or Enum.QualityLevel.Automatic
        end)
    end

    if enabled then
        if originalShadows == nil then
            originalShadows = Lighting.GlobalShadows
        end

        if originalEnvironment == nil then
            originalEnvironment = {
                diffuse = Lighting.EnvironmentDiffuseScale,
                specular = Lighting.EnvironmentSpecularScale,
            }
        end

        Lighting.GlobalShadows = false

        pcall(function()
            Lighting.EnvironmentDiffuseScale = 0
            Lighting.EnvironmentSpecularScale = 0
        end)

        for _, item in ipairs(Workspace:GetDescendants()) do
            if item:IsA("BasePart") then
                item.CastShadow = false
            end
        end
    else
        if originalShadows ~= nil then
            Lighting.GlobalShadows = originalShadows
        end

        if originalEnvironment then
            pcall(function()
                Lighting.EnvironmentDiffuseScale = originalEnvironment.diffuse
                Lighting.EnvironmentSpecularScale = originalEnvironment.specular
            end)
        end
    end

    updatePerfStatus()
end

-- The game keeps every plot's fruit, sliced pieces and conveyor items as real
-- parts, and they pile up the longer you stay. Ones outside your own plot are
-- only noise on this client, so they are dropped locally (the game's own
-- CollectionService tags name them exactly).
local PRODUCT_TAGS = { "Fruit", "CutPiece", "ConvoyerMovable" }

local function insidePlot(item, plot)
    local node = item.Parent

    while node and node ~= Workspace do
        if node == plot then
            return true
        end

        node = node.Parent
    end

    return false
end

local function pruneProducts()
    local mine = resolvePlot()

    if not mine then
        return 0
    end

    local removed = 0

    for _, tag in ipairs(PRODUCT_TAGS) do
        for _, item in ipairs(CollectionService:GetTagged(tag)) do
            if item.Parent and not insidePlot(item, mine) then
                item:Destroy()
                removed = removed + 1
            end
        end
    end

    perf.productsRemoved = perf.productsRemoved + removed
    updatePerfStatus()

    return removed
end

-- Re-applying the cheap render settings: the game resets lighting and new
-- streamed content arrives with shadows on, so a one-time pass does not hold.
local function refreshGraphics()
    pcall(function()
        Lighting.GlobalShadows = false
        Lighting.EnvironmentDiffuseScale = 0
        Lighting.EnvironmentSpecularScale = 0
    end)

    pcall(function()
        settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
    end)
end

local SWEEP_INTERVAL = 4
local sweepThread = nil
local sweepEnabled = false

local function sweep()
    perf.sweeps = perf.sweeps + 1

    if perf.pruneProducts then
        pcall(pruneProducts)
    end

    if perf.lowGraphics then
        pcall(refreshGraphics)
    end

    updatePerfStatus()
end

local function startSweeper()
    if sweepThread then
        return
    end

    sweepEnabled = true

    sweepThread = task.spawn(function()
        while sweepEnabled do
            task.wait(SWEEP_INTERVAL)

            local done, err = pcall(sweep)

            if not done then
                warn("[cut-a-fruit] lag sweep failed: " .. tostring(err))
            end
        end

        sweepThread = nil
    end)
end

local function stopSweeper()
    sweepEnabled = false

    if sweepThread then
        pcall(task.cancel, sweepThread)
        sweepThread = nil
    end
end

local function restorePerformance()
    pcall(stopSweeper)
    pcall(setOtherPlotsHidden, false)
    pcall(setOtherPlayersHidden, false)
    pcall(setEffectsStripped, false)
    pcall(setLowGraphics, false)

    for plot, connection in pairs(watchedPlots) do
        pcall(function()
            connection:Disconnect()
        end)
        watchedPlots[plot] = nil
    end

    for player, connection in pairs(playerConnections) do
        pcall(function()
            connection:Disconnect()
        end)
        playerConnections[player] = nil
    end

    if playerAddedConnection then
        pcall(function()
            playerAddedConnection:Disconnect()
        end)
        playerAddedConnection = nil
    end

    if plotsFolderConnection then
        pcall(function()
            plotsFolderConnection:Disconnect()
        end)
        plotsFolderConnection = nil
    end
end

playerAddedConnection = Players.PlayerAdded:Connect(function(player)
    trackPlayer(player)
end)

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

local PerformanceTab = Window:CreateTab("Performance", 4483362458)

----------------------------------------------------------------------
-- Performance tab
----------------------------------------------------------------------

PerformanceTab:CreateSection("Local cleanup")

perfStatus = PerformanceTab:CreateParagraph({
    Title = "Performance",
    Content = "reading...",
})

PerformanceTab:CreateParagraph({
    Title = "Nothing here touches the server",
    Content = "Other plots are hidden and frozen on this client (no drawing, no collision, "
        .. "no physics), their effects, fruit and cut pieces are dropped locally, and "
        .. "shadows/quality are render settings. A sweep runs every few seconds because "
        .. "the game keeps spawning parts. Your own plot still cuts, sells and rolls normally.",
})

PerformanceTab:CreateToggle({
    Name = "Hide other players' plots",
    CurrentValue = true,
    Flag = "perfOtherPlots",
    Callback = function(enabled)
        setOtherPlotsHidden(enabled)
    end,
})

PerformanceTab:CreateToggle({
    Name = "Hide other players",
    CurrentValue = false,
    Flag = "perfOtherPlayers",
    Callback = function(enabled)
        setOtherPlayersHidden(enabled)
    end,
})

PerformanceTab:CreateToggle({
    Name = "Strip particles, beams and lights",
    CurrentValue = true,
    Flag = "perfEffects",
    Callback = function(enabled)
        setEffectsStripped(enabled)
    end,
})

PerformanceTab:CreateToggle({
    Name = "Low graphics (shadows off, quality 1)",
    CurrentValue = true,
    Flag = "perfGraphics",
    Callback = function(enabled)
        setLowGraphics(enabled)
    end,
})

PerformanceTab:CreateToggle({
    Name = "Drop other plots' fruit and cut pieces",
    CurrentValue = true,
    Flag = "perfProducts",
    Callback = function(enabled)
        perf.pruneProducts = enabled

        if enabled then
            local removed = pruneProducts()

            Rayfield:Notify({
                Title = "Performance",
                Content = string.format("dropped %d parts that belong to other plots", removed),
                Duration = 3,
                Image = 4483362458,
            })
        end

        updatePerfStatus()
    end,
})

PerformanceTab:CreateButton({
    Name = "Remove decor and debug lines (one way)",
    Callback = function()
        local removed = removeDecor()

        Rayfield:Notify({
            Title = "Performance",
            Content = string.format("removed %d decoration models for this session", removed),
            Duration = 3,
            Image = 4483362458,
        })
    end,
})

PerformanceTab:CreateButton({
    Name = "Apply all lag reduction",
    Callback = function()
        setOtherPlotsHidden(true)
        setOtherPlayersHidden(true)
        setEffectsStripped(true)
        removeDecor()
        setLowGraphics(true)
        perf.pruneProducts = true
        pruneProducts()

        Rayfield:Notify({
            Title = "Performance",
            Content = "other plots hidden and frozen, players hidden, effects stripped, "
                .. "fruit pruned, low graphics on",
            Duration = 3,
            Image = 4483362458,
        })
    end,
})

-- The big wins are on by default; each switch can be turned back off.
setOtherPlayersHidden(false)
setOtherPlotsHidden(true)
setEffectsStripped(true)
setLowGraphics(true)

perf.pruneProducts = true
startSweeper()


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
    pcall(restorePerformance)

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
    perf = perf,
    setOtherPlotsHidden = setOtherPlotsHidden,
    setOtherPlayersHidden = setOtherPlayersHidden,
    setEffectsStripped = setEffectsStripped,
    setLowGraphics = setLowGraphics,
    removeDecor = removeDecor,
    pruneProducts = pruneProducts,
    sweep = sweep,
}

refreshStatus()

-- The plot is built after the character loads, so repaint once it exists.
task.spawn(function()
    for _ = 1, 30 do
        task.wait(1)
        refreshStatus()

        if resolvePlot() then
            -- The plot only exists once the character stands on it, so hide the
            -- others the first time ownership resolves.
            if perf.hidePlots then
                setOtherPlotsHidden(true)
            end

            if perf.pruneProducts then
                pruneProducts()
            end

            break
        end
    end
end)

updateCrateStatus()
updateRollStatus()

print("[cut-a-fruit] loaded - plot readout, crate farm, knife roll and local lag cleanup ready (PlaceId " .. tostring(game.PlaceId) .. ")")
