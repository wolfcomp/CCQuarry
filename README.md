# CCQuarry

Multi-turtle quarry for CC: Tweaked on Minecraft 1.21.1. One hub computer plans and schedules
any number of mining turtles over cuboid regions in several dimensions. Turtles unload and
refuel in place with two EnderStorage ender chests. See [docs/DESIGN.md](docs/DESIGN.md).

## Install

Each computer needs an ender modem. Run the installer from the repository on every computer:

```
wget run https://raw.githubusercontent.com/wolfcomp/CCQuarry/master/install.lua hub
wget run https://raw.githubusercontent.com/wolfcomp/CCQuarry/master/install.lua anchor <site> <x> <y> <z> [dim]
wget run https://raw.githubusercontent.com/wolfcomp/CCQuarry/master/install.lua turtle
wget run https://raw.githubusercontent.com/wolfcomp/CCQuarry/master/install.lua viewer
```

1. Install the hub first. It needs an advanced monitor for the touch UI.
2. On the hub, add a site and a region, then list the chunks to force-load:
   `quarry site add ow-north minecraft:overworld`,
   `quarry region add ow-north 96 70 -208 159 -60 -145 north-pit 1`,
   `quarry chunks ow-north`.
   The chunk budget of a site (default 30) only sets when the hub warns about the chunk count.
   Set it to your FTB Chunks force-load limit: `quarry site add <site> <dim> [travelBase] [chunkBudget]`
   when you add the site, or `quarry site budget <site> <chunks>` at any time later.
3. Install 4 or more anchors per site, high up and not in one plane.
4. Put the output ender chest in slot 15 and the fuel ender chest in slot 16 of each turtle,
   place it in a claimed chunk of its site, then install it.

Ores that drop only for a real player: `quarry ores add allthemodium:*_ore` makes turtles leave
matching blocks in place and send their positions to the hub. `quarry ores found` lists the
positions; `quarry ores clear <site>` removes them from the list after you mine them.

Type `help` at the `quarry>` prompt on the hub for all commands. `quarry update` updates the hub
from git and then pushes the same commit to every other computer.

To use a fork, run `update url <repository url> [branch]` before the first update.

## Layout

- `src/common`: protocol, geometry, dimension limits, persistence, config, logging, client.
- `src/hub`: plan, scheduler, site liveness, registry, monitor UI, terminal commands.
- `src/turtle`: state machine, locate, navigation, miner, service, network.
- `src/anchor`, `src/viewer`: anchor and pocket viewer programs.
- `update.lua`, `install.lua`: updater and installer.

## Tests

The tests run on desktop Lua 5.2 (the same language level as CC: Tweaked), from the
repository root:

```
lua tests/run.lua         unit tests of plan, scheduler, sites, registry, proto, geom, dims
lua tests/sim.lua         end-to-end run in a CC emulator: 2 dimensions, 4 turtles, reboots
lua tests/sim_update.lua  install, update push, catch-up, refused commit and rollback
```

The emulator in `tests/sim/cc.lua` covers only what CCQuarry uses. The checks of section 13.3
of the design (mod behaviour) still need a test world on the target modpack.
