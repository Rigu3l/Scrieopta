--[[
	Anime Pixel Legends - hub (Rayfield UI)
	Game: Anime Pixel Legends (PlaceId 127888232241302, UniverseId 10774764208)

	Everything below is named the way the game names it, read out of the UPD3
	ReplicatedStorage dump, so these are paths rather than guesses:

	  ReplicatedStorage.Remotes.Battle      battle bus, OnClientEvent(key, payload)
	  ReplicatedStorage.Remotes.Special     Special:FireServer(unitId) -> that unit's ultimate
	  ReplicatedStorage.Remotes.Target      Target:FireServer(unitId | nil) -> focus
	  ReplicatedStorage.Remotes.Setting     Setting:FireServer("speed"|"auto"|"hold"|"opt", ...)
	  ReplicatedStorage.Shared.Defs         Chars, CharKeys, Rarities, Speeds, Awaken, ...
	  ReplicatedStorage.Client.Field        Field.views (unitId -> view), Field.focus
	  ReplicatedStorage.Client.Clock        Clock.set(n) -> Clock.k, clamped to Defs.Speeds
	  ReplicatedStorage.Client.Sync         Sync.Check / Sync.Skip, Sync.STALL = 1.5

	Battle bus keys the hub mirrors: state, wave, energy, cleared, defeat, attack,
	hit, die, heal, mend, evolve, summon, unsummon, stats, pet, loot, drop, target.

	What is not here, on purpose: currency, rolls, drops, gear, pets, damage. The
	dump is client-only (ReplicatedStorage), and the server owns all of that, so
	anything claiming to grant them from this side would be a lie.

	Tab 1  Combat  : auto ultimate + auto target with a lowest / boss / first pick
	Tab 2  Visuals : per-unit ESP tags and a session HUD
	Tab 3  Speed   : local Clock pacing, the Setting speed request, desync shield
	Tab 4  Debug   : battle bus log, focused-unit inspect, Field dump
	Tab 5  Session : identifiers, module load state, unload

	Usage:
	  loadstring(game:HttpGet("https://raw.githubusercontent.com/Rigu3l/Scrieopta/main/Anime%20Pixel%20Legends/main.lua"))()
--]]

local shared = getgenv and getgenv() or _G

if shared.APL then
	pcall(shared.APL.destroy)
	shared.APL = nil
end

local ok, Rayfield = pcall(function()
	return loadstring(game:HttpGet("https://sirius.menu/rayfield"))()
end)

if not ok or type(Rayfield) ~= "table" then
	warn("[apl] library load failed: " .. tostring(Rayfield))
	return
end
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LP = Players.LocalPlayer
local RS = ReplicatedStorage
local Shared = RS:WaitForChild("Shared", 60)
local ClientFolder = RS:WaitForChild("Client", 60)
local PlayerGui = LP:WaitForChild("PlayerGui", 60)

local function req(folder, name)
	if not folder then
		return nil
	end
	local mod = folder:FindFirstChild(name)
	if not mod then
		return nil
	end
	local ok, result = pcall(require, mod)
	if not ok then
		warn("[OPS] require " .. name .. " failed: " .. tostring(result))
		return nil
	end
	return result
end

local Defs = req(Shared, "Defs")
local Field = req(ClientFolder, "Field")
local Clock = req(ClientFolder, "Clock")
local Sync = req(ClientFolder, "Sync")
-- BannerUI and FX are already required by Client.UI at boot, so these are the live tables.
local BannerUI = req(ClientFolder, "BannerUI")
local FX = req(ClientFolder, "FX")

-- Client.UI builds screens at require time, so it is only touched when a guard needs it.
local UIMod = nil
local function uiModule()
	if UIMod == nil then
		UIMod = req(ClientFolder, "UI") or false
	end
	return UIMod or nil
end

local OPS = {}

-- ---------------------------------------------------------------- config

local CFG = {
	autoUlt = true,
	ultGap = 0.2,
	autoTarget = true,
	targetMode = "lowest", -- "lowest" | "boss" | "first"
	targetGap = 0.5,
	    espFoes = true,
    espTeam = false,
    hud = true,
    skipSummonAnim = false,
	paceOverride = false,
	paceValue = 3,
	serverSpeed = 0,
	syncShield = true,
	busLog = false,
	menu = true,
}

local ULT_READY = 100 -- Special button gate in Client.UI before it fires

-- ---------------------------------------------------------------- remotes

local REMOTES = {}

local function Remote(name)
	local cached = REMOTES[name]
	if cached and cached.Parent then
		return cached
	end
	local folder = RS:FindFirstChild("Remotes")
	local found = folder and folder:FindFirstChild(name) or nil
	REMOTES[name] = found
	return found
end

task.spawn(function()
	while true do
		local folder = RS:FindFirstChild("Remotes")
		if folder then
			for _, instance in ipairs(folder:GetChildren()) do
				if instance:IsA("RemoteEvent") or instance:IsA("RemoteFunction") then
					REMOTES[instance.Name] = instance
				end
			end
		end
		task.wait(1)
	end
end)

-- ---------------------------------------------------------------- bus tap

local BUS = {
	mode = "idle",
	wave = 0,
	best = 0,
	gems = 0,
	auto = nil,
	energy = {},    -- unitId -> energy (0..100), fed by the `energy` key
	events = 0,
	lastKey = nil,
	log = {},       -- ring buffer, newest first
	logCap = 40,
	seen = {},      -- key -> count
}

