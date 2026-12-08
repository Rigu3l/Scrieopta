--[[
	Anime Pixel Legends - client ops overlay
	UI: Rayfield (sirius-menu) | Target: Roblox client (executor local script)

	Wiring map, straight off the crate:
	  Battle bus      -> ReplicatedStorage.Remotes.Battle :OnClientEvent(key, payload)
	                     keys mirrored: state, wave, energy, cleared, defeat, loot, drop,
	                     attack, hit, die, summon, unsummon, stats, pet, secret, nuked
	  State blob      -> payload from `state` / `Data` (wave, best, gems, auto, mode flags)
	  Field.views     -> live unit table {id, side, key, hp, maxHp, energy, alive, boss, elite, root}
	  Field.focus     -> current target id (server echoes it back through `target`)
	  Remote Special  -> FireServer(unitId) fires that unit's ultimate; server gates on energy >= 100
	  Remote Target   -> FireServer(unitId | nil) sets / clears focus
	  Remote Setting  -> FireServer("speed", n) | ("auto", bool) | ("hold", bool)
	  Client.Sync     -> Check()/Skip() frame-drop guard; neutralised by the desync shield
	  Client.Clock    -> set(n) rescales local animation pacing (visual only)

	Nothing here grants currency, rolls, gear or damage. Those are server-side and not in the dump.
--]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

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

-- ---------------------------------------------------------------- rayfield

local RAYFIELD_SOURCE = "https://raw.githubusercontent.com/sirius-menu/rayfield/main/source.lua"

local Rayfield = nil
do
	local ok, lib = pcall(function()
		return loadstring(game:HttpGet(RAYFIELD_SOURCE))()
	end)
	if ok and type(lib) == "table" then
		Rayfield = lib
	else
		warn("[OPS] Rayfield not loaded (" .. tostring(lib) .. ") - falling back to F1-F6 toggles")
	end
end

local WINDOW = nil

local function notify(title, content, duration)
	if not Rayfield then
		return
	end
	pcall(function()
		Rayfield:Notify({
			Title = title,
			Content = content,
			Duration = duration or 5,
			Image = 4483362458,
		})
	end)
end

local function setHudVisible(value)
	CFG.hud = value and true or false
	if HUD then
		HUD.Visible = CFG.hud
	end
end

local function buildRayfield()
	if not Rayfield then
		return
	end

	WINDOW = Rayfield:CreateWindow({
		Name = "APL OPS",
		Icon = 0,
		LoadingTitle = "APL OPS",
		LoadingSubtitle = "client overlay - Anime Pixel Legends",
		Theme = "Default",
		ToggleUIKeybind = Enum.KeyCode.RightShift,
		ConfigurationSaving = {
			Enabled = true,
			FolderName = "PixelAnimeLegends",
			FileName = "ops",
		},
		Discord = {
			Enabled = false,
			Invite = "",
			RememberJoins = false,
		},
	})

	local combat = WINDOW:CreateTab("Combat", 4483362458)

	combat:CreateSection("Ultimates")
	combat:CreateToggle({
		Name = "Auto Ult",
		CurrentValue = CFG.autoUlt,
		Flag = "AutoUlt",
		Callback = function(value)
			CFG.autoUlt = value and true or false
		end,
	})
	combat:CreateSlider({
		Name = "Ult Granularity",
		Range = { 0.05, 1 },
		Increment = 0.05,
		Suffix = "s",
		CurrentValue = CFG.ultGap,
		Flag = "UltGap",
		Callback = function(value)
			CFG.ultGap = tonumber(value) or 0.2
		end,
	})

	combat:CreateSection("Targeting")
	combat:CreateToggle({
		Name = "Auto Target",
		CurrentValue = CFG.autoTarget,
		Flag = "AutoTarget",
		Callback = function(value)
			CFG.autoTarget = value and true or false
		end,
	})
	combat:CreateDropdown({
		Name = "Priority",
		Options = { "lowest", "boss", "first" },
		CurrentOption = { CFG.targetMode },
		Flag = "TargetMode",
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
	combat:CreateParagraph({
		Title = "Targeting rules",
		Content = "lowest = lowest HP% foe first; boss = boss-tier foes before trash; first = first alive in view order. The overlay only sends Target:FireServer when Field.focus disagrees, so it will not fight your own taps.",
	})

	local visuals = WINDOW:CreateTab("Visuals", 4370783638)

	visuals:CreateSection("Overlay")
	visuals:CreateToggle({
		Name = "ESP Foes",
		CurrentValue = CFG.espFoes,
		Flag = "EspFoes",
		Callback = function(value)
			CFG.espFoes = value and true or false
		end,
	})
	visuals:CreateToggle({
		Name = "ESP Team",
		CurrentValue = CFG.espTeam,
		Flag = "EspTeam",
		Callback = function(value)
			CFG.espTeam = value and true or false
		end,
	})
	visuals:CreateToggle({
		Name = "HUD",
		CurrentValue = CFG.hud,
		Flag = "Hud",
		Callback = function(value)
			setHudVisible(value)
		end,
	})
	visuals:CreateParagraph({
		Title = "Tag contents",
		Content = "Unit key, HP%, hp/maxHp, energy, [BOSS] or [ELITE], plus a gold ring on the focused target. Tags parent to the unit root, so they track sprite movement with zero polling cost.",
	})

	local speed = WINDOW:CreateTab("Speed", 4370783638)

	speed:CreateSection("Local pacing")
	speed:CreateToggle({
		Name = "Pace Override",
		CurrentValue = CFG.paceOverride,
		Flag = "PaceOverride",
		Callback = function(value)
			CFG.paceOverride = value and true or false
			applyPace()
		end,
	})
	speed:CreateSlider({
		Name = "Pace Value",
		Range = { 1, Defs and tonumber(Defs.Speeds) or 3 },
		Increment = 1,
		CurrentValue = CFG.paceValue,
		Flag = "PaceValue",
		Callback = function(value)
			CFG.paceValue = math.floor(tonumber(value) or 3)
			lastPace = -1
			applyPace()
		end,
	})

	speed:CreateSection("Server pacing")
	speed:CreateSlider({
		Name = "Requested Speed",
		Range = { 0, Defs and tonumber(Defs.Speeds) or 3 },
		Increment = 1,
		CurrentValue = CFG.serverSpeed,
		Flag = "ServerSpeed",
		Callback = function(value)
			CFG.serverSpeed = math.floor(tonumber(value) or 0)
			if CFG.serverSpeed > 0 then
				requestServerSpeed()
			end
		end,
	})
	speed:CreateButton({
		Name = "Re-apply server speed",
		Callback = function()
			if CFG.serverSpeed > 0 then
				requestServerSpeed()
				notify("Speed", "Sent speed " .. tostring(CFG.serverSpeed) .. " to the server", 3)
			end
		end,
	})

	speed:CreateSection("Sync")
	speed:CreateToggle({
		Name = "Desync Shield",
		CurrentValue = CFG.syncShield,
		Flag = "SyncShield",
		Callback = function(value)
			CFG.syncShield = value and true or false
			applyShield()
		end,
	})
	speed:CreateParagraph({
		Title = "What pacing does",
		Content = "Pace override reseeds Client.Clock.k, which rescales local animation and wait() pacing only. Requested Speed is the legitimate Setting remote and the server clamps it to Defs.MaxSpeed. Desync Shield stubs Client.Sync.Check/Skip so the 1.5s stall guard cannot force a Resync mid-fight.",
	})

	local debug = WINDOW:CreateTab("Debug", 4483362458)

	debug:CreateSection("Bus")
	debug:CreateToggle({
		Name = "Log Battle Bus",
		CurrentValue = CFG.busLog,
		Flag = "BusLog",
		Callback = function(value)
			CFG.busLog = value and true or false
			if not CFG.busLog then
				BUS.log = {}
			end
		end,
	})
	debug:CreateButton({
		Name = "Inspect focused unit",
		Callback = function()
			if not Field then
				notify("Inspect", "Field module unavailable", 4)
				return
			end
			local view = Field.views and Field.views[Field.focus]
			if view then
				print(string.format("[OPS] %s id=%s side=%s hp=%s/%s en=%s boss=%s", tostring(view.key), tostring(view.id), tostring(view.side), tostring(view.hp), tostring(view.maxHp), tostring(view.energy), tostring(view.boss)))
				notify("Inspect", tostring(view.key) .. "  " .. tostring(view.hp) .. "/" .. tostring(view.maxHp), 4)
			else
				notify("Inspect", "No focused unit", 4)
			end
		end,
	})
	debug:CreateButton({
		Name = "Dump field",
		Callback = function()
			local count = 0
			for id, view in pairs(views()) do
				count = count + 1
				print(string.format("[OPS] %s id=%s side=%s key=%s hp=%s/%s en=%s alive=%s", tostring(id), tostring(view.id), tostring(view.side), tostring(view.key), tostring(view.hp), tostring(view.maxHp), tostring(view.energy), tostring(view.alive)))
			end
			notify("Field", tostring(count) .. " units in Field.views", 4)
		end,
	})
	debug:CreateParagraph({
		Title = "Mirrored keys",
		Content = "state, wave, energy, cleared, defeat, attack, hit, die, summon, unsummon, stats, pet, loot, drop, target. Event counter and the last 3 keys live on the HUD.",
	})

	notify("APL OPS", "Loaded - RightShift toggles the panel", 6)
end

function OPS.refreshLog()
	if CFG.busLog then
		refreshHud()
	end
end

-- ---------------------------------------------------------------- fallback keys
-- Only bound when Rayfield is unavailable, so the panel stays the single source of truth.

if not Rayfield then
	UserInputService.InputBegan:Connect(function(input, processed)
		if processed then
			return
		end
		local key = input.KeyCode
		if key == Enum.KeyCode.F1 then
			CFG.autoUlt = not CFG.autoUlt
			notify("Auto Ult", tostring(CFG.autoUlt), 2)
		elseif key == Enum.KeyCode.F2 then
			CFG.autoTarget = not CFG.autoTarget
		elseif key == Enum.KeyCode.F3 then
			CFG.espFoes = not CFG.espFoes
		elseif key == Enum.KeyCode.F4 then
			CFG.paceOverride = not CFG.paceOverride
			applyPace()
		elseif key == Enum.KeyCode.F5 then
			CFG.syncShield = not CFG.syncShield
			applyShield()
		elseif key == Enum.KeyCode.F6 then
			setHudVisible(not CFG.hud)
		end
	end)
end

-- ---------------------------------------------------------------- boot

local function boot()
	ensureGui()
	ensureHud(ESP_GUI)
	buildRayfield()
	applyShield()

	local espClock, hudClock = 0, 0

	RunService.Heartbeat:Connect(function()
		local now = os.clock()

		attachBus()
		tryUlt()
		tryTarget()

		if now - espClock >= 0.06 then
			espClock = now
			if CFG.espFoes or CFG.espTeam then
				local ok, err = pcall(sweepEsp)
				if not ok then
					warn("[OPS] esp: " .. tostring(err))
				end
			end
		end

		if now - hudClock >= 0.25 then
			hudClock = now
			applyPace()
			refreshHud()
		end
	end)
end

local ok, err = pcall(boot)
if not ok then
	warn("[OPS] boot failed: " .. tostring(err))
end
print("[OPS] Anime Pixel Legends overlay ready - RightShift opens the panel")
