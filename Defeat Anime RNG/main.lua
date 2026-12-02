-- Defeat Anime RNG - hub (Rayfield UI)
-- Game: Defeat Anime RNG (PlaceId 92606991708989, UniverseId 10552240401)
--
-- Tab 1  Auto Roll       : fires the roll stand's ProximityPrompt on a timer, tracks results
-- Tab 2  Auto Buy / Merge: server-side buy filter for evolution units x Genius/Seraph/Honored,
--                          plus fuse / star up over owned copies
-- Tab 3  Performance     : the game's own FPSBoost setting + a local, fully reversible
--                          sweep of effects, GUIs, decals, map decoration, other bases
-- Tab 4  Remotes         : live RemoteEvent / RemoteFunction logger (outbound + inbound)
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
-- Evolution bases
----------------------------------------------------------------------
--
-- Every key of ReplicatedStorage.Databases.EvolutionDatabase is a unit that can
-- evolve. Three kinds of key are not rollable:
--   Crusher Parts   flagged NoBaseUnit (it is an item bundle, not a unit)
--   the results     Johnny (Act 2/3), Ichigo (Hollow/Mugen), Naruto (SageMode),
--                   Sasuke (Ts) - reachable only by evolving
--   Kaneki          Unobtainable in UnitDatabase
--
-- The list below is the intersection: evolution keys that are in UnitDatabase
-- and not marked Unobtainable. Rarity and Price are read from UnitDatabase.

local EVOLUTION_UNITS = {
    ["David"] = { rarity = "Secret", price = 270000000 },
    ["Genos"] = { rarity = "Legendary", price = 150000 },
    ["Baek"] = { rarity = "Legendary", price = 230000 },
    ["Saitama"] = { rarity = "Secret", price = 270000000 },
    ["Johnny (Act 1)"] = { rarity = "Uncommon", price = 118 },
    ["Jotaro"] = { rarity = "Rare", price = 1100 },
    ["Isagi"] = { rarity = "Legendary", price = 150000 },
    ["Jinwoo"] = { rarity = "Secret", price = 165000000 },
    ["Gojo"] = { rarity = "Legendary", price = 160000 },
    ["Goku"] = { rarity = "Common", price = 14 },
    ["Ichigo"] = { rarity = "Common", price = 13 },
    ["Tanjiro"] = { rarity = "Epic", price = 11500 },
    ["Asta"] = { rarity = "Epic", price = 10000 },
    ["Luffy"] = { rarity = "Secret", price = 192000000 },
    ["Reze"] = { rarity = "Secret", price = 210000000 },
    ["Maturo"] = { rarity = "Epic", price = 14000 },
    ["Sasuke"] = { rarity = "Epic", price = 12500 },
    ["Griffith"] = { rarity = "Secret", price = 270000000 },
}

-- The three evolution-grade mutations. MutationDatabase gives each 200% damage
-- and a PriceMultiplier of 3, which is what the buy check cares about.
local EVOLUTION_MUTATIONS = { "Genius", "Seraph", "Honored" }

local EVOLUTION_MUTATION_SET = {}

for _, name in ipairs(EVOLUTION_MUTATIONS) do
    EVOLUTION_MUTATION_SET[name] = true
end

local EVOLUTION_ORDER = {}