local function busLogAdd(key, payload)
	table.insert(BUS.log, 1, tostring(key) .. "  " .. (type(payload) == "table" and "table" or tostring(payload)))
	while #BUS.log > BUS.logCap do
		table.remove(BUS.log)
	end
	if OPS.refreshLog then
		OPS.refreshLog()
	end
end

local function modeFromState(payload)
	if type(payload) ~= "table" then
		return nil
	end
	if payload.raid then return "raid" end
	if payload.duel then return "duel" end
	if payload.gboss then return "guild boss" end
	if payload.arena then return "arena" end
	if payload.rush then return "boss rush" end
	if payload.erush then return "element rush" end
	if payload.story then return "story" end
	if payload.secret then return "secret" end
	return "idle"
end

local function onBattle(key, payload)
	BUS.events = BUS.events + 1
	BUS.lastKey = key
	BUS.seen[key] = (BUS.seen[key] or 0) + 1

	if key == "energy" and type(payload) == "table" and payload.id ~= nil then
		BUS.energy[payload.id] = tonumber(payload.en) or BUS.energy[payload.id]
	elseif key == "state" and type(payload) == "table" then
		BUS.mode = modeFromState(payload) or BUS.mode
		if tonumber(payload.wave) then BUS.wave = math.floor(tonumber(payload.wave)) end
		if tonumber(payload.w) then BUS.wave = math.floor(tonumber(payload.w)) end
		if tonumber(payload.gems) then BUS.gems = math.floor(tonumber(payload.gems)) end
		if payload.auto ~= nil then BUS.auto = payload.auto and true or false end
	elseif key == "wave" and type(payload) == "table" then
		local at = tonumber(payload.at) or tonumber(payload.wave)
		if at then BUS.wave = math.floor(at) end
	elseif key == "cleared" or key == "defeat" then
		if type(payload) == "table" and tonumber(payload.run) then
			BUS.wave = 1
		end
	end

	if CFG.busLog then
		busLogAdd(key, payload)
	end
end

local busConn
local function attachBus()
	if busConn then
		return
	end
	local remote = Remote("Battle")
	if not remote then
		return
	end
	busConn = remote.OnClientEvent:Connect(function(key, payload)
		local ok, err = pcall(onBattle, key, payload)
		if not ok then
			warn("[OPS] bus handler: " .. tostring(err))
		end
	end)
end

-- ---------------------------------------------------------------- field helpers

local function views()
	if Field and type(Field.views) == "table" then
		return Field.views
	end
	return {}
end

local function isOwn(view)
	if view.own == nil then
		return true
	end
	return view.own == LP.UserId
end

local function hpFrac(view)
	local hp = tonumber(view.hp) or 0
	local maxHp = tonumber(view.maxHp) or 0
	if maxHp <= 0 then
		return hp > 0 and 1 or 0
	end
	return math.clamp(hp / maxHp, 0, 1)
end

local function energyOf(view)
	local value = tonumber(view.energy)
	if value == nil then
		value = tonumber(BUS.energy[view.id])
	end
	return value or 0
end

local function isPreviewing()
	local ui = uiModule()
	if ui and type(ui.Previewing) == "function" then
		local ok, value = pcall(ui.Previewing)
		if ok then
			return value and true or false
		end
	end
	return false
end

local function labelFor(view)
	local key = tostring(view.key or "?")
	if view.boss then
		return key .. " [BOSS]"
	elseif view.elite then
		return key .. " [ELITE]"
	end
	return key
end

-- ---------------------------------------------------------------- auto ult

local ultSent = {}
local ultGap = 0

local function tryUlt()
	if not CFG.autoUlt or not Field then
		return
	end
	if isPreviewing() then
		return
	end
	local remote = Remote("Special")
	if not remote then
		return
	end
	local now = os.clock()
	if now - ultGap < CFG.ultGap then
		return
	end
	for id, view in pairs(views()) do
		if view.root and view.root.Parent and view.side == "team" and view.alive and isOwn(view) then
			if energyOf(view) >= ULT_READY then
				local last = ultSent[id] or 0
				if now - last >= CFG.ultGap then
					ultSent[id] = now
					ultGap = now
					pcall(function()
						remote:FireServer(id)
					end)
					return
				end
			end
		end
	end
end

-- ---------------------------------------------------------------- auto target

local targetGap = 0

local function pickFoe()
	local bestId, bestScore, bestBoss = nil, math.huge, false
	for id, view in pairs(views()) do
		if view.side == "foe" and view.alive and view.root and view.root.Parent then
			local boss = view.boss and true or false
			local score = hpFrac(view)
			if CFG.targetMode == "boss" then
				if boss and not bestBoss then
					bestId, bestScore, bestBoss = id, score, true
				elseif boss == bestBoss and score < bestScore then
					bestId, bestScore = id, score
				end
			elseif CFG.targetMode == "first" then
				if bestId == nil then
					bestId, bestScore = id, score
				end
			elseif score < bestScore then
				bestId, bestScore, bestBoss = id, score, boss
			end
		end
	end
	return bestId
end

