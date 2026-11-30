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

See [`Chicken Farm/`](Chicken%20Farm/) — Auto Deposit Eggs + Auto Collect Cash for Chicken Farm (PlaceId 137233438285284). Both loops call `ReplicatedStorage.Paper.Remotes.__remotefunction`.

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/chicken_farm_auto.lua"))()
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