for name in pairs(EVOLUTION_UNITS) do
    EVOLUTION_ORDER[#EVOLUTION_ORDER + 1] = name
end

table.sort(EVOLUTION_ORDER, function(a, b)
    local rankA = rankOf(EVOLUTION_UNITS[a].rarity)
    local rankB = rankOf(EVOLUTION_UNITS[b].rarity)

    if rankA ~= rankB then
        return rankA < rankB
    end

    return a < b
end)

local function isEvolutionUnit(name)
    return EVOLUTION_UNITS[name] ~= nil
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

-- Filled in by the auto-buy / purchase-gate section further down. The roll loop,
-- the reveal feed and the announce handler all reach these, and all of them are
-- defined above the section that assigns them.
local noteReveal = nil
local gateCheck = nil
local gateReset = nil
local modelMutation = nil
local gate = nil
local refreshBuyStatus = nil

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
            "state: %s\nmethod: %s\nrolls fired: %d\nreveals seen: %d\nbest: %s\nby rarity: %s\nbuy: %s%s",
            rollState.running and "running" or "stopped",
            rollState.method,
            rollState.fired,
            rollState.revealed,
            topRarityLabel(),
            #parts > 0 and table.concat(parts, ", ") or "none",
            gate and gate.pending and ("holding for " .. gate.pending.unit) or "idle",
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
        -- Wait out a filtered pull before rolling over it.
        if gateCheck then
            gateCheck(generation)
        end

        if not rollState.running or rollState.generation ~= generation then
            break
        end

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

    if gateReset then
        gateReset()
    end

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

-- Result feed. The server tags every revealed unit with REVEAL_TAG, sets a
-- "Rarity" attribute and, per TutorialClient, a "UnitName" attribute. The model
-- also carries the stand's own "Buy <unit>" ProximityPrompt, which is what the
-- tutorial calls CollectText - that prompt is the purchase and it needs no pass.
local revealConnection = CollectionService:GetInstanceAddedSignal(REVEAL_TAG):Connect(function(instance)
    local base = getOwnBase()
    if base and not instance:IsDescendantOf(base) then
        return
    end

    task.defer(function()
        if not instance.Parent then
            return
        end

        local name = instance:GetAttribute("UnitName")

        if type(name) ~= "string" or name == "" then
            name = instance.Name
        end

        local rarity = instance:GetAttribute("Rarity")
        local mutation = nil

        if modelMutation then
            mutation = modelMutation(instance)
        end

        recordRoll(name, rarity)

        if noteReveal then
            noteReveal(instance, name, mutation)
        end
    end)
end)

local rareAnnounceConnection = nil

-- RareRollAnnounceEvent args, from RareRollAnnounceController:
--   (playerName, unitName, rarity, mutation, holderName)
-- The mutation is the only place it is broadcast in plain text, so it is cached
-- per unit for a few seconds as a fallback for reveals that do not carry one.
local function connectAnnounce()
    resolveRemotes()

    if rareAnnounceConnection or not rareAnnounce then
        return
    end

    rareAnnounceConnection = rareAnnounce.OnClientEvent:Connect(function(playerName, unitName, rarity, mutation)
        if type(unitName) ~= "string" or unitName == "" then
            return
        end

        if type(mutation) == "string" and mutation ~= "" then
            if gate then
                gate.announceMutations[unitName] = {
                    mutation = mutation,
                    at = os.clock(),
                }
            end
        end

        rollState.recent[#rollState.recent + 1] = string.format(
            "announce: %s %s%s",
            unitName,
            tostring(rarity or "?"),
            type(mutation) == "string" and (" (" .. mutation .. ")") or ""
        )
        refreshRecent()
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
-- Auto buy filter + auto merge
----------------------------------------------------------------------

local buyUnitEvent = nil
local buyMutationEvent = nil
local autoBuyToggle = nil
local advancedToggle = nil
local getPrefsFunction = nil
local fuseRequest = nil

local buyResolved = false
local fuseResolved = false

local function remoteFolder()
    return ReplicatedStorage:FindFirstChild("RemoteEvents")
end

-- Buy and fuse are resolved separately on purpose. A build where one remote is
-- missing must not silently disable the other, which is exactly what happened
-- when both sat behind a single "adapters resolved" flag.
local function resolveBuy()
    if buyResolved then
        return true
    end

    local folder = remoteFolder()

    if not folder then
        return false
    end

    buyUnitEvent = folder:FindFirstChild("AutoRollUnitBuyEvent")
    buyMutationEvent = folder:FindFirstChild("AutoRollUnitMutationEvent")
    autoBuyToggle = folder:FindFirstChild("AutoBuyToggleEvent")
    advancedToggle = folder:FindFirstChild("AutoRollAdvancedToggleEvent")
    getPrefsFunction = folder:FindFirstChild("GetAutoRollPreferencesFunction")

    buyResolved = buyUnitEvent ~= nil and buyMutationEvent ~= nil and autoBuyToggle ~= nil

    return buyResolved
end

local function resolveFuse()
    if fuseResolved then
        return true
    end

    local folder = remoteFolder()

    if not folder then
        return false
    end

    fuseRequest = folder:FindFirstChild("FuseRequestFunction")
    fuseResolved = fuseRequest ~= nil

    return fuseResolved
end

local buyState = {
    evolutionOnly = true,
    requireGenius = true,
    requireSeraph = true,
    requireHonored = true,
    applied = false,
    lastApply = 0,
    autoMerge = false,
    mergeInterval = 3,
    fuseMax = true,
    limitBreak = true,
    skipLocked = true,
    generation = 0,
    merges = 0,
    limitBreaks = 0,
    bought = 0,
    log = {},
    server = nil,
}

local MAX_MERGE_LOG = 14

local buyStatusParagraph = nil
local mergeParagraph = nil

local function pushLog(line)
    buyState.log[#buyState.log + 1] = string.format("[%s] %s", os.date("%H:%M:%S"), line)

    while #buyState.log > MAX_MERGE_LOG do
        table.remove(buyState.log, 1)
    end

    if mergeParagraph then
        local lines = {}

        for index = #buyState.log, math.max(1, #buyState.log - MAX_MERGE_LOG + 1), -1 do
            lines[#lines + 1] = buyState.log[index]
        end

        mergeParagraph:Set({
            Title = "Merge log",
            Content = table.concat(lines, "\n"),
        })
    end
end

local function enabledMutations()
    local list = {}

    if buyState.requireGenius then
        list[#list + 1] = "Genius"
    end
    if buyState.requireSeraph then
        list[#list + 1] = "Seraph"
    end
    if buyState.requireHonored then
        list[#list + 1] = "Honored"
    end

    return list
end

-- Every key of MutationDatabase. AutoRollController stores the advanced rule as
-- Buy + Off, where Off is the list of mutations a unit must NOT be bought with.
-- So the filter has to name the 12 mutations it rejects as well as the 3 it
-- wants, otherwise an empty Off list means "buy every mutation".
local ALL_MUTATIONS = {
    "Gold",
    "Diamond",
    "Blossom",
    "Honored",
    "Angelic",
    "Seraph",
    "Astral",
    "Genius",
    "Ignited",
    "Godspeed",
    "Psychic",
    "Sakura",
    "Celestial",
    "Evangelion",
    "Dreamscape",
}

----------------------------------------------------------------------
-- Purchase gate / local buyer
----------------------------------------------------------------------
--
-- Auto Buy+ is a gamepass and the whole per-unit filter is inert without it -
-- that is why the game shows the rows but they do nothing, and why the server
-- read-back came back empty. The stand does not need the pass. Every reveal
-- model carries its own ProximityPrompt (TutorialClient watchRoll looks it up
-- with FindFirstChildWhichIsA on the reveal and calls it "Buy Gobu!"), so firing
-- that prompt is a real purchase at no pass cost. The gate fires it.

local MUTATIONS_LONGEST_FIRST = table.clone(ALL_MUTATIONS)

table.sort(MUTATIONS_LONGEST_FIRST, function(a, b)
    return #a > #b
end)

local function mutationInText(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end

    for _, name in ipairs(MUTATIONS_LONGEST_FIRST) do
        if string.find(text, name, 1, true) then
            return name
        end
    end

    return nil
end

gate = {
    enabled = true,
    localBuy = true,
    acceptNoMutation = false,
    timeout = 10,
    retryEvery = 1.25,
    pending = nil,
    purchasedAt = {},
    announceMutations = {},
    noMutationWarned = {},
    promptsFired = 0,
    lastReveal = nil,
}

local function modelUnitName(model)
    local attribute = model:GetAttribute("UnitName")

    if type(attribute) == "string" and attribute ~= "" then
        return attribute, "UnitName"
    end

    return model.Name, "model name"
end

-- The mutation is on no known attribute, so it is read from every place it can
-- plausibly live: attributes, any text on the display, then the rare-roll
-- announcement cache. The first hit wins and the source is reported.
modelMutation = function(model)
    for _, attribute in ipairs({ "Mutation", "MutationName", "Mut" }) do
        local value = model:GetAttribute(attribute)

        if type(value) == "string" and value ~= "" and value ~= "None" then
            return value, attribute
        end
    end

    for _, descendant in ipairs(model:GetDescendants()) do
        if descendant:IsA("TextLabel") or descendant:IsA("TextButton") or descendant:IsA("TextBox") then
            local found = mutationInText(descendant.Text)

            if found then
                return found, "display text"
            end
        end
    end

    local announced = gate.announceMutations[modelUnitName(model)]

    if announced and os.clock() - announced.at <= 8 then
        return announced.mutation, "roll announce"
    end

    return nil, "not found"
end

local function buyPromptOf(model)
    return model:FindFirstChildWhichIsA("ProximityPrompt", true)
end

noteReveal = function(model, unitName, mutation)
    gate.lastReveal = {
        unit = unitName,
        mutation = mutation,
        at = os.clock(),
    }

    if not gate.enabled or gate.pending then
        return
    end

    if not isEvolutionUnit(unitName) then
        return
    end

    if mutation then
        if not EVOLUTION_MUTATION_SET[mutation] then
            return
        end
    elseif not gate.acceptNoMutation then
        -- Never silent about this: an evolution base whose mutation could not be
        -- read is the one case where the filter would look dead for no reason.
        if not gate.noMutationWarned[unitName] then
            gate.noMutationWarned[unitName] = true
            pushLog("no mutation read on " .. unitName .. " - hit Scan on the Auto Buy tab")
        end

        return
    end

    gate.pending = {
        unit = unitName,
        mutation = mutation,
        model = model,
        at = os.clock(),
        attempts = 0,
        lastAttempt = -1,
    }
end

gateCheck = function(generation)
    local pending = gate.pending

    if not pending then
        return
    end

    while gate.pending and rollState.running and rollState.generation == generation do
        local boughtAt = gate.purchasedAt[pending.unit]

        -- A purchase can land a moment before the display is tagged.
        if boughtAt and boughtAt >= pending.at - 2.5 then
            gate.pending = nil
            rollState.lastError = nil
            buyState.bought = buyState.bought + 1
            pushLog(string.format(
                "bought %s%s",
                pending.unit,
                pending.mutation and (" (" .. pending.mutation .. ")") or ""
            ))
            refreshStatus()
            refreshBuyStatus()
            return
        end

        local elapsed = os.clock() - pending.at

        if elapsed >= gate.timeout then
            gate.pending = nil
            rollState.lastError = nil
            pushLog(string.format(
                "no buy for %s%s in %.0fs - resuming",
                pending.unit,
                pending.mutation and (" (" .. pending.mutation .. ")") or "",
                gate.timeout
            ))
            refreshStatus()
            refreshBuyStatus()
            return
        end

        if gate.localBuy then
            local model = pending.model

            if not model or not model.Parent then
                -- Rolled over before the buy landed, or the server collected it.
                gate.pending = nil
                rollState.lastError = nil
                pushLog("display for " .. pending.unit .. " left the stand before the buy landed")
                refreshStatus()
                return
            end

            if os.clock() - pending.lastAttempt >= gate.retryEvery then
                local prompt = buyPromptOf(model)

                if not prompt then
                    gate.pending = nil
                    rollState.lastError = nil
                    pushLog("no ProximityPrompt on the " .. pending.unit .. " display - cannot buy")
                    refreshStatus()
                    return
                end

                pending.lastAttempt = os.clock()
                pending.attempts = pending.attempts + 1
                gate.promptsFired = gate.promptsFired + 1
                triggerPrompt(prompt)
            end
        end

        rollState.lastError = nil
        refreshStatus()
        task.wait(0.12)
    end
end

gateReset = function()
    gate.pending = nil
end

----------------------------------------------------------------------
-- Buy filter
----------------------------------------------------------------------

refreshBuyStatus = function()
    if not buyStatusParagraph then
        return
    end

    local owned = LocalPlayer:GetAttribute("OwnsAutoBuyGamepass") == true
    local mutations = enabledMutations()
    local mutationText = #mutations > 0 and table.concat(mutations, ", ") or "none"
    local server = buyState.server

    local serverText = "not read yet"

    if server then
        serverText = string.format(
            "AutoBuyEnabled=%s AdvancedEnabled=%s rules=%d",
            tostring(server.autoBuy),
            tostring(server.advanced),
            server.rules or 0
        )

        if server.sample then
            serverText = serverText .. string.format(
                "\nsample %s: buy=%s off=%s",
                server.sample.unit,
                tostring(server.sample.buy),
                #server.sample.off > 0 and table.concat(server.sample.off, ",") or "none"
            )
        end
    end

    local lastReveal = gate.lastReveal
    local revealText = "nothing yet"

    if lastReveal then
        revealText = string.format(
            "%s%s - mutation %s",
            lastReveal.unit,
            lastReveal.mutation and (" (" .. lastReveal.mutation .. ")") or "",
            lastReveal.mutation and "read" or "NOT FOUND"
        )
    end

    buyStatusParagraph:Set({
        Title = "Filter state",
        Content = string.format(
            "evolution units: %d\nwanted mutations: %s\n\nlocal buy via stand prompt: %s\nbought: %d   prompts fired: %d\ngate hold: %s\nlast reveal: %s\n\ngamepass Auto Buy+: %s\nserver filter pushed: %s\nserver says: %s",
            #EVOLUTION_ORDER,
            mutationText,
            gate.localBuy and "on" or "off",
            buyState.bought,
            gate.promptsFired,
            gate.pending and ("holding for " .. gate.pending.unit) or "idle",
            revealText,
            owned and "owned" or "not owned (server filter is inert)",
            buyState.applied and string.format("%s (%d units x %d mutations)", os.date("%H:%M:%S"), #EVOLUTION_ORDER, #ALL_MUTATIONS) or "no",
            serverText
        ),
    })
end

----------------------------------------------------------------------
-- Stand probes
----------------------------------------------------------------------

-- Fires the display's own prompt and nothing else. If this buys the unit, the
-- purchase path is proven and only mutation detection is left in question.
local function buyStandNow()
    local base = getOwnBase()
    local station = base and base:FindFirstChild("RollStation")

    if not station then
        pushLog("buy now: no RollStation on your base")
        return
    end

    local display = nil

    for _, tagged in ipairs(CollectionService:GetTagged(REVEAL_TAG)) do
        if tagged:IsDescendantOf(station) then
            display = tagged
            break
        end
    end

    if not display then
        pushLog("buy now: nothing on the stand - roll once first")
        return
    end

    local prompt = buyPromptOf(display)

    if not prompt then
        pushLog("buy now: the display carries no ProximityPrompt")
        return
    end

    local unitName = modelUnitName(display)
    triggerPrompt(prompt)
    pushLog(string.format("buy now: fired %s on %s", prompt.Name, unitName))
    refreshBuyStatus()
end

-- Dumps everything the reveal actually carries, so a filter that never matches
-- can be read off the panel instead of guessed at.
local function scanStand()
    local base = getOwnBase()
    local station = base and base:FindFirstChild("RollStation")

    if not station then
        pushLog("scan: no RollStation on your base")
        return
    end

    local found = 0

    for _, tagged in ipairs(CollectionService:GetTagged(REVEAL_TAG)) do
        if tagged:IsDescendantOf(station) then
            found = found + 1

            local unitName, nameSource = modelUnitName(tagged)
            local mutation, mutationSource = modelMutation(tagged)
            local prompt = buyPromptOf(tagged)
            local attributes = {}

            for key, value in pairs(tagged:GetAttributes()) do
                attributes[#attributes + 1] = key .. "=" .. tostring(value)
            end

            table.sort(attributes)

            pushLog(string.format(
                "scan %d: %s [%s] rarity=%s mutation=%s [%s] prompt=%s",
                found,
                unitName,
                nameSource,
                tostring(tagged:GetAttribute("Rarity")),
                tostring(mutation),
                mutationSource,
                prompt and prompt.Name or "none"
            ))

            if #attributes > 0 then
                pushLog("  attrs: " .. table.concat(attributes, ", "))
            end
        end
    end

    if found == 0 then
        pushLog("scan: nothing on the stand - roll once and scan again")
    end

    refreshBuyStatus()
end

-- AutoRollController's advanced rules are toggled by AutoRollAdvancedToggleEvent
-- (line 627) and only then does AutoRollUnitBuyEvent / AutoRollUnitMutationEvent
-- mean anything to the server. Missing that toggle is why the filter did nothing.
local function fireBuy(...)
    if not buyUnitEvent then
        return
    end

    buyUnitEvent:FireServer(...)
end

local function fireMutation(...)
    if not buyMutationEvent then
        return
    end

    buyMutationEvent:FireServer(...)
end

local function readPrefs()
    if not getPrefsFunction then
        return nil
    end

    local ok, prefs = pcall(function()
        return getPrefsFunction:InvokeServer()
    end)

    if ok and type(prefs) == "table" then
        return prefs
    end

    return nil
end

local function ruleFor(prefs, unit)
    for _, rule in ipairs(prefs.UnitRules or {}) do
        if rule.Unit == unit then
            return rule
        end
    end

    return nil
end

local function offSet(rule)
    local set = {}

    for _, mutation in ipairs(rule and rule.Off or {}) do
        set[mutation] = true
    end

    return set
end

local mutationPolarity = 1

local function pushRules()
    local wanted = {}

    for _, mutation in ipairs(enabledMutations()) do
        wanted[mutation] = true
    end

    for name in pairs(EVOLUTION_UNITS) do
        pcall(fireBuy, name, true)

        for _, mutation in ipairs(ALL_MUTATIONS) do
            local accept = wanted[mutation] == true

            if mutationPolarity < 0 then
                accept = not accept
            end

            pcall(fireMutation, name, mutation, accept)
        end

        task.wait(0.02)
    end
end

-- Reads the rules back off the server. If every wanted mutation came back in
-- Off, the server reads the third argument the other way round and the rules
-- are re-pushed inverted.
local function verifyRules()
    local prefs = readPrefs()

    if not prefs then
        return nil
    end

    local sampleUnit = EVOLUTION_ORDER[1]
    local rule = ruleFor(prefs, sampleUnit)
    local off = offSet(rule)
    local wanted = enabledMutations()
    local inOff = 0

    for _, mutation in ipairs(wanted) do
        if off[mutation] then
            inOff = inOff + 1
        end
    end

    local sample = rule and {
        unit = sampleUnit,
        buy = rule.Buy == true,
        off = rule.Off or {},
    } or nil

    buyState.server = {
        autoBuy = prefs.AutoBuyEnabled == true,
        advanced = prefs.AdvancedEnabled == true,
        rules = #(prefs.UnitRules or {}),
        sample = sample,
        wantedInOff = inOff,
    }

    return prefs, inOff, #wanted
end

local function applyEvolutionFilters()
    if not resolveBuy() then
        pushLog("apply failed - AutoRollUnitBuyEvent / AutoRollUnitMutationEvent missing")
        refreshBuyStatus()
        return false
    end

    -- Say it plainly instead of pushing rules into a server that will drop them.
    if LocalPlayer:GetAttribute("OwnsAutoBuyGamepass") ~= true then
        pushLog("Auto Buy+ not owned - server filter will be ignored; the stand prompt path still buys")
    end

    local mutations = enabledMutations()

    if #mutations == 0 then
        pushLog("apply skipped - no mutations selected")
        refreshBuyStatus()
        return false
    end

    -- Master switches first: Auto Buy+ on, then the advanced per-unit rules.
    pcall(function()
        autoBuyToggle:FireServer(true)
    end)

    if advancedToggle then
        pcall(function()
            advancedToggle:FireServer(true)
        end)
    else
        pushLog("AutoRollAdvancedToggleEvent not found - per-unit rules may be ignored")
    end

    task.wait(0.15)

    pushRules()
    task.wait(0.25)

    local prefs, inOff, wantedCount = verifyRules()

    if prefs and wantedCount > 0 and inOff == wantedCount then
        mutationPolarity = -1
        pushLog("server read the mutation flag inverted - re-pushing")
        pushRules()
        task.wait(0.25)
        verifyRules()
    end

    buyState.applied = true
    buyState.lastApply = os.clock()
    pushLog(string.format(
        "pushed %d units x %d mutations (flag %s)",
        #EVOLUTION_ORDER,
        #ALL_MUTATIONS,
        mutationPolarity > 0 and "true=want" or "true=reject"
    ))
    refreshBuyStatus()

    return true
end

local function clearEvolutionFilters()
    if not resolveBuy() then
        pushLog("clear failed - buy remotes missing")
        return false
    end

    for name in pairs(EVOLUTION_UNITS) do
        pcall(fireBuy, name, false)
        task.wait(0.02)
    end

    buyState.applied = false
    pushLog("cleared buy rules for the evolution set")
    verifyRules()
    refreshBuyStatus()

    return true
end

----------------------------------------------------------------------
-- Merge / star up
----------------------------------------------------------------------

local function getProxyFolder()
    return ReplicatedStorage:FindFirstChild("UnitInventoryProxies")
end

local function getOwnedUnits()
    local folder = getProxyFolder()
    local units = {}

    if not folder then
        return units
    end

    for _, child in ipairs(folder:GetChildren()) do
        if child:IsA("Tool") then
            units[#units + 1] = child
        end
    end

    return units
end

-- UnitInventory.remoteArg() unwraps a Tool to its UnitId attribute before the
-- remote is called, so the id string is what the server expects.
local function unitArg(tool)
    if typeof(tool) ~= "Instance" then
        return nil
    end

    local unitId = tool:GetAttribute("UnitId")

    if type(unitId) == "string" then
        return unitId
    end

    return nil
end

-- Info shape, from StarUpUIController:
--   { Copies = { {Id=..., HasTrait=..., BoundSet=..., Accessories=...}, ... },
--     CanLimitBreak, Maxed, Stars, CostItem, Cost, Owned, BoundUnit }
local function getUnitInfo(unitId)
    if not resolveFuse() then
        return nil
    end

    local ok, info = pcall(function()
        return fuseRequest:InvokeServer(unitId, nil, nil, "Info")
    end)

    if ok and type(info) == "table" then
        return info
    end

    return nil
end

-- Star up, exactly what StarUpUIController line 881 does:
--   FuseRequestFunction:InvokeServer(unitId, 1, true)
--   -> called, success, newStars, copiesUsed, unitId
local function starUp(unitId)
    local ok, success, stars, copies, newId = pcall(function()
        return fuseRequest:InvokeServer(unitId, 1, true)
    end)

    return ok, success, stars, copies, newId
end

local MAX_MERGES_PER_UNIT = 20

local function mergeUnit(tool)
    local unitId = unitArg(tool)

    if not unitId then
        return 0, "no UnitId on the proxy"
    end

    local info = getUnitInfo(unitId)

    if not info then
        return 0, "Info returned nothing"
    end

    if info.Maxed then
        return 0, "maxed"
    end

    if type(info.Copies) ~= "table" or #info.Copies < 1 then
        return 0, "no spare copies"
    end

    local merges = 0

    for _ = 1, (buyState.fuseMax and MAX_MERGES_PER_UNIT or 1) do
        local current = getUnitInfo(unitId)

        if not current or current.Maxed then
            break
        end

        if type(current.Copies) ~= "table" or #current.Copies < 1 then
            break
        end

        local ok, success, stars, used, newId = starUp(unitId)

        if not ok then
            return merges, "request errored"
        end

        if not success then
            return merges, tostring(stars)
        end

        merges = merges + 1

        if type(newId) == "string" then
            unitId = newId
        end

        pushLog(string.format(
            "merged %s %d->%s star (%s copy)",
            tool.Name,
            current.Stars or 0,
            tostring(stars),
            tostring(used or 1)
        ))
    end

    return merges, nil
end

-- Limit break spends one stored copy to push the star cap. Info first, so a
-- unit with a single copy is never touched.
local function runLimitBreak(tool)
    if not resolveFuse() then
        return false
    end

    local unitId = unitArg(tool)

    if not unitId then
        return false
    end

    local info = getUnitInfo(unitId)

    if not info or not info.CanLimitBreak then
        return false
    end

    local copies = info.Copies

    if type(copies) ~= "table" or #copies < 2 then
        return false
    end

    local copyId = type(copies[1]) == "table" and copies[1].Id or nil

    if not copyId then
        return false
    end

    local called, success = pcall(function()
        return fuseRequest:InvokeServer(unitId, copyId, nil, "LimitBreak")
    end)

    if called and success then
        buyState.limitBreaks = buyState.limitBreaks + 1
        pushLog(string.format("limit break %s", tool.Name))
        return true
    end

    return false
end

local function mergePass()
    if not resolveFuse() then
        pushLog("merge skipped - FuseRequestFunction not found")
        return
    end

    local units = getOwnedUnits()
    local scanned = 0
    local merged = 0
    local refused = 0
    local reasons = {}

    for _, tool in ipairs(units) do
        -- A fuse replaces the proxy, so the old one can already be gone. Skip it,
        -- do not break the pass.
        if tool.Parent then
            local allowed = not buyState.evolutionOnly or isEvolutionUnit(tool.Name)
            local locked = buyState.skipLocked and tool:GetAttribute("Locked") == true

            if allowed and not locked then
                scanned = scanned + 1

                local count, reason = mergeUnit(tool)
                merged = merged + count

                if count == 0 then
                    refused = refused + 1

                    if reason and reason ~= "maxed" and reason ~= "no spare copies" and #reasons < 3 then
                        reasons[#reasons + 1] = tool.Name .. ": " .. reason
                    end
                end

                if buyState.limitBreak and tool.Parent then
                    if runLimitBreak(tool) then
                        task.wait(0.1)
                    end
                end

                task.wait(0.1)
            end
        end
    end

    if merged > 0 or #reasons > 0 then
        pushLog(string.format(
            "pass: %d units, %d merges, %d skipped%s",
            scanned,
            merged,
            refused,
            #reasons > 0 and (" - " .. table.concat(reasons, "; ")) or ""
        ))
    end
end

local function mergeLoop(generation)
    while buyState.autoMerge and buyState.generation == generation do
        local called, err = pcall(mergePass)

        if not called then
            pushLog("merge pass errored: " .. tostring(err))
        end

        task.wait(buyState.mergeInterval)
    end
end

local function startMerge()
    if buyState.autoMerge then
        return
    end

    buyState.autoMerge = true
    buyState.generation = buyState.generation + 1
    pushLog(string.format("auto merge on - %d owned units", #getOwnedUnits()))
    task.spawn(mergeLoop, buyState.generation)
end

local function stopMerge()
    buyState.autoMerge = false
    buyState.generation = buyState.generation + 1
    pushLog("auto merge off")
end

----------------------------------------------------------------------
-- Purchase watch
----------------------------------------------------------------------

-- A purchase shows up as a new proxy Tool in UnitInventoryProxies carrying the
-- Mutation attribute the server gave it. Timestamped for every unit, because
-- the roll gate has to know whether a filtered pull was bought.
local proxyConnection = nil

local function watchProxies()
    local folder = getProxyFolder()

    if not folder or proxyConnection then
        return
    end

    proxyConnection = folder.ChildAdded:Connect(function(child)
        task.defer(function()
            if typeof(child) ~= "Instance" or not child:IsA("Tool") or not child.Parent then
                return
            end

            local mutation = child:GetAttribute("Mutation")
            gate.purchasedAt[child.Name] = os.clock()

            if not isEvolutionUnit(child.Name) then
                return
            end

            if mutation and not EVOLUTION_MUTATION_SET[mutation] then
                return
            end

            buyState.bought = buyState.bought + 1
            pushLog(string.format(
                "bought %s%s",
                child.Name,
                mutation and (" (" .. mutation .. ")") or ""
            ))
        end)
    end)
end

task.spawn(function()
    local deadline = os.clock() + 30

    while os.clock() < deadline and not getProxyFolder() do
        task.wait(0.5)
    end

    watchProxies()
    resolveBuy()
    resolveFuse()
    verifyRules()
    refreshBuyStatus()
end)

----------------------------------------------------------------------
-- Performance
----------------------------------------------------------------------
--
-- Two layers, because the game already ships its own boost pipeline.
--
-- Layer 1 - the game's own FPSBoost (FPSBoostController):
--   Lighting.Bloom / DepthOfField / SunRays off, GlobalShadows off, every
--   Sound in Workspace except music muted, CollectionService("Enemy") culled,
--   other-base scenery and units culled. Flipped through the same remote its
--   settings menu writes: SetSettingRequestFunction:InvokeServer(key, value).
--
-- Layer 2 - what FPSBoost never touches, done locally here:
--   ParticleEmitter / Beam / Trail / Fire / Smoke / Sparkles / Lights
--   SurfaceGui / BillboardGui (damage numbers, name tags, shop boards)
--   Decal / Texture
--   MapDecoration / MapAssets parts
--   every base that is not yours
--
-- Nothing is destroyed or re-parented. Effects get Enabled = false, lights get
-- Brightness = 0, parts and decals get Transparency = 1, and every original
-- value is stashed so restore puts back exactly what was changed. Parts stay in
-- the DataModel, so no server logic that walks the map notices.
--
-- One shared stash, one reapply pass: every toggle restores everything first,
-- then re-applies whichever layers are on. No layer can leave another's state
-- half-restored.

local RunService = game:GetService("RunService")

local perf = {
    effects = false,
    worldGui = false,
    decals = false,
    decoration = false,
    otherBases = false,
    boost = false,
    effectStash = {},
    brightnessStash = {},
    transparencyStash = {},
    guiStash = {},
    effectCount = 0,
    partCount = 0,
    guiCount = 0,
    fps = 0,
    frames = 0,
    lastSample = os.clock(),
    ownBase = nil,
}

local perfPanel = nil
local perfStats = nil
local perfNote = nil

local function pushPerfNote(text)
    if perfNote then
        perfNote:Set({
            Title = "Note",
            Content = tostring(text),
        })
    else
        print("[perf] " .. tostring(text))
    end
end

local function isOwnCharacter(instance)
    local character = LocalPlayer.Character

    return character ~= nil and instance:IsDescendantOf(character)
end

local function findOwnBase()
    if perf.ownBase and perf.ownBase.Parent then
        return perf.ownBase
    end

    local bases = workspace:FindFirstChild("Bases")

    if not bases then
        return nil
    end

    local userId = tostring(LocalPlayer.UserId)

    for _, base in ipairs(bases:GetChildren()) do
        local owner = base:FindFirstChild("Owner")

        if owner and owner:IsA("StringValue") and owner.Value == userId then
            perf.ownBase = base
            return base
        end
    end

    return nil
end

local function isProtected(instance)
    if isOwnCharacter(instance) then
        return true
    end

    local ownBase = findOwnBase()

    return ownBase ~= nil and instance:IsDescendantOf(ownBase)
end

local function disableEffect(instance)
    if perf.effectStash[instance] or perf.brightnessStash[instance] then
        return
    end

    if instance:IsA("Light") then
        if isProtected(instance) then
            return
        end

        perf.brightnessStash[instance] = instance.Brightness
        instance.Brightness = 0
        perf.effectCount = perf.effectCount + 1
        return
    end

    if instance:IsA("ParticleEmitter") or instance:IsA("Beam") or instance:IsA("Trail")
        or instance:IsA("Fire") or instance:IsA("Smoke") or instance:IsA("Sparkles") then
        if isProtected(instance) then
            return
        end

        perf.effectStash[instance] = instance.Enabled
        instance.Enabled = false
        perf.effectCount = perf.effectCount + 1
    end
end

local function disableGui(instance)
    if perf.guiStash[instance] or not instance:IsA("LayerCollector") then
        return
    end

    if isProtected(instance) then
        return
    end

    perf.guiStash[instance] = instance.Enabled
    instance.Enabled = false
    perf.guiCount = perf.guiCount + 1
end

local function hideSurface(instance)
    if perf.transparencyStash[instance] then
        return
    end

    if not (instance:IsA("BasePart") or instance:IsA("Decal") or instance:IsA("Texture")) then
        return
    end

    if isProtected(instance) then
        return
    end

    perf.transparencyStash[instance] = instance.Transparency
    instance.Transparency = 1
    perf.partCount = perf.partCount + 1
end

local function restoreEffects()
    for instance, original in pairs(perf.effectStash) do
        if instance.Parent then
            instance.Enabled = original
        end
    end

    for instance, original in pairs(perf.brightnessStash) do
        if instance.Parent then
            instance.Brightness = original
        end
    end

    perf.effectStash = {}
    perf.brightnessStash = {}
    perf.effectCount = 0
end

local function restoreGuis()
    for instance, original in pairs(perf.guiStash) do
        if instance.Parent then
            instance.Enabled = original
        end
    end

    perf.guiStash = {}
    perf.guiCount = 0
end

local function restoreTransparency()
    for instance, original in pairs(perf.transparencyStash) do
        if instance.Parent then
            instance.Transparency = original
        end
    end

    perf.transparencyStash = {}
    perf.partCount = 0
end

local function sweep(target, handler)
    if not target then
        return
    end

    for _, descendant in ipairs(target:GetDescendants()) do
        handler(descendant)
    end
end

local function decorationRoots()
    local roots = {}

    for _, name in ipairs({ "MapDecoration", "MapAssets" }) do
        local root = workspace:FindFirstChild(name)

        if root then
            roots[#roots + 1] = root
        end
    end

    return roots
end

local function otherBases()
    local bases = workspace:FindFirstChild("Bases")
    local list = {}

    if not bases then
        return list
    end

    local ownBase = findOwnBase()

    for _, base in ipairs(bases:GetChildren()) do
        if base ~= ownBase then
            list[#list + 1] = base
        end
    end

    return list
end

local function refreshPanel()
    if not perfPanel then
        return
    end

    perfPanel:Set({
        Title = "Local sweep",
        Content = string.format(
            "effects off: %s  (%d)\nworld GUIs off: %s  (%d)\ndecals off: %s\nmap decoration hidden: %s\nother bases hidden: %s\nparts hidden: %d",
            perf.effects and "on" or "off",
            perf.effectCount,
            perf.worldGui and "on" or "off",
            perf.guiCount,
            perf.decals and "on" or "off",
            perf.decoration and "on" or "off",
            perf.otherBases and "on" or "off",
            perf.partCount
        ),
    })
end

-- Restore everything, then re-apply the layers that are on. Idempotent.
local function reapply()
    local wantEffects = perf.effects
    local wantGui = perf.worldGui
    local wantDecals = perf.decals
    local wantDecoration = perf.decoration
    local wantOtherBases = perf.otherBases

    restoreEffects()
    restoreGuis()
    restoreTransparency()

    if wantEffects then
        sweep(workspace, disableEffect)
    end

    if wantGui then
        sweep(workspace, disableGui)
    end

    if wantDecoration then
        for _, root in ipairs(decorationRoots()) do
            sweep(root, hideSurface)
        end
    end

    if wantOtherBases then
        for _, base in ipairs(otherBases()) do
            sweep(base, hideSurface)
        end
    end

    if wantDecals then
        sweep(workspace, hideSurface)
    end

    refreshPanel()
end

local function refreshStats()
    if not perfStats then
        return
    end

    local ping = 0
    local okPing, pingValue = pcall(function()
        return game:GetService("Stats").Network.ServerStatsItem["Data Ping"]:GetValue()
    end)

    if okPing and type(pingValue) == "number" then
        ping = pingValue
    end

    local boost = "unknown"
    local modules = ReplicatedStorage:FindFirstChild("GeneralUseModules")
    local settingsModule = modules and modules:FindFirstChild("ClientSettings")

    if settingsModule then
        local loaded, module = pcall(require, settingsModule)

        if loaded and type(module) == "table" and type(module.Get) == "function" then
            local got, value = pcall(module.Get, "FPSBoost")
            boost = (got and value == true) and "on" or "off"
        end
    end

    perfStats:Set({
        Title = "Session",
        Content = string.format(
            "fps: %.0f\nping: %.0f ms\ngame FPSBoost: %s\nhidden: %d effects, %d GUIs, %d parts",
            perf.fps,
            ping,
            boost,
            perf.effectCount,
            perf.guiCount,
            perf.partCount
        ),
    })
end

RunService.RenderStepped:Connect(function()
    perf.frames = perf.frames + 1

    local now = os.clock()
    local elapsed = now - perf.lastSample

    if elapsed >= 1 then
        perf.fps = perf.frames / elapsed
        perf.frames = 0
        perf.lastSample = now
        refreshStats()
    end
end)

-- Streamed-in content inherits whatever is currently on. Cheap path: class
-- filter runs before any ancestor walk, and the base/decoration checks walk
-- up instead of scanning children.
local function insideDecoration(instance)
    for _, root in ipairs(decorationRoots()) do
        if instance:IsDescendantOf(root) then
            return true
        end
    end

    return false
end

local function insideOtherBase(instance)
    local bases = workspace:FindFirstChild("Bases")

    if not bases then
        return false
    end

    local ownBase = findOwnBase()
    local node = instance

    while node and node.Parent do
        if node.Parent == bases then
            return node ~= ownBase
        end

        node = node.Parent
    end

    return false
end

workspace.DescendantAdded:Connect(function(descendant)
    if perf.effects then
        disableEffect(descendant)
    end

    if perf.worldGui then
        disableGui(descendant)
    end

    if perf.decals then
        hideSurface(descendant)
        return
    end

    if perf.otherBases and insideOtherBase(descendant) then
        hideSurface(descendant)
        return
    end

    if perf.decoration and insideDecoration(descendant) then
        hideSurface(descendant)
    end
end)

-- Game settings ------------------------------------------------------------

local function settingRemote()
    local folder = ReplicatedStorage:FindFirstChild("RemoteEvents")

    return folder and folder:FindFirstChild("SetSettingRequestFunction")
end

-- Keys read straight out of ClientSettings defaults: FPSBoost, Effects,
-- OtherPlayerEffects. FPSBoost already forces the other two false through
-- ClientSettings.GetEffective, so the extra calls only matter on a build where
-- that coupling is missing.
local function pushSetting(key, value)
    local remote = settingRemote()

    if not remote then
        return false
    end

    return (pcall(function()
        remote:InvokeServer(key, value)
    end))
end

local function setGameBoost(enabled)
    perf.boost = enabled

    pushSetting("FPSBoost", enabled)
    task.wait(0.1)
    pushSetting("Effects", not enabled)
    task.wait(0.1)
    pushSetting("OtherPlayerEffects", not enabled)
end

-- Forward declaration: the executor-only toggles live below, and restoreAll
-- has to be able to switch them back on unload.
local setLowQuality

local function restoreAll()
    perf.effects = false
    perf.worldGui = false
    perf.decals = false
    perf.decoration = false
    perf.otherBases = false

    reapply()

    if setLowQuality then
        setLowQuality(false)
    end
end

-- Both are optional: settings() and setfpscap() only exist on some injectors,
-- so every call is guarded and a missing API just returns false.
local perfExtra = {
    quality = nil,
    lowQuality = false,
    capped = false,
}

local function readQuality()
    local ok, value = pcall(function()
        return settings().Rendering.QualityLevel
    end)

    if ok then
        return value
    end

    return nil
end

local function setQuality(level)
    return (pcall(function()
        settings().Rendering.QualityLevel = level
    end))
end

setLowQuality = function(enabled)
    perfExtra.lowQuality = enabled

    if enabled then
        if perfExtra.quality == nil then
            perfExtra.quality = readQuality()
        end

        setQuality(Enum.QualityLevel.Level01)
        return true
    end

    if perfExtra.quality ~= nil then
        setQuality(perfExtra.quality)
    end

    return true
end

-- Most injectors expose setfpscap(n); one call lifts the 60 cap.
local function setFpsCap(cap)
    local fn = setfpscap

    if type(fn) ~= "function" then
        return false
    end

    return (pcall(fn, cap))
end

local function applyHeavyPreset()
    task.spawn(function()
        setGameBoost(true)
        task.wait(0.2)

        perf.effects = true
        perf.worldGui = true
        perf.decals = true
        perf.decoration = true
        perf.otherBases = true

        reapply()
        setLowQuality(true)
        setFpsCap(240)

        pushPerfNote("Preset applied. The toggle switches above keep the last value you set them to; the Local sweep panel is the live state.")
    end)
end

----------------------------------------------------------------------
-- Remote logger (tab 3)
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

RollTab:CreateSection("Purchase gate")

RollTab:CreateToggle({
    Name = "Hold rolling until a filtered pull is bought",
    CurrentValue = true,
    Flag = "gateRoll",
    Callback = function(enabled)
        gate.enabled = enabled

        if not enabled then
            gate.pending = nil
        end
    end,
})

RollTab:CreateToggle({
    Name = "Buy through the stand's own prompt (no gamepass)",
    CurrentValue = true,
    Flag = "gateLocalBuy",
    Callback = function(enabled)
        gate.localBuy = enabled
    end,
})

RollTab:CreateSlider({
    Name = "Give up after",
    Range = { 3, 30 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = 10,
    Flag = "gateTimeout",
    Callback = function(value)
        gate.timeout = value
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

local BuyTab = Window:CreateTab("Auto Buy / Merge", 6034689657)

BuyTab:CreateSection("Evolution filter")

BuyTab:CreateParagraph({
    Title = "Evolution units",
    Content = string.format(
        "%d rollable bases from EvolutionDatabase:\n%s\n\nevolves further (not rollable): Johnny Act 2/3, Ichigo Hollow/Mugen, Naruto SageMode, Sasuke Ts, Kaneki\n\nrequired mutations: Genius, Seraph, Honored",
        #EVOLUTION_ORDER,
        table.concat(EVOLUTION_ORDER, ", ")
    ),
})

-- The purchase path that does not need the gamepass. Every reveal model on the
-- stand carries its own ProximityPrompt - that is the game's own "buy this unit"
-- action, the one the tutorial labels Buy <unit>. Firing it is a normal purchase.
BuyTab:CreateParagraph({
    Title = "How the buying works",
    Content = "Auto Buy+ is a gamepass; without it the game's own filter rows do nothing and the server stores no rules.\n\nThe hub does not use them. When a reveal on the stand matches the filter it fires that display's own ProximityPrompt, which is the same purchase a manual buy makes. Roll is held until the unit lands in UnitInventoryProxies, then it resumes.\n\nNo gamepass needed for this path.",
})

buyStatusParagraph = BuyTab:CreateParagraph({
    Title = "Filter state",
    Content = "not applied",
})

BuyTab:CreateToggle({
    Name = "Auto buy filtered pulls (buy them instead of rolling past)",
    CurrentValue = true,
    Flag = "autoBuyFiltered",
    Callback = function(enabled)
        gate.enabled = enabled

        if not enabled then
            gate.pending = nil
        end

        refreshBuyStatus()
    end,
})

BuyTab:CreateToggle({
    Name = "Buy through the stand's own prompt (no gamepass)",
    CurrentValue = true,
    Flag = "autoBuyPrompt",
    Callback = function(enabled)
        gate.localBuy = enabled
        refreshBuyStatus()
    end,
})

BuyTab:CreateButton({
    Name = "Apply server-side filter (needs Auto Buy+ pass)",
    Callback = function()
        task.spawn(applyEvolutionFilters)
    end,
})

BuyTab:CreateButton({
    Name = "Clear filter",
    Callback = function()
        task.spawn(clearEvolutionFilters)
    end,
})

BuyTab:CreateButton({
    Name = "Verify server rules (read back what the server stored)",
    Callback = function()
        task.spawn(function()
            local prefs = verifyRules()

            if not prefs then
                pushLog("verify failed - GetAutoRollPreferencesFunction returned nothing")
                refreshBuyStatus()
                return
            end

            local sampleUnit = EVOLUTION_ORDER[1]
            local rule = ruleFor(prefs, sampleUnit)
            local off = rule and table.concat(rule.Off or {}, ", ") or "no rule stored"

            pushLog(string.format(
                "server: AutoBuy=%s Advanced=%s rules=%d",
                tostring(prefs.AutoBuyEnabled == true),
                tostring(prefs.AdvancedEnabled == true),
                #(prefs.UnitRules or {})
            ))

            pushLog(string.format("%s off-list: %s", sampleUnit, off))
            refreshBuyStatus()
        end)
    end,
})

BuyTab:CreateSection("Stand probes")

BuyTab:CreateButton({
    Name = "Scan the display on the stand (dump unit, mutation, prompt)",
    Callback = function()
        task.spawn(scanStand)
    end,
})

BuyTab:CreateButton({
    Name = "Buy the display on the stand right now (no filter)",
    Callback = function()
        task.spawn(buyStandNow)
    end,
})

BuyTab:CreateSection("Mutations to accept")

BuyTab:CreateToggle({
    Name = "Genius",
    CurrentValue = true,
    Flag = "acceptGenius",
    Callback = function(enabled)
        buyState.requireGenius = enabled
        refreshBuyStatus()
    end,
})

BuyTab:CreateToggle({
    Name = "Seraph",
    CurrentValue = true,
    Flag = "acceptSeraph",
    Callback = function(enabled)
        buyState.requireSeraph = enabled
        refreshBuyStatus()
    end,
})

BuyTab:CreateToggle({
    Name = "Honored",
    CurrentValue = true,
    Flag = "acceptHonored",
    Callback = function(enabled)
        buyState.requireHonored = enabled
        refreshBuyStatus()
    end,
})

BuyTab:CreateButton({
    Name = "Refresh filter state",
    Callback = refreshBuyStatus,
})

BuyTab:CreateToggle({
    Name = "Accept a match even if the mutation cannot be read",
    CurrentValue = false,
    Flag = "gateNoMutation",
    Callback = function(enabled)
        gate.acceptNoMutation = enabled
        refreshBuyStatus()
    end,
})

BuyTab:CreateSection("Auto merge")

BuyTab:CreateToggle({
    Name = "Auto Merge / Star Up",
    CurrentValue = false,
    Flag = "autoMerge",
    Callback = function(enabled)
        if enabled then
            startMerge()
        else
            stopMerge()
        end
    end,
})

BuyTab:CreateSlider({
    Name = "Seconds between merge passes",
    Range = { 1, 30 },
    Increment = 1,
    Suffix = "s",
    CurrentValue = 3,
    Flag = "mergeInterval",
    Callback = function(value)
        buyState.mergeInterval = value
    end,
})

BuyTab:CreateToggle({
    Name = "Evolution units only",
    CurrentValue = true,
    Flag = "mergeEvolutionOnly",
    Callback = function(enabled)
        buyState.evolutionOnly = enabled
    end,
})

BuyTab:CreateToggle({
    Name = "Merge every copy this pass (off = one merge per pass)",
    CurrentValue = true,
    Flag = "fuseMax",
    Callback = function(enabled)
        buyState.fuseMax = enabled
    end,
})

BuyTab:CreateToggle({
    Name = "Star up past cap (limit break, spends a copy)",
    CurrentValue = true,
    Flag = "limitBreak",
    Callback = function(enabled)
        buyState.limitBreak = enabled
    end,
})

BuyTab:CreateToggle({
    Name = "Skip locked units",
    CurrentValue = true,
    Flag = "skipLocked",
    Callback = function(enabled)
        buyState.skipLocked = enabled
    end,
})

BuyTab:CreateButton({
    Name = "Merge once",
    Callback = function()
        task.spawn(function()
            local called, err = pcall(mergePass)
            if not called then
                pushLog("merge failed: " .. tostring(err))
            end
        end)
    end,
})

mergeParagraph = BuyTab:CreateParagraph({
    Title = "Merge log",
    Content = "idle",
})

BuyTab:CreateButton({
    Name = "Print merge log",
    Callback = function()
        print(string.format(
            "[defeat-anime-rng] merges %d, star ups %d, bought %d",
            buyState.merges,
            buyState.limitBreaks,
            buyState.bought
        ))

        for _, line in ipairs(buyState.log) do
            print(line)
        end
    end,
})

local PerfTab = Window:CreateTab("Performance", 6034689657)

PerfTab:CreateSection("Game settings")

PerfTab:CreateParagraph({
    Title = "What the game already does",
    Content = "FPSBoost (its own setting) turns off Bloom, DepthOfField, SunRays and GlobalShadows, mutes every world sound except music, culls tagged enemies and everything on other players' bases.\n\nPushing it through SetSettingRequestFunction is the same write its settings menu does, so it survives a rejoin.",
})

PerfTab:CreateButton({
    Name = "Turn game FPSBoost on",
    Callback = function()
        task.spawn(setGameBoost, true)
    end,
})

PerfTab:CreateButton({
    Name = "Turn game FPSBoost off",
    Callback = function()
        task.spawn(setGameBoost, false)
    end,
})

PerfTab:CreateSection("Local sweep (what FPSBoost misses)")

PerfTab:CreateButton({
    Name = "Apply everything (game boost + full local sweep)",
    Callback = applyHeavyPreset,
})

PerfTab:CreateToggle({
    Name = "Particles, trails, beams, lights",
    CurrentValue = false,
    Flag = "perfEffects",
    Callback = function(enabled)
        perf.effects = enabled
        reapply()
    end,
})

PerfTab:CreateToggle({
    Name = "World GUIs (damage numbers, shop boards)",
    CurrentValue = false,
    Flag = "perfGui",
    Callback = function(enabled)
        perf.worldGui = enabled
        reapply()
    end,
})

PerfTab:CreateToggle({
    Name = "Decals and textures",
    CurrentValue = false,
    Flag = "perfDecals",
    Callback = function(enabled)
        perf.decals = enabled
        reapply()
    end,
})

PerfTab:CreateToggle({
    Name = "Map decoration (MapDecoration + MapAssets)",
    CurrentValue = false,
    Flag = "perfDecoration",
    Callback = function(enabled)
        perf.decoration = enabled
        reapply()
    end,
})

PerfTab:CreateToggle({
    Name = "Other players' bases",
    CurrentValue = false,
    Flag = "perfBases",
    Callback = function(enabled)
        perf.otherBases = enabled
        reapply()
    end,
})

PerfTab:CreateButton({
    Name = "Restore everything (local only)",
    Callback = restoreAll,
})

PerfTab:CreateSection("Executor-only")

PerfTab:CreateToggle({
    Name = "Quality level 1 (needs an injector that exposes settings())",
    CurrentValue = false,
    Flag = "perfQuality",
    Callback = function(enabled)
        if setLowQuality then
            setLowQuality(enabled)
        end
    end,
})

PerfTab:CreateToggle({
    Name = "Uncap FPS to 240 (needs setfpscap)",
    CurrentValue = false,
    Flag = "perfFpsCap",
    Callback = function(enabled)
        if enabled then
            if not setFpsCap(240) then
                pushPerfNote("setfpscap is not available in this executor")
            end
        else
            setFpsCap(60)
        end
    end,
})

perfPanel = PerfTab:CreateParagraph({
    Title = "Local sweep",
    Content = "idle",
})

perfNote = PerfTab:CreateParagraph({
    Title = "Note",
    Content = "settings() and setfpscap are executor APIs; if they are missing the toggles above do nothing.",
})

PerfTab:CreateSection("Session")

perfStats = PerfTab:CreateParagraph({
    Title = "Session",
    Content = "measuring",
})

refreshPanel()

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
    buyState.autoMerge = false
    buyState.generation = buyState.generation + 1
    logger.running = false
    restoreAll()

    pcall(function()
        revealConnection:Disconnect()
    end)

    if proxyConnection then
        pcall(function()
            proxyConnection:Disconnect()
        end)
    end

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