local function tryTarget()
	if not CFG.autoTarget or not Field then
		return
	end
	if isPreviewing() then
		return
	end
	local remote = Remote("Target")
	if not remote then
		return
	end
	local now = os.clock()
	if now - targetGap < CFG.targetGap then
		return
	end
	local want = pickFoe()
	if want == nil then
		return
	end
	if Field.focus == want then
		return
	end
	targetGap = now
	pcall(function()
		remote:FireServer(want)
	end)
end

-- ---------------------------------------------------------------- esp

local ESP_GUI
local ESP_LABELS = {}
local ESP_RING = {}

local function ensureGui()
	if ESP_GUI and ESP_GUI.Parent then
		return ESP_GUI
	end
	local parent = PlayerGui
	if gethui then
		local ok, hidden = pcall(gethui)
		if ok and hidden then
			parent = hidden
		end
	end
	ESP_GUI = Instance.new("ScreenGui")
	ESP_GUI.Name = "APL_OPS_ESP"
	ESP_GUI.ResetOnSpawn = false
	ESP_GUI.IgnoreGuiInset = true
	ESP_GUI.DisplayOrder = 90
	ESP_GUI.Parent = parent
	return ESP_GUI
end

local function wantsEsp(view)
	if not view.root or not view.root.Parent then
		return false
	end
	if view.side == "foe" then
		return CFG.espFoes
	end
	return CFG.espTeam
end

local function ensureLabel(view)
	local root = view.root
	local entry = ESP_LABELS[root]
	if entry and entry.Parent == root then
		return entry
	end
	local frame = Instance.new("Frame")
	frame.Name = "OPS_TAG"
	frame.BackgroundColor3 = Color3.fromRGB(8, 6, 14)
	frame.BackgroundTransparency = 0.25
	frame.BorderSizePixel = 0
	frame.Size = UDim2.fromOffset(112, 30)
	frame.AnchorPoint = Vector2.new(0.5, 1)
	frame.Position = UDim2.new(0.5, 0, 0, -6)
	frame.ZIndex = 30
	frame.Visible = false
	frame.Parent = root

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 4)
	corner.Parent = frame

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(90, 220, 255)
	stroke.Thickness = 1
	stroke.Parent = frame

	local name = Instance.new("TextLabel")
	name.Name = "TagName"
	name.BackgroundTransparency = 1
	name.Size = UDim2.new(1, -4, 0, 13)
	name.Position = UDim2.fromOffset(2, 1)
	name.Font = Enum.Font.Code
	name.TextSize = 10
	name.TextColor3 = Color3.fromRGB(235, 235, 245)
	name.TextXAlignment = Enum.TextXAlignment.Left
	name.ZIndex = 31
	name.Text = ""
	name.Parent = frame

	local info = Instance.new("TextLabel")
	info.Name = "TagInfo"
	info.BackgroundTransparency = 1
	info.Size = UDim2.new(1, -4, 0, 13)
	info.Position = UDim2.fromOffset(2, 14)
	info.Font = Enum.Font.Code
	info.TextSize = 10
	info.TextColor3 = Color3.fromRGB(255, 196, 46)
	info.TextXAlignment = Enum.TextXAlignment.Left
	info.ZIndex = 31
	info.Text = ""
	info.Parent = frame

	ESP_LABELS[root] = frame
	return frame
end

local function ensureRing(view)
	local root = view.root
	local ring = ESP_RING[root]
	if ring and ring.Parent == root then
		return ring
	end
	ring = Instance.new("Frame")
	ring.Name = "OPS_RING"
	ring.BackgroundTransparency = 1
	ring.Size = UDim2.fromScale(1, 1)
	ring.ZIndex = 29
	ring.Visible = false
	ring.Parent = root

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0.5, 0)
	corner.Parent = ring

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(255, 90, 120)
	stroke.Thickness = 2
	stroke.Parent = ring

	ESP_RING[root] = ring
	return ring
end

local function sweepEsp()
	for root, frame in pairs(ESP_LABELS) do
		if not root.Parent then
			frame:Destroy()
			ESP_LABELS[root] = nil
			local ring = ESP_RING[root]
			if ring then
				ring:Destroy()
				ESP_RING[root] = nil
			end
		end
	end

	for _, view in pairs(views()) do
		if wantsEsp(view) then
			local frame = ensureLabel(view)
			local ring = ensureRing(view)
			local focused = Field and Field.focus == view.id
			local pct = math.floor(hpFrac(view) * 100 + 0.5)
			frame.TagName.Text = labelFor(view) .. "  " .. tostring(pct) .. "%"
			frame.TagInfo.Text = string.format("hp %s/%s  en %d", tostring(view.hp or "?"), tostring(view.maxHp or "?"), math.floor(energyOf(view)))
			frame.UIStroke.Color = focused and Color3.fromRGB(255, 196, 46) or (view.boss and Color3.fromRGB(255, 90, 120) or Color3.fromRGB(90, 220, 255))
			frame.Visible = true
			ring.Visible = focused
		else
			local frame = view.root and ESP_LABELS[view.root]
			if frame then
				frame.Visible = false
			end
			local ring = view.root and ESP_RING[view.root]
			if ring then
				ring.Visible = false
			end
		end
	end
end

-- ---------------------------------------------------------------- hud

local HUD, HUD_LABEL, HUD_SUB, LOG_LABEL

