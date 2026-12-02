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

See [`Chicken Farm/`](Chicken%20Farm/) — main hub for Chicken Farm (PlaceId 137233438285284): Auto Deposit Eggs, Auto Collect Cash, Auto Walk to Collect, Auto Merge Chickens, Auto Buy Chickens (1/5/25/100/1000), Smart Sell Speed with an Upgrade Once button, and the hitbox expansion test. Commands go through `ReplicatedStorage.Paper.Remotes.__remotefunction`.

Smart Sell Speed keeps processing speed at or above a chosen percentage of the eggs queued for sale. It reads the plot board the game already updates (`Processing.Main.UI.PerSec` / `.Eggs`, and both `Buttons.UpgradeProcess*` buttons for price, gain and the green/red affordability colour), so it needs no `require` of game modules. Buys `+1 level`, or `x10` when the gap is wider than one level's gain and the x10 button is affordable, and stops at the purchase cap. Dry run is on by default.

Direct loadstring (no router):

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/sidneyy1/Scrieopta/main/Chicken%20Farm/main.lua"))()
```

Developer tools in the same folder: `remote_probe.lua` (logs remote calls), `collect_replay.lua` and `collect_sweep.lua` (Collect Egg id tests), `walk_loop.lua` (standalone waypoint walker), `smart_sell.lua` (standalone Smart Sell Speed window, same logic, for running the sell pipeline without the rest of the hub).

### Defeat Anime RNG

See [`Defeat Anime RNG/`](Defeat%20Anime%20RNG/) — PlaceId 92606991708989, UniverseId 10552240401. Two tools in one window:

**Auto Roll** — rolls the stand on a timer and tracks what comes out.

- Rolls through the stand's own `ProximityPrompt` via `fireproximityprompt`. The client never fires a roll remote, which is why RemoteSpy shows nothing when you roll by hand: `ProximityPrompt.Triggered` is handled by the server.
- `ConfirmedRollRequestEvent` is the fallback (that is the "Roll Anyway" button on the mythic warning popup).
- Trigger method dropdown: Auto (prompt, then fallback), Prompt only, Confirmed event only.
- Seconds between rolls, stop after N rolls, roll once, go to roller.
- Pause on uncollected Mythic+ on the stand (same CollectionService check the game's own warning popup uses), and a toggle to force the prompt enabled so the popup never gates the loop.
- Results are read from the `FloatingRollDisplay` tagged model the server spawns: unit name plus its `Rarity` attribute, live counts per rarity, best pull, last pulls list, print to console.
- **Purchase gate**: when a filtered unit is revealed the loop holds, fires that display's own buy prompt, waits for the matching proxy Tool in `UnitInventoryProxies`, then resumes. A purchase that lands up to 2.5 s before the display spawns counts as a match (the server buys before the model is tagged). Timeout slider 3-30 s, default 10, so a refused buy can't stop the farm.

**Auto Buy / Merge** — evolution-only purchase filter plus fuse.

- Filter covers the 18 rollable evolution bases: David, Genos, Baek, Saitama, Johnny (Act 1), Jotaro, Isagi, Jinwoo, Gojo, Goku, Ichigo, Tanjiro, Asta, Luffy, Reze, Maturo, Sasuke, Griffith.
- Accepted mutations: Genius, Seraph, Honored (each is +200% damage and a 3x sell multiplier in `MutationDatabase`).
- **The buying does not use the gamepass.** Auto Buy+ is Roblox gamepass 1947704558 and every per-unit filter row in `AutoRollController` is wrapped in `OwnsAutoBuyGamepass` - without it the rows only open the purchase prompt and the server stores no rules, which is why the game shows no working toggle. The stand does not need it: each reveal model carries its own `ProximityPrompt`, which is the purchase action the tutorial calls `CollectText` (`TutorialClient`, `watchRoll` -> `FindFirstChildWhichIsA("ProximityPrompt", true)` on the reveal). The hub fires that prompt directly, so the buy is a real purchase at no pass cost.
- Mutation discovery is layered because the reveal's mutation is not on a documented attribute: `Mutation` / `MutationName` / `Mut` attributes, then any `TextLabel` / `TextButton` / `TextBox` on the display, then a cache seeded from `RareRollAnnounceEvent` (`playerName, unitName, rarity, mutation, holderName`). Keys are matched longest-first so `Godspeed` can't be read as `Gold`. Whatever was read, and where from, is printed in the Filter state panel.
- **Scan the display on the stand** dumps unit name, its source, `Rarity`, mutation, mutation source, prompt name and every attribute on the model. **Buy the display on the stand right now** fires the prompt with no filter - if that buys the unit, the purchase path is proven and only mutation detection is in question.
- **Accept a match even if the mutation cannot be read** is off by default, since buying an unmutated Secret costs its full price. When it is off, a reveal of an evolution base with no readable mutation prints one line naming the unit instead of failing silently.
- Server-side filter, kept for accounts that do own the pass: `AutoBuyToggleEvent(true)`, `AutoRollAdvancedToggleEvent(true)`, then `AutoRollUnitBuyEvent(unit, true)` and `AutoRollUnitMutationEvent(unit, mutation, enabled)` for all 18 units x all 15 mutations. The server stores each rule as `Buy` plus an `Off` list, so all 15 mutations are named per unit - an empty `Off` list reads as "buy every mutation". **Verify server rules** reads it back with `GetAutoRollPreferencesFunction:InvokeServer()` and re-pushes inverted if all three wanted mutations come back inside `Off`.
- Auto Merge / Star Up: `Info` first (`FuseRequestFunction:InvokeServer(unitId, nil, nil, "Info")`), then star up exactly as `StarUpUIController` does it, `(unitId, 1, true)`, repeating until the unit is maxed or out of free copies. `"LimitBreak"` with a stored copy id pushes past the star cap. Every merge logs unit, star before, star after and copies spent; every pass logs `N units, N merges, N skipped` plus the first refusal reasons. A fuse replaces the proxy Tool, so a vanished tool is skipped, not treated as the end of the pass. Evolution-units-only and skip-locked toggles, merge-once button.

**Performance** — lag relief in two layers, all reversible.

- **Game FPSBoost** button pushes `FPSBoost = true` through `SetSettingRequestFunction`, the same write the game's settings menu does. That setting turns off Bloom, DepthOfField, SunRays and `GlobalShadows`, mutes every world Sound except music, culls `CollectionService("Enemy")` instances and culls other players' bases — see `FPSBoostController`.
- **Local sweep**, for what FPSBoost leaves alone: `ParticleEmitter` / `Beam` / `Trail` / `Fire` / `Smoke` / `Sparkles` disabled, `Light.Brightness` zeroed, every `SurfaceGui` / `BillboardGui` in the world disabled (`LayerCollector`), `Decal` / `Texture` and `BasePart.Transparency` set to 1 for map decoration (`MapDecoration`, `MapAssets`) and for every base that is not yours.
- Nothing is destroyed or re-parented. Every original value is stashed; each toggle restores everything first and re-applies the layers that are still on, so layers can't half-restore each other. Your own base and character are never touched.
- Streamed-in content inherits the current state through `workspace.DescendantAdded`, checked by walking ancestors rather than rescanning the map.
- **Executor-only**: `settings().Rendering.QualityLevel = Level01` and `setfpscap(240)`, both guarded - if the injector doesn't expose them the toggle just reports it.
- **Session** panel: live FPS, ping, the game's own `FPSBoost` value, and how many effects / GUIs / parts are hidden.
- Unloading the UI restores the local sweep.

**Remotes** — every RemoteEvent / RemoteFunction the client touches, full path and arguments.

- `<--` outbound, `FireServer` / `InvokeServer`
- `->` inbound, `OnClientEvent`
- LocalPlayer remotes are skipped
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
