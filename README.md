# Scrieopta

One loadstring for every game. The router checks which game you are in and runs only that game's script.

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/router.lua"))()
```

## Games

### Saber Simulator

See [`Saber Simulator/`](Saber%20Simulator/) — Auto-Swing + Auto-Sell + Auto-Buy Saber + Auto-Buy DNA for Saber Simulator.

### Throw Food For Animals

See [`Throw Food For Animals/`](Throw%20Food%20For%20Animals/) — Auto perfect throw + Auto Equip Best + Auto Upgrade Base/Bar for Throw Food For Animals.

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Throw%20Food%20For%20Animals/throw_food_auto.lua"))()
```

Remote probe (tests which server remotes accept forged values, results on screen):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Throw%20Food%20For%20Animals/probe_food_remotes.lua"))()
```

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Saber%20Simulator/saber_autofarm_option1.lua"))()
```

### Chicken Farm

See [`Chicken Farm/`](Chicken%20Farm/) — main hub for Chicken Farm (PlaceId 137233438285284): Auto Deposit Eggs, Auto Collect Cash, Auto Walk to Collect, Auto Merge Chickens, Auto Buy Chickens (1/5/25/100/1000) and Auto Upgrade Sell Speed plus an Upgrade Once button. Commands go through `ReplicatedStorage.Paper.Remotes.__remotefunction`.

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/main.lua"))()
```

Developer tools in the same folder: `remote_probe.lua` (logs remote calls), `collect_replay.lua` and `collect_sweep.lua` (Collect Egg id tests), `walk_loop.lua` (standalone waypoint walker).

### Defeat Anime RNG

See [`Defeat Anime RNG/`](Defeat%20Anime%20RNG/) — PlaceId 92606991708989, UniverseId 10552240401. Current tool is a remote logger: every RemoteEvent / RemoteFunction the client fires or receives is listed with its full path and arguments, so the game's command surface can be mapped before anything is automated.

- `<--` outbound, `FireServer` / `InvokeServer`
- `->` inbound, `OnClientEvent`
- LocalPlayer remotes are skipped by default (toggle turns them back on)
- **Print log to console** dumps every captured line for copy-paste

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Defeat%20Anime%20RNG/main.lua"))()
```

## RemoteSpy (any game)

`RemoteSpy.lua` at the repo root — hooks every RemoteEvent / RemoteFunction and streams the calls live to the RemoteSpy Receiver site (Supabase). Works in any game, not just the ones above.

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/RemoteSpy.lua"))()
```

Live feed: https://sidneyy1.github.io/RemoteSpy-Receiver/

## Rayfield UI sample (any game)

`RayfieldSample.lua` at the repo root — Rayfield Gen1 window with a working No Clip toggle, `N` keybind, an Auto Upgrade Team loop for `ReplicatedStorage.Remotes.UpgradeTeam`, config saving and a clean unload. Use it as the skeleton for any UI script.

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/RayfieldSample.lua"))()
```