local function ensureHud(parent)
	if HUD and HUD.Parent then
		return
	end
	HUD = Instance.new("Frame")
	HUD.Name = "APL_OPS_HUD"
	HUD.BackgroundColor3 = Color3.fromRGB(10, 8, 16)
	HUD.BackgroundTransparency = 0.25
	HUD.BorderSizePixel = 0
	HUD.Size = UDim2.fromOffset(270, 74)
	HUD.Position = UDim2.fromOffset(12, 12)
	HUD.ZIndex = 80
	HUD.Parent = parent

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 6)
	corner.Parent = HUD

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(120, 90, 200)
	stroke.Thickness = 1
	stroke.Parent = HUD

	HUD_LABEL = Instance.new("TextLabel")
	HUD_LABEL.BackgroundTransparency = 1
	HUD_LABEL.Size = UDim2.new(1, -10, 0, 16)
	HUD_LABEL.Position = UDim2.fromOffset(6, 4)
	HUD_LABEL.Font = Enum.Font.Code
	HUD_LABEL.TextSize = 12
	HUD_LABEL.TextColor3 = Color3.fromRGB(235, 235, 245)
	HUD_LABEL.TextXAlignment = Enum.TextXAlignment.Left
	HUD_LABEL.Text = ""
	HUD_LABEL.ZIndex = 81
	HUD_LABEL.Parent = HUD

	HUD_SUB = Instance.new("TextLabel")
	HUD_SUB.BackgroundTransparency = 1
	HUD_SUB.Size = UDim2.new(1, -10, 0, 16)
	HUD_SUB.Position = UDim2.fromOffset(6, 20)
	HUD_SUB.Font = Enum.Font.Code
	HUD_SUB.TextSize = 12
	HUD_SUB.TextColor3 = Color3.fromRGB(255, 196, 46)
	HUD_SUB.TextXAlignment = Enum.TextXAlignment.Left
	HUD_SUB.Text = ""
	HUD_SUB.ZIndex = 81
	HUD_SUB.Parent = HUD

	LOG_LABEL = Instance.new("TextLabel")
	LOG_LABEL.BackgroundTransparency = 1
	LOG_LABEL.Size = UDim2.new(1, -10, 0, 32)
	LOG_LABEL.Position = UDim2.fromOffset(6, 38)
	LOG_LABEL.Font = Enum.Font.Code
	LOG_LABEL.TextSize = 11
	LOG_LABEL.TextColor3 = Color3.fromRGB(150, 200, 235)
	LOG_LABEL.TextXAlignment = Enum.TextXAlignment.Left
	LOG_LABEL.TextYAlignment = Enum.TextYAlignment.Top
	LOG_LABEL.TextWrapped = true
	LOG_LABEL.Text = ""
	LOG_LABEL.ZIndex = 81
	LOG_LABEL.Parent = HUD
end

local function refreshHud()
	if not HUD or not HUD.Parent then
		return
	end
	local teamAlive, foeAlive = 0, 0
	local foePool, foeMax = 0, 0
	for _, view in pairs(views()) do
		if view.alive and view.root and view.root.Parent then
			if view.side == "team" then
				teamAlive = teamAlive + 1
			elseif view.side == "foe" then
				foeAlive = foeAlive + 1
				foePool = foePool + (tonumber(view.hp) or 0)
				foeMax = foeMax + (tonumber(view.maxHp) or 0)
			end
		end
	end
	local poolPct = foeMax > 0 and math.floor(foePool / foeMax * 100 + 0.5) or 0
	HUD_LABEL.Text = string.format("%s  w%d  gems %s", string.upper(BUS.mode), BUS.wave, tostring(BUS.gems))
	HUD_SUB.Text = string.format("team %d  foes %d  pool %d%%  ev %d", teamAlive, foeAlive, poolPct, BUS.events)
	if CFG.busLog then
		local lines = {}
		for index = 1, math.min(3, #BUS.log) do
			lines[index] = BUS.log[index]
		end
		LOG_LABEL.Text = table.concat(lines, "\n")
	else
		LOG_LABEL.Text = "bus tap off  (last: " .. tostring(BUS.lastKey) .. ")"
	end
end

-- ---------------------------------------------------------------- pace + shield

local origCheck, origSkip
local lastPace = -1

local function applyShield()
	if not Sync then
		return
	end
	if CFG.syncShield then
		if origCheck == nil then
			origCheck = Sync.Check
			origSkip = Sync.Skip
		end
		Sync.Check = function()
			return false
		end
		Sync.Skip = function()
			return false
		end
	elseif origCheck ~= nil then
		Sync.Check = origCheck
		Sync.Skip = origSkip
	end
end

local function applyPace()
	if not Clock then
		return
	end
	if CFG.paceOverride then
		if lastPace ~= CFG.paceValue then
			lastPace = CFG.paceValue
			pcall(function()
				Clock.set(CFG.paceValue)
			end)
		end
	elseif lastPace ~= -1 then
		lastPace = -1
		pcall(function()
			Clock.set(Defs and Defs.DefaultSpeed or 1)
		end)
	end
end

-- ---------------------------------------------------------------- summon anim

-- Four intros live in BannerUI.MythicIntro and only the generic mythic branch
-- checks OwnScenes, so a Clock or Emperor roll bypasses it. The predicates are
-- checked first, so both they and the intro bodies get replaced.
local origIntro = nil
local origPredicates = nil
local origFxOpts = nil
local origAutoSkip = nil
local tapThread = nil

-- reveal waits for a tap on a full-screen TextButton overlay: 3 s per card on a
-- single pull, 1.2 s on a multi, 30 s on the bulk result screen. The overlay's
-- Activated handler only fires a BindableEvent, and the wait polls that event,
-- so firing that handler collapses the wait to one frame with no mouse input.
local function overlayButton()
	for _, d in ipairs(PlayerGui:GetDescendants()) do
		if d:IsA("TextButton")
			and d.ZIndex == 60
			and d.AutoButtonColor == false
			and d.Size.X.Scale == 1
			and d.Size.Y.Scale == 1
			and d.BackgroundTransparency < 1 then
			return d
		end
	end
	return nil
end

-- The overlay's Activated handler only does v_u_785:Fire(), so firing that
-- connection in-process collapses the wait without any synthetic mouse input.
-- No real click is ever sent, so the cursor stays the player's.
local function pressOverlay(btn)
	if type(getconnections) == "function" then
		local fired = false
		pcall(function()
			for _, conn in ipairs(getconnections(btn.Activated)) do
				local sent = pcall(function()
					conn:Fire()
				end)
				if not sent then
					sent = pcall(function()
						conn:fire()
					end)
				end
				fired = fired or sent
			end
		end)
		if fired then
			return true
		end
	end
	if type(firesignal) == "function" then
		return pcall(firesignal, btn.Activated)
	end
	return false
end

local function startTap()
	if tapThread then
		return
	end
	tapThread = task.spawn(function()
		while CFG.skipSummonAnim do
			local btn = overlayButton()
			if btn then
				pressOverlay(btn)
			end
			task.wait(0.15)
		end
		tapThread = nil
	end)
end

local function stopTap()
	if tapThread then
		tapThread = nil
	end
end

local function sweepIntroStages()
	pcall(function()
		for _, gui in ipairs(PlayerGui:GetDescendants()) do
			local n = gui.Name
			if n == "EmperorStage" or n == "DivineStage" or n == "ClockStage"
				or n == "MythicSky" or n == "SummonFlash" then
				gui:Destroy()
			end
		end
	end)
end

local function applySummonSkip()
	if not BannerUI then
		return
	end
	if CFG.skipSummonAnim then
		if origIntro == nil then
			origIntro = {
				EmperorIntro = BannerUI.EmperorIntro,
				DivineIntro = BannerUI.DivineIntro,
				ClockIntro = BannerUI.ClockIntro,
				OwnScenes = BannerUI.OwnScenes,
			}
			origPredicates = {
				HasEmperor = BannerUI.HasEmperor,
				HasClock = BannerUI.HasClock,
			}
		end
		-- MythicIntro pcalls each branch and destroys its own stage on error,
		-- so the stubs must succeed quietly rather than throw.
		BannerUI.EmperorIntro = function() end
		BannerUI.DivineIntro = function() end
		BannerUI.ClockIntro = function() end
		BannerUI.HasEmperor = function()
			return false
		end
		BannerUI.HasClock = function()
			return false
		end
		BannerUI.OwnScenes = false

		if FX then
			origFxOpts = origFxOpts or {
				flash = FX.Opts and FX.Opts.flash,
				fx = FX.Opts and FX.Opts.fx,
				shake = FX.Opts and FX.Opts.shake,
				nums = FX.Opts and FX.Opts.nums,
			}
			local opts = { flash = false, fx = 1, shake = false, nums = false }
			if type(FX.SetOpts) == "function" then
				pcall(FX.SetOpts, opts)
			else
				FX.Opts = opts
			end
		end

		-- AutoSkipOn() is evaluated at the DoRoll call site and becomes reveal's third
		-- argument: with it true, sub-mythic cards skip straight to the bulk result
		-- screen and the waits drop (1.2 s instead of 3 s, 1.5 s instead of 30 s).
		local uiTable = uiModule()
		if uiTable and type(uiTable.AutoSkipOn) == "function" then
			if origAutoSkip == nil then
				origAutoSkip = uiTable.AutoSkipOn
			end
			uiTable.AutoSkipOn = function()
				return true
			end
		end

		sweepIntroStages()
		startTap()
	else
		if origIntro ~= nil then
			BannerUI.EmperorIntro = origIntro.EmperorIntro
			BannerUI.DivineIntro = origIntro.DivineIntro
			BannerUI.ClockIntro = origIntro.ClockIntro
			BannerUI.OwnScenes = origIntro.OwnScenes
			origIntro = nil
		end
		if origPredicates ~= nil then
			BannerUI.HasEmperor = origPredicates.HasEmperor
			BannerUI.HasClock = origPredicates.HasClock
			origPredicates = nil
		end
		if FX and origFxOpts ~= nil then
			local opts = {
				flash = origFxOpts.flash ~= false,
				fx = origFxOpts.fx == 1 and 1 or 2,
				shake = origFxOpts.shake ~= false,
				nums = origFxOpts.nums ~= false,
			}
			if type(FX.SetOpts) == "function" then
				pcall(FX.SetOpts, opts)
			else
				FX.Opts = opts
			end
			origFxOpts = nil
		end
		stopTap()
		local uiTable = uiModule()
		if uiTable and origAutoSkip ~= nil then
			uiTable.AutoSkipOn = origAutoSkip
			origAutoSkip = nil
		end
		sweepIntroStages()
	end
end

local function requestServerSpeed()
	local remote = Remote("Setting")
	if not remote then
		return
	end
	local ceiling = Defs and tonumber(Defs.Speeds) or 3
	local value = math.clamp(math.floor(CFG.serverSpeed), 1, math.max(1, ceiling))
	pcall(function()
		remote:FireServer("speed", value)
	end)
end

----------------------------------------------------------------------
-- Window
----------------------------------------------------------------------

local Window = Rayfield:CreateWindow({
    Name = "Scrieopta | Anime Pixel Legends",
    LoadingTitle = "Anime Pixel Legends",
    LoadingSubtitle = "by Scrieopta",
    ConfigurationSaving = {
        Enabled = false,
        FolderName = "Scrieopta",
        FileName = "AnimePixelLegends",
    },
    DisableRayfieldPrompts = true,
    KeySystem = false,
})

local CombatTab = Window:CreateTab("Combat", 4483362458)
local VisualsTab = Window:CreateTab("Visuals", 4483362458)
local SpeedTab = Window:CreateTab("Speed", 4483362458)
local DebugTab = Window:CreateTab("Debug", 4483362458)
local SessionTab = Window:CreateTab("Session", 4483362458)

local function notify(title, content, duration)
    Rayfield:Notify({
        Title = title,
        Content = content,
        Duration = duration or 3,
        Image = 4483362458,
    })
end

local function setHudVisible(value)
    CFG.hud = value and true or false

    if HUD then
        HUD.Visible = CFG.hud
    end
end

----------------------------------------------------------------------
-- Combat tab
----------------------------------------------------------------------

CombatTab:CreateSection("Ultimates")

CombatTab:CreateToggle({
    Name = "Auto Ult",
    CurrentValue = CFG.autoUlt,
    Flag = "autoUlt",
    Callback = function(enabled)
        CFG.autoUlt = enabled
    end,
})

CombatTab:CreateSlider({
    Name = "Ult Granularity",
    Range = { 0.05, 1 },
    Increment = 0.05,
    Suffix = "s",
    CurrentValue = CFG.ultGap,
    Flag = "ultGap",
    Callback = function(value)
        CFG.ultGap = value
    end,
})

CombatTab:CreateParagraph({
    Title = "How the ult fires",
    Content = "Special:FireServer(unitId) is the same call the game's own special button makes at "
        .. "energy >= 100 (Client.UI). The overlay reads energy off Field.views and the `energy` "
        .. "bus key, sends one unit per gap, and never fires for units you do not own. "
        .. "The server still checks the charge, so a premature send is refused, not granted.",
})

CombatTab:CreateSection("Targeting")

CombatTab:CreateToggle({
    Name = "Auto Target",
    CurrentValue = CFG.autoTarget,
    Flag = "autoTarget",
    Callback = function(enabled)
        CFG.autoTarget = enabled
    end,
})

CombatTab:CreateDropdown({
    Name = "Priority",
    Options = { "lowest", "boss", "first" },
    CurrentOption = { CFG.targetMode },
    Flag = "targetMode",
    Callback = function(option)
        local picked = option

        if type(picked) == "table" then
            picked = picked[1]
        end

        if type(picked) == "string" then
            CFG.targetMode = string.lower(picked)
        end
    end,
})

CombatTab:CreateParagraph({
    Title = "Targeting rules",
    Content = "lowest: lowest HP% foe first. boss: boss-tier foes before trash, then lowest HP%. "
        .. "first: first alive foe in Field.views order. Target:FireServer(unitId) is only sent "
        .. "when Field.focus disagrees with the pick, so it never fights your own taps and the "
        .. "server's echoed `target` key keeps the two in step.",
})

----------------------------------------------------------------------
-- Visuals tab
----------------------------------------------------------------------

VisualsTab:CreateSection("Overlay")

VisualsTab:CreateToggle({
    Name = "ESP Foes",
    CurrentValue = CFG.espFoes,
    Flag = "espFoes",
    Callback = function(enabled)
        CFG.espFoes = enabled
    end,
})

VisualsTab:CreateToggle({
    Name = "ESP Team",
    CurrentValue = CFG.espTeam,
    Flag = "espTeam",
    Callback = function(enabled)
        CFG.espTeam = enabled
    end,
})

VisualsTab:CreateToggle({
    Name = "HUD",
    CurrentValue = CFG.hud,
    Flag = "hud",
    Callback = function(enabled)
        setHudVisible(enabled)
    end,
})

VisualsTab:CreateSection("Summon")

VisualsTab:CreateToggle({
    Name = "Skip Summon Animation",
    CurrentValue = CFG.skipSummonAnim,
    Flag = "skipSummonAnim",
    Callback = function(enabled)
        CFG.skipSummonAnim = enabled
        applySummonSkip()
    end,
})

VisualsTab:CreateParagraph({
    Title = "Summon",
    Content = "Forces UI.AutoSkipOn true, which is reveal's own skip argument: sub-mythic cards jump to "
        .. "the bulk result screen and the tap waits drop off 3 s / 30 s. Fires the reveal "
        .. "overlay's own Activated handler so each remaining card clears in one frame without "
        .. "touching your mouse, and stubs BannerUI EmperorIntro / "
        .. "DivineIntro / ClockIntro with OwnScenes off. FX flash and the front layer go off too. "
        .. "Toggling off restores every original function.", 
})

VisualsTab:CreateParagraph({
    Title = "Tags",
    Content = "Unit key, HP%, hp/maxHp and energy, plus a [BOSS] / [ELITE] marker and a gold ring "
        .. "on the focused target. Tags are parented to the unit model, so they follow sprite "
        .. "movement without polling positions. Nothing is drawn for units outside Field.views.",
})

----------------------------------------------------------------------
-- Speed tab
----------------------------------------------------------------------

SpeedTab:CreateSection("Local pacing")

SpeedTab:CreateToggle({
    Name = "Pace Override",
    CurrentValue = CFG.paceOverride,
    Flag = "paceOverride",
    Callback = function(enabled)
        CFG.paceOverride = enabled
        applyPace()
    end,
})

SpeedTab:CreateSlider({
    Name = "Pace Value",
    Range = { 1, Defs and tonumber(Defs.Speeds) or 3 },
    Increment = 1,
    CurrentValue = CFG.paceValue,
    Flag = "paceValue",
    Callback = function(value)
        CFG.paceValue = math.floor(value)
        lastPace = -1
        applyPace()
    end,
})

SpeedTab:CreateParagraph({
    Title = "What local pacing is",
    Content = "Client.Clock.set(n) rescales Clock.k, which the game uses for its own animation and "
        .. "ui pacing. It changes what this client draws, not how fast the server resolves a wave - "
        .. "the ceil is Defs.Speeds (3), and anything above that is clamped by Clock itself.",
})

SpeedTab:CreateSection("Server pacing")

SpeedTab:CreateSlider({
    Name = "Requested Speed",
    Range = { 0, Defs and tonumber(Defs.Speeds) or 3 },
    Increment = 1,
    CurrentValue = CFG.serverSpeed,
    Flag = "serverSpeed",
    Callback = function(value)
        CFG.serverSpeed = math.floor(value)

        if CFG.serverSpeed > 0 then
            requestServerSpeed()
        end
    end,
})

SpeedTab:CreateButton({
    Name = "Re-apply server speed",
    Callback = function()
        if CFG.serverSpeed <= 0 then
            notify("Speed", "Requested speed is 0 - nothing to send", 3)
            return
        end

        requestServerSpeed()
        notify("Speed", "Setting:FireServer(\"speed\", " .. CFG.serverSpeed .. ")", 3)
    end,
})

SpeedTab:CreateParagraph({
    Title = "Server speed is a request",
    Content = "Setting:FireServer(\"speed\", n) is the legitimate speed control the game's own "
        .. "settings menu uses. The server clamps n to its own ceiling and can refuse it outright, "
        .. "so treat this as asking rather than setting.",
})

SpeedTab:CreateSection("Sync")

SpeedTab:CreateToggle({
    Name = "Desync Shield",
    CurrentValue = CFG.syncShield,
    Flag = "syncShield",
    Callback = function(enabled)
        CFG.syncShield = enabled
        applyShield()
    end,
})

SpeedTab:CreateParagraph({
    Title = "What the shield does",
    Content = "Client.Sync.Check / Sync.Skip are the frame-drop guard: past Sync.STALL (1.5s) the "
        .. "client is expected to ask the server for a Resync. The shield stubs both to false so a "
        .. "local hitch cannot force that request mid fight. The built-in Sync.Resync path is left "
        .. "intact for when you turn the shield off.",
})

----------------------------------------------------------------------
-- Debug tab
----------------------------------------------------------------------

local statusParagraph = nil

DebugTab:CreateSection("Battle bus")

DebugTab:CreateToggle({
    Name = "Log Battle Bus",
    CurrentValue = CFG.busLog,
    Flag = "busLog",
    Callback = function(enabled)
        CFG.busLog = enabled

        if not enabled then
            BUS.log = {}
        end
    end,
})

DebugTab:CreateParagraph({
    Title = "Mirrored keys",
    Content = "state, wave, energy, cleared, defeat, attack, hit, die, heal, mend, evolve, summon, "
        .. "unsummon, stats, pet, loot, drop, target, nuked. The ring buffer keeps the last 40 and "
        .. "the HUD shows the newest three, plus the total event count.",
})

DebugTab:CreateSection("Field")

DebugTab:CreateButton({
    Name = "Inspect focused unit",
    Callback = function()
        if not Field then
            notify("Inspect", "Field module unavailable", 4)
            return
        end

        local view = Field.views and Field.views[Field.focus]

        if not view then
            notify("Inspect", "No focused unit", 4)
            return
        end

        print(string.format(
            "[apl] %s id=%s side=%s key=%s hp=%s/%s en=%s boss=%s elite=%s",
            tostring(Field.focus),
            tostring(view.id),
            tostring(view.side),
            tostring(view.key),
            tostring(view.hp),
            tostring(view.maxHp),
            tostring(view.energy),
            tostring(view.boss),
            tostring(view.elite)
        ))

        notify("Inspect", tostring(view.key) .. "  " .. tostring(view.hp) .. "/" .. tostring(view.maxHp), 4)
    end,
})

DebugTab:CreateButton({
    Name = "Dump field",
    Callback = function()
        local count = 0

        for id, view in pairs(views()) do
            count = count + 1

            print(string.format(
                "[apl] %s id=%s side=%s key=%s hp=%s/%s en=%s alive=%s",
                tostring(id),
                tostring(view.id),
                tostring(view.side),
                tostring(view.key),
                tostring(view.hp),
                tostring(view.maxHp),
                tostring(view.energy),
                tostring(view.alive)
            ))
        end

        notify("Field", tostring(count) .. " units in Field.views", 4)
    end,
})

DebugTab:CreateButton({
    Name = "Clear bus log",
    Callback = function()
        BUS.log = {}
        notify("Bus", "log cleared", 2)
    end,
})

DebugTab:CreateSection("Status")

statusParagraph = DebugTab:CreateParagraph({
    Title = "Status",
    Content = "reading...",
})

----------------------------------------------------------------------
-- Session tab
----------------------------------------------------------------------

SessionTab:CreateSection("Game")

SessionTab:CreateParagraph({
    Title = "Identifiers",
    Content = "PlaceId 127888232241302\nUniverseId 10774764208\n\n"
        .. "battle bus: ReplicatedStorage.Remotes.Battle\n"
        .. "ult: ReplicatedStorage.Remotes.Special\n"
        .. "target: ReplicatedStorage.Remotes.Target\n"
        .. "settings: ReplicatedStorage.Remotes.Setting",
})

SessionTab:CreateSection("Modules")

SessionTab:CreateParagraph({
    Title = "Read off the client",
    Content = string.format(
        "Defs %s   Field %s   Clock %s   Sync %s\nClient.UI %s",
        Defs and "ok" or "missing",
        Field and "ok" or "missing",
        Clock and "ok" or "missing",
        Sync and "ok" or "missing",
        ClientFolder:FindFirstChild("UI") and "present (not required)" or "missing"
    ),
})

local heartbeat = nil

local function teardown()
    CFG.autoUlt = false
    CFG.autoTarget = false
    CFG.paceOverride = false
    CFG.syncShield = false
    CFG.skipSummonAnim = false

    pcall(applyPace)
    pcall(applyShield)
    pcall(applySummonSkip)

    if heartbeat then
        pcall(function()
            heartbeat:Disconnect()
        end)
        heartbeat = nil
    end

    if busConn then
        pcall(function()
            busConn:Disconnect()
        end)
        busConn = nil
    end

    -- Tags are parented to the unit models, so the ESP root alone does not take them.
    for root, frame in pairs(ESP_LABELS) do
        pcall(function()
            frame:Destroy()
        end)
        ESP_LABELS[root] = nil
    end

    for root, ring in pairs(ESP_RING) do
        pcall(function()
            ring:Destroy()
        end)
        ESP_RING[root] = nil
    end

    if HUD then
        pcall(function()
            HUD:Destroy()
        end)
        HUD = nil
    end

    if ESP_GUI then
        pcall(function()
            ESP_GUI:Destroy()
        end)
        ESP_GUI = nil
    end

    pcall(function()
        Rayfield:Destroy()
    end)

    if shared.APL and shared.APL.destroy == teardown then
        shared.APL = nil
    end
end

SessionTab:CreateButton({
    Name = "Unload UI",
    Callback = teardown,
})

shared.APL = {
    destroy = teardown,
    config = CFG,
    bus = BUS,
    views = views,
    applyPace = applyPace,
    applyShield = applyShield,
    applySummonSkip = applySummonSkip,
    refreshHud = refreshHud,
    sweepEsp = sweepEsp,
}

----------------------------------------------------------------------
-- Boot
----------------------------------------------------------------------

local function refreshStatus()
    if not statusParagraph then
        return
    end

    local teamAlive, foeAlive = 0, 0

    for _, view in pairs(views()) do
        if view.alive and view.root and view.root.Parent then
            if view.side == "team" then
                teamAlive = teamAlive + 1
            elseif view.side == "foe" then
                foeAlive = foeAlive + 1
            end
        end
    end

    statusParagraph:Set({
        Title = "Status",
        Content = string.format(
            "mode: %s\nwave: %d\ngems: %s\nauto (game): %s\nfocus: %s\n"
                .. "team alive: %d   foes alive: %d\nbus events: %d   last key: %s",
            tostring(BUS.mode),
            BUS.wave,
            tostring(BUS.gems),
            tostring(BUS.auto),
            tostring(Field and Field.focus),
            teamAlive,
            foeAlive,
            BUS.events,
            tostring(BUS.lastKey)
        ),
    })
end

local function boot()
    local gui = ensureGui()

    ensureHud(gui)
    applyShield()
    applyPace()

    local espClock, hudClock = 0, 0

    heartbeat = RunService.Heartbeat:Connect(function()
        local now = os.clock()

        attachBus()
        tryUlt()
        tryTarget()

        if now - espClock >= 0.06 then
            espClock = now

            if CFG.espFoes or CFG.espTeam then
                local ok, err = pcall(sweepEsp)

                if not ok then
                    warn("[apl] esp sweep failed: " .. tostring(err))
                end
            end
        end

        if now - hudClock >= 0.25 then
            hudClock = now

            applyPace()
            refreshHud()
            refreshStatus()
        end
    end)
end

local bootOk, bootErr = pcall(boot)

if not bootOk then
    warn("[apl] boot failed: " .. tostring(bootErr))
end

notify("APL OPS", "Loaded - RightShift toggles the panel", 6)

print("[apl] Anime Pixel Legends hub ready (PlaceId " .. tostring(game.PlaceId) .. ")")
