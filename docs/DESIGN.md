# CCQuarry: Multi-Turtle Quarry Design

Status: Draft, 2026-11-30 (revision 5: the document is aligned with the code in the repository. Where the two differed, the code wins)
Target: Minecraft 1.21.1, CC: Tweaked 1.120.2, EnderStorage, FTB Chunks

## 1. Summary

CCQuarry mines user-specified cuboids with any number of mining turtles, in any number of dimensions. A single hub computer owns the plan: it groups regions into per-dimension sites, divides each region into work units, leases units to turtles in the same dimension, and shows live status on a monitor. Turtles are workers: they find out where they are (position and dimension), request work, mine it and report progress.

Each turtle carries two EnderStorage ender chests: one to unload into and one to take fuel from. So a turtle services itself inside its own sector and only travels when it changes sector. Items from every dimension arrive in the main storage through the ender chest frequency. Docks are a fallback for turtles without ender chests and the pickup point for dimension moves.

Turtles can join or leave at any time, and the operator can move turtles between dimensions. The plan does not depend on the turtle count, so adding a turtle to a site only makes that site faster.

### 1.1 Goals

- Mine one or more axis-aligned cuboids, each given by two world-coordinate corners and a dimension.
- Run sites in several dimensions at once (Overworld, End, modded dimensions) from one hub.
- Scale from 1 to 32 turtles in total with no change to the plan.
- No two turtles ever dig in the same work unit, and turtles never dig each other.
- Schedule each turtle only onto work in the dimension it is in, and tell the operator when moving turtles between dimensions would finish the job sooner.
- Deliver mined items from every dimension to one storage through EnderStorage.
- Survive turtle reboots, chunk unloads, whole-dimension unloads, server restarts and hub restarts, and resume with no lost or duplicated work.
- Monitor everything from the hub: progress per site and region, per-turtle state, fuel, inventory, faults, chunk-loading coverage.
- Control the fleet from the hub: pause, resume, recall, move to another site, abort, update code.

### 1.2 Non-goals

- Turtles that travel through portals by themselves. A turtle move is a block move, not an entity move, and the modpack has no mod that changes this. Moving a turtle to another dimension is an operator step (section 4.5).
- Special handling for the Nether (bedrock roof, lava seas). The Nether can be used as a plain configured dimension (4.3), but nothing in the design is tuned for it.
- Non-cuboid regions. A region is always one cuboid, which keeps sectors, bands and scheduling simple. A site can hold several cuboids.
- Fleets above 32 turtles.
- Storage management after items reach the receiving ender chest at the base.
- Crafting or placing new turtles automatically.
- Multiple independent quarries on one hub (the protocol carries a quarry name, so this can come later). One quarry can hold many sites and regions.
- Strong security. Rednet messages can be spoofed; we add an id whitelist and a shared key, not cryptography.

## 2. World requirements

Every requirement marked "per site" must be met in each dimension that has a site.

| Requirement | Scope | Why | Notes |
| --- | --- | --- | --- |
| Ender modems on hub, turtles and anchors | All | Wireless modems do not cross dimensions; ender modems do | |
| Anchor computers (4+), running the anchor program (`src/anchor/main.lua`) | Per site | GPS position, dimension detection and site liveness (section 4.2) | They replace `gps host`; place them high, not coplanar. The site page of the monitor warns when a site has fewer than 4 |
| FTB Chunks force-loaded claims over region, lanes, docks and anchors | Per site | Turtles in unloaded chunks stop. A dimension with no player and no force-load unloads completely | Section 4.7; `quarry chunks <site>` lists the chunks to claim |
| FTB Chunks force-loaded claim for the hub | Hub dimension | The hub must run for scheduling | |
| FTB Chunks team setting that allows fake players | Per site | Turtles dig and place blocks as a fake player; claim protection can block them | Section 4.7 |
| Mining turtles with a pickaxe and an ender modem | All | Dig + talk | Advanced turtles have a larger fuel limit (100000 vs 20000) |
| 2 EnderStorage ender chests per turtle | All | Unload and refuel in place (section 8) | Slot 15: output frequency. Slot 16: fuel frequency |
| 2 receiving ender chests at the base | Hub dimension | One on the output frequency drained into storage; one on the fuel frequency kept stocked | Fuel: coal blocks or charcoal |
| Advanced computer + advanced monitor at the hub | Hub | Colour map and touch controls | A normal monitor works in monochrome |
| Docks (optional) | Per site | Fallback service and pickup point for dimension moves | Section 8.3 |
| CC: Tweaked HTTP API, with access to `raw.githubusercontent.com` and `api.github.com` | All | Code installs and updates come from git (12.4) | Server config `http.enabled` and `http.rules`; on by default |

## 3. Architecture

```mermaid
flowchart LR
    subgraph OW["Overworld"]
        HUB["Hub computer<br/>scheduler, registry, UI"]
        MON["Advanced monitor"]
        STORE["Main storage<br/>receiving ender chests"]
        HUB --- MON
        subgraph S1["Site ow-north"]
            A1[("Anchors x4<br/>GPS + dimension probe")]
            D1["Docks<br/>fallback, pickup"]
            T1["Turtles"]
        end
    end
    subgraph EN["The End"]
        subgraph S2["Site end-1"]
            A2[("Anchors x4<br/>GPS + dimension probe")]
            D2["Docks<br/>fallback, pickup"]
            T2["Turtles"]
        end
    end
    POCKET["Pocket computer<br/>optional read-only viewer"]

    T1 <-->|"rednet: ccquarry"| HUB
    T2 <-->|"rednet: ccquarry, ender modem"| HUB
    A1 -->|"anchor heartbeat"| HUB
    A2 -->|"anchor heartbeat"| HUB
    T1 -.->|"gps + probe"| A1
    T2 -.->|"gps + probe"| A2
    T1 ==>|"items and fuel, ender chest frequency"| STORE
    T2 ==>|"items and fuel, ender chest frequency"| STORE
    T1 -.->|"fallback"| D1
    T2 -.->|"fallback"| D2
    HUB -->|"rednet: ccquarry.view, snapshots"| POCKET
    POCKET -->|"rednet: ccquarry, VIEW_HELLO and OP"| HUB
```

### 3.1 Roles

- **Hub** (one per quarry, in any dimension). Authoritative for sites, regions, the unit plan, unit leases, dock leases and fleet commands. Persists all of this to disk. Drives the monitor. Does not move.
- **Anchor** (4 or more per site). A stationary computer that answers GPS pings, answers dimension probes, and sends a heartbeat to the hub so the hub knows the site's dimension is loaded.
- **Turtle** (any number up to 32). Authoritative for its own pose (dimension, position, facing) and its progress inside the unit it holds. Persists both to disk. Never takes new work without the hub, but finishes a held unit if the hub goes quiet.
- **Viewer** (optional). Pocket or desktop computer that shows the hub snapshots. Read-only unless given the operator key: with the key it can pause, resume and recall the whole fleet (`OP`, 9.3).

### 3.2 Why a central hub

A decentralized design (turtles negotiating claims among themselves) needs consensus over an unreliable broadcast medium, which is hard to get right in Lua on rednet. Across dimensions it gets worse, because whole groups of turtles freeze together when a dimension unloads. A central hub gives one place to read state, one place to persist the plan, and one place that sees every dimension. Its failure mode is soft: turtles keep mining their current unit and wait for the hub before taking the next one.

## 4. Dimensions and sites

### 4.1 Model

```
Quarry
 +-- Site  (one dimension, one set of travel lanes, optional docks)
      +-- Region  (one cuboid, priority)
           +-- Sector x Band = work unit
```

- A **site** is a group of regions in one dimension that share travel lanes and docks. A dimension can have several sites (for example two pits far apart in the Overworld), but a site never spans dimensions.
- A **region** is one cuboid inside one site, with a priority (lower number first).
- Dimensions are named by their resource id: `minecraft:overworld`, `minecraft:the_end`, or a modded id.
- Site and region names may only use letters, digits, `_`, `-` and `.`, because they are parts of unit ids (5.2).
- Every turtle belongs to at most one site at a time. The hub picks it on `HELLO`: the site in the turtle's dimension whose regions are nearest. The turtle keeps that site until it changes dimension or the operator moves it.

### 4.2 Dimension detection

CC: Tweaked has no API that returns the current dimension, and coordinates alone cannot tell one dimension from another. CCQuarry uses a property of ender modems: the `modem_message` event gives the sender's distance for a message from the same dimension, and `nil` for a message from another dimension.

1. The turtle opens the reply channel (probe channel + 1) and transmits `DIM_PROBE` with the quarry name, the key and a random nonce on the probe channel (default 6470, set in `turtle.cfg` and `anchor.cfg`).
2. Every anchor of the quarry in every dimension hears it (ender modem) and replies with `{nonce, dim, site, pos}`. An anchor ignores probes with another quarry name or key, and does not reply while it does not know its dimension.
3. The turtle waits 2 s and keeps only replies that match the nonce and have a numeric distance. Those come from its own dimension.
4. If the kept replies name exactly one `dim`, that is the turtle's dimension. If they name more than one, the turtle logs a warning and probes again. After 5 tries with no result, the dimension is `unverified`.
5. With an `unverified` dimension (or no GPS fix), the turtle stays in `LOCATE`. It registers with the dimension from its state file and `dimVerified = false`, so the operator sees it on the monitor. It reports `NO_ANCHOR` (or `NO_GPS`) and tries again every 30 s. It never digs in this state.

The probe uses the raw modem API, not rednet, because `rednet_message` events do not carry the distance.

An anchor gets its dimension in one of two ways. The operator can give it at install time (`install anchor <site> <x> <y> <z> [dim]`). If not, the anchor takes the dimension of its site from the hub's reply to `ANCHOR_HELLO` and keeps it in the `ccquarry.anchor_dim` setting. The hub refuses an anchor whose given dimension differs from the dimension of its site.

The same anchors also run a GPS host loop (reply to `PING` on `gps.CHANNEL_GPS` with their position), so stock `gps.locate()` works. GPS replies from other dimensions also arrive with no distance, so they cannot be used to compute a position. This is why each site needs its own 4 anchors.

The `nil` distance behaviour must be confirmed on CC: Tweaked 1.120.2 before milestone 3 is built on it (section 13.3).

### 4.3 Per-dimension limits

The hub validates every region and its travel lanes against the limits of its dimension. The defaults below are built in for Minecraft 1.21.1; the config can change them or add other dimensions.

| Dimension | Floor (lowest y mined) | Ceiling (highest y used, lanes included) | Notes |
| --- | --- | --- | --- |
| `minecraft:overworld` | -64 | 319 | The bottom bands are mined around the bedrock (section 6.4) |
| `minecraft:the_end` | 0 | 255 | Void below the islands. Empty cells cost moves only |
| `allthemodium:mining` | -64 | 319 | Built in for the modpack's mining dimension |
| Any other dimension | from config | from config | The hub refuses a region in a dimension with no limits in the config. `quarry site add` warns about it |

The hub clamps the y range of a region to the limits. It does not change x and z. A region with no y left after the clamp is refused. A region whose lanes (T to T+4, section 7.1) do not fit under the ceiling is refused with an explicit message.

### 4.4 Site liveness

When nobody is in a dimension and nothing force-loads it, every turtle and anchor there stops at the same moment. Without special handling, all their leases would expire, and the hub would only find out when the turtles come back and get revoked. So the hub tracks a state per site:

| Site state | Condition | Effect |
| --- | --- | --- |
| `LIVE` | Any anchor or turtle of the site heard in the last `siteSuspendAfter` seconds (default 30) | Lease clocks run |
| `SUSPENDED` | A `LIVE` site with nothing heard for `siteSuspendAfter` seconds | Lease clocks stop. No lease of the site expires. The monitor shows the site as unloaded |
| `UNKNOWN` | Hub just booted and has not heard the site yet | Same as `SUSPENDED`. The site goes straight to `LIVE` when it is heard |

The messages that count as "heard" are `HELLO`, `HEARTBEAT`, `REQUEST_WORK`, `PROGRESS`, `UNIT_DONE`, `ANCHOR_HELLO` and `ANCHOR_BEAT`.

Lease timeouts are therefore counted in **live seconds** of the site, not wall-clock seconds. An End site whose force-load stops overnight resumes in the morning with every lease intact. The same live clock drives dock leases and turtle liveness (9.4). A turtle with no site counts wall-clock seconds. The hub tick adds at most 5 s per tick, so a hub that was frozen does not expire everything at once.

### 4.5 Moving a turtle to another dimension

Turtles cannot use portals, but a turtle item keeps its computer id, label, files, fuel and upgrades when broken and placed again. Its inventory drops on the ground, so the turtle empties its mining slots into the output ender chest first. It keeps its two ender chests in slots 15 and 16, because those drop with the turtle and the operator puts them back after placing it.

```mermaid
sequenceDiagram
    participant Op as Operator
    participant Hub
    participant T as Turtle 7
    participant AE as End anchors
    Op->>Hub: quarry move 7 end-1
    Hub->>T: CMD move, site end-1, dim the_end
    T->>T: finish cell, save cursor
    T->>T: unload and refuel to 2000 with the ender chests
    T->>T: climb to the Park layer
    T->>Hub: RELEASE unit, cursor, reason move
    T->>Hub: DOCK_REQUEST
    Hub->>T: DOCK_GRANT dock 1
    T->>T: go to dock 1, the pickup point
    T->>Hub: HEARTBEAT, state PICKUP
    Hub-->>Op: monitor shows turtle 7 in PICKUP
    Op->>T: break, carry through portal, place near end-1
    Op->>T: put ender chests back in slots 15 and 16
    T->>AE: DIM_PROBE
    AE-->>T: DIM_REPLY the_end
    T->>Hub: HELLO, dim the_end
    Hub->>T: WELCOME, site end-1
```

The hub records the target site in the turtle record (`moveTarget`). On the next verified `HELLO` from the target dimension, the hub gives the turtle that site and counts one dimension move. `quarry move` refuses a turtle that is already in the target site.

The pickup point is the site's first dock. The turtle leases that dock like any dock visit (8.3) and keeps the lease while it waits, so a dock-only turtle never runs into it. A turtle without ender chests also unloads and refuels at that dock. When the site has no docks, the turtle waits in the Park layer above the shaft of its last sector. A turtle in `PICKUP` holds no unit. Its `HELLO` from the new site frees the dock lease in the old site.

`quarry resume` sends a turtle in `PICKUP` back to `IDLE` in its old site, which cancels the move on the turtle. A turtle that reboots in `PICKUP` at another position in the same dimension also goes back to `IDLE`.

If the operator places the turtle in a dimension with no site, the hub replies `WELCOME` with no site and `reason = "no_site_in_dimension"`. The turtle parks where it is and sends `HELLO` again every 60 s, so a site that the operator adds later picks it up.

If a turtle is moved without `quarry move` (picked up while working), it boots in a new dimension with a held unit in its state file. Section 10.5 covers that case.

### 4.6 Cross-site rebalancing

The hub cannot move turtles, but it can tell the operator when a move pays off. Every minute it takes a sample per site (live time, blocks mined, working turtles) and keeps the last 16 samples. From these it computes, per site:

- `remaining` = blocks left in all regions of the site,
- `rate` = blocks per live minute per turtle over the last 15 minutes. A site with less than 30 s of history uses the fleet average (the mean of the site rates that exist),
- `turtles` = working turtles of the site: not `LOST`, not in `PICKUP` and not in `FAULT`,
- `eta` = remaining / (rate x turtles), or infinite when work is left and no turtle can do it.

The hint needs at least two sites that are not finished. The target is the site with the highest `eta` and work left. For each other site with turtles, the hub computes the largest `eta` after it moves one turtle from that site to the target. A move counts when it lowers the largest `eta` by more than 10% (or makes an infinite `eta` finite). Among the moves that count, a site with idle turtles (`IDLE` or `PARK`) comes first, then the largest gain. The hub shows one hint: `Move 1 turtle: ow-north -> end-1 (ETA 9h40m -> 7h05m)`.

The operator accepts it with `quarry move` or with the `[OK]` button on the hint. The button moves an idle turtle of the source site, or its first turtle when none is idle. The hub never acts on a hint by itself, because the move needs a person.

### 4.7 Chunk loading with FTB Chunks

FTB Chunks keeps chunks loaded through force-loaded claims. Claims are per dimension, so every site needs its own claims.

**What must be force-loaded per site:**

- every chunk that the footprint of a region touches,
- every chunk that a lane route crosses between two route ends. The route ends are the regions and the docks. For each pair, the hub adds the X strip at the z range of the first end and the Z strip at the x range of the second end, because routes go along X first and then along Z (7.1),
- the chunks of the anchors (from their `ANCHOR_HELLO` positions) and of the docks.

`quarry chunks <site>` prints this list as chunk coordinates (`floor(x / 16), floor(z / 16)`) with a total, so the operator can claim them in the FTB Chunks map. The hub also runs this check on `quarry region add` and warns when the total is above `chunkBudget` (per site, default 30). The budget is only a warning threshold. Set it to the FTB Chunks force-load limit with `quarry site add <site> <dim> [travelBase] [chunkBudget]` or later with `quarry site budget <site> <chunks>`.

**Routes stay inside the list:** the scheduler only offers a sector when the route from the turtle to the sector entry stays inside the listed chunks (5.3). A turtle outside the list gets `NO_WORK{reason = "outside_claims", enter}`. `enter` is the nearest cell of the nearest region that is not a sector shaft and not a cell where another turtle waits or enters. The turtle travels to that cell on the Park layer and asks again.

**Keep the count low:** align regions to chunk borders. A 64x64 region on chunk borders touches 16 chunks; the same region shifted by 8 blocks touches 25. With the default 8x8 sectors, an aligned region also gives sectors that never straddle a chunk border. Place anchors and docks inside chunks that are already claimed for the region.

**Force-load limits:** the server config of FTB Chunks limits how many chunks a team can force-load, and can stop force-loading while the team is offline. If force-loading stops, the site goes `SUSPENDED` (4.4) and resumes with no lost work. This is safe, but slow, so the force-load budget and offline setting are part of the site setup checklist.

**Claim protection:** in a claimed chunk, FTB Chunks checks block breaking and placing against the team. Turtles act through a fake player, so the team setting for fake players must allow them, or turtles cannot dig or place ender chests. A turtle that hits this reports `NO_PERMISSION` (10.6).

## 5. Regions and work partitioning

### 5.1 Region specification

The operator gives a site, two corners in world coordinates (inclusive), and an optional name and priority: `quarry region add ow-north 96 70 -208 159 -60 -145 north-pit 1`. The default name is `r<n>` and the default priority is 1. The hub normalizes the corners to `min` and `max`, clamps the y range to the dimension limits (4.3) and checks that the lanes fit. When the site has a fixed `travelBase`, the region top must be below it. The hub then prints the sector and band counts, the lane altitudes and the chunk count (4.7), and a tip when the region is not on chunk borders.

`quarry region remove <site> <name>` removes a region. It is refused while a sector of the region has a lease.

Regions of a site must not share blocks: two turtles in two overlapping sectors dig the same columns, and sector exclusivity (5.3) does not see it. `region add` accepts an overlap but warns about it, and the site page names it on the info line. `quarry layout <site>` (or `[LAYOUT]` on the site page) removes all overlaps of a site:

- The regions are taken in list order. A region keeps every block that no earlier region has.
- A region that shares blocks with an earlier region is cut into up to 6 cuboid pieces around it. X and Z cuts come first, so the pieces keep the full height where they can. A region that is fully inside earlier regions is removed.
- The pieces get new names `<region>.1`, `<region>.2` and so on, with the priority of the old region. Unit ids of the old region become stale, so holders of its leases get `REVOKE`, and a `HELLO` that shows an old unit is revoked.
- A piece with the same top as the old region keeps the bands that were DONE in all old sectors under each new sector. Cursors, FAILED flags and skipped counts start again.
- Regions with no overlap do not change.

### 5.2 Work units

Each region is divided in two dimensions:

1. **Sectors**: the X-Z footprint is cut into a grid of rectangles of size `sectorX x sectorZ` (default 8x8). Edge sectors can be smaller.
2. **Bands**: each sector is cut vertically into bands of 3 layers. The bottom band can be 1 or 2 layers.

A **work unit** is one `(region, sector, band)`. Its id is `<site>/<region>/s<sector>/b<band>`, so ids are unique across the whole quarry. A 64x64x131 region at 8x8 sectors has 64 sectors x 44 bands = 2816 units of up to 192 blocks each.

A 3-layer band lets a turtle clear 3 blocks per move: it moves along the middle layer and calls `digUp` and `digDown` on every cell.

The hub does not store units one by one. Bands of a sector finish strictly top-down and a sector has at most one lease, so one sector record holds everything: the count of DONE bands (`d`), and for the current band `d` the cursor (`c`), the lease holder (`h`), the lease live seconds used (`u`) and a failed flag (`f`). It also counts skipped cells (`sk`). The current unit of a sector is always band `d`. This keeps `hub.state` small enough for a computer's disk.

```
 side view of one sector
   y=max   ###############   band 0  (turtle walks the middle row)
           ###############
           ###############
           ...............   band 1
           ...
   y=min   ...............   band k  (1-3 layers)
```

### 5.3 Scheduling rules

When a turtle asks for work, the hub applies these rules in order:

1. **Dimension filter.** Only units in the turtle's site are candidates. A turtle with no site gets `no_site_in_dimension`. A turtle with an `unverified` dimension gets `dim_unverified`.
2. **Code-version gate.** A turtle on another commit than the hub gets `code_mismatch` (12.4).
3. **Finished and paused.** A finished quarry or site gives `site_finished`. A paused quarry, site or turtle, or a recalled turtle, gives `paused`.
4. **Site live.** A turtle never gets work in a site that is not `LIVE` (`site_suspended`). It cannot normally ask from a suspended site, but a stale message can arrive late.
5. **Lost ASSIGN.** A turtle that asks while the hub still has it as the holder of a unit in this site lost the `ASSIGN`. It gets the same unit again. A lease in another site is released.
6. **Sector exclusivity.** At most one active lease per sector. This is the main collision-avoidance rule: inside a sector, a turtle is alone.
7. **Top-down order.** Only the current band `d` of a sector is ever eligible (5.2), so `(s, b)` is eligible only when `(s, b-1)` is DONE. The column above the turtle's work is always open air, and the turtle can reach its band by descending inside its own sector. A sector whose current band is FAILED is not eligible until `quarry retry`.
8. **Sector affinity.** When a turtle finishes `(s, b)`, the hub offers `(s, b+1)` first. This removes travel between units; the turtle just descends 3 blocks.
9. **Claimed route.** A sector is a candidate only when the route from the turtle to the sector entry stays inside the chunk list of the site (4.7).
10. **Region priority.** Otherwise, take units from the lowest priority number that has eligible units.
11. **Nearest free sector.** Within that priority, pick the eligible unit whose entry cell is closest to the turtle (Manhattan distance), with ties broken by the shallowest band, then the region order and the sector index.
12. **Corner sweep after a recheck.** A recheck (11.4) makes every sector PENDING at once, and rule 11 then scatters the turtles over the region. So a rechecked region is a sweep region until all its sectors are DONE again. Within a priority, sweep regions come first, and a sweep region gives out its sectors in sector index order, row by row from the min-X, min-Z corner, one sector per turtle. Sector affinity (rule 8) still holds, so each turtle takes its sector down band by band.

When no unit is left, the reason is `outside_claims` if rule 9 removed a candidate, `site_finished` if every sector of the site is done, and `all_leased` otherwise.

With sector affinity and in-place service (section 8), a turtle usually owns one sector from top to bottom and travels only when it starts a new sector. So the sector count of a site sets the maximum useful parallelism in that site. Rule of thumb: choose a sector size that gives at least 2 sectors per turtle in the site.

### 5.4 Unit lifecycle (hub side)

```mermaid
stateDiagram-v2
    [*] --> BLOCKED: band above not done
    BLOCKED --> PENDING: band above DONE
    PENDING --> LEASED: ASSIGN sent
    PENDING --> LEASED: HELLO from the last holder with this held unit
    PENDING --> DONE: UNIT_DONE from the last holder
    LEASED --> LEASED: PROGRESS or HEARTBEAT, cursor moves, lease renewed
    LEASED --> DONE: UNIT_DONE
    LEASED --> PENDING: lease expired in live time, or released, cursor kept
    LEASED --> FAILED: FAULT with fatal set
    FAILED --> PENDING: operator retry
    DONE --> [*]
```

The lease starts when the hub sends `ASSIGN`. There is no separate ACK of the `ASSIGN`: a turtle that lost it asks again and gets the same unit (rule 5 in 5.3), and a resent request gets the cached reply (9.4).

A unit keeps its **cursor** (the count of completed cells) when it returns to PENDING. The cursor only moves forward. The next turtle resumes from that cursor, so no cell is skipped. Cells mined after the last report are walked again (10.4).

A unit that went back to PENDING but was not taken yet is still correct work. So the hub accepts `UNIT_DONE` for it, and a `HELLO` that shows it as the held unit takes the lease back. The hub marks a unit FAILED when a turtle sends `FAULT` with `fatal = true`: a `STUCK`, `NO_TOOL` or `NO_PERMISSION` fault while the turtle is in `MINE`. A fault on the way to the unit says nothing about the unit and does not fail it.

## 6. Turtle behaviour

### 6.1 State machine

```mermaid
stateDiagram-v2
    [*] --> LOCATE: load state file, settle the move journal
    LOCATE --> LOCATE: no anchor or no GPS, retry every 30 s
    LOCATE --> REGISTER: dimension, GPS fix and facing known
    REGISTER --> IDLE: WELCOME with site
    REGISTER --> PARK: WELCOME without site, or parked before the reboot
    REGISTER --> PICKUP: in PICKUP before the reboot, same position
    IDLE --> TRAVEL: ASSIGN unit
    IDLE --> IDLE: NO_WORK, wait retryIn
    IDLE --> TRAVEL: NO_WORK outside_claims, go to the entry cell
    TRAVEL --> IDLE: at the entry cell on the Park layer
    TRAVEL --> MINE: at unit entry cell
    MINE --> MINE: next cell
    MINE --> SERVICE: inventory full or fuel low, ender chests held
    SERVICE --> MINE: unloaded and refuelled
    SERVICE --> SERVICE: storage full or fuel frequency empty, retry every 60 s
    SERVICE --> FAULT: chest lost or claim protection
    MINE --> RETURN: inventory full or fuel low, no ender chests, DOCK_GRANT
    RETURN --> DOCK: at the dock
    DOCK --> TRAVEL: unloaded and refuelled, DOCK_RELEASE
    MINE --> IDLE: UNIT_DONE ACKed, or REVOKE, or operator release
    TRAVEL --> FAULT: stuck past limit, no fuel
    MINE --> FAULT: unrecoverable
    FAULT --> IDLE: operator RESUME, then HELLO
    IDLE --> PARK: RECALL, site finished or no site in dimension
    TRAVEL --> PARK: RECALL
    MINE --> PARK: RECALL, unit released with cursor
    MINE --> PARK: self-park, unit kept (10.4)
    MINE --> PICKUP: move command, unloaded, unit released with cursor
    PARK --> IDLE: RESUME, hub contact back after self-park, or new work
    PICKUP --> IDLE: RESUME
    PICKUP --> [*]: operator breaks the turtle
```

These are the states that the turtle reports in `HEARTBEAT`. The program also has two internal steps that it does not report: `WORK` (mine the held unit, which shows as `TRAVEL`, `MINE`, `SERVICE`, `RETURN` or `DOCK`) and `MOVING` (the move flow of 4.5, which ends in `PICKUP`).

Boot does these things in order:

1. Settle the move journal (10.1).
2. Dimension probe (4.2) and `gps.locate`, 5 tries each. On failure, stay in `LOCATE` and retry every 30 s.
3. Recover an ender chest from the service journal (10.1).
4. Facing check (7.4), only when the facing is not known.
5. Check slots 15 and 16 for `enderstorage:ender_chest` and report the result in `HELLO`.
6. `REGISTER`: send `HELLO` every 10 s until `WELCOME` arrives.

`PAUSE` is not a state of its own: it freezes the current state at the next safe point (between two moves, or between two cells) and keeps the turtle where it is. Updates and reboots still run while a turtle is paused.

A parked turtle that was not recalled and did not self-park asks again every 60 s: with no site it sends `HELLO`, and with a site it goes to `IDLE`. So new regions and sites pick up parked turtles.

While it waits for work, a turtle that is still inside a pit first climbs to the Park layer above its last sector, so the sector shaft stays free for the next turtle.

### 6.2 Mining a unit

Inside a unit the turtle walks a serpentine (boustrophedon) path over the sector footprint on the band's middle layer:

```
cell index:  0  1  2  3
             7  6  5  4
             8  9 10 11
```

Columns run along +X from the sector's min-X edge, and rows run along +Z from its min-Z edge. The turtle first travels to cell 0 and then reaches the cell at its cursor.

Bands alternate direction. Band 0, 2, 4 and so on walk the path above from cell 0 at the shaft. Band 1, 3, 5 and so on walk the same path in reverse, so their cell 0 is the last cell of the path above. Each band then starts directly under the cell where the band above stops, and between two bands the turtle only goes down. The cursor still counts cells in walk order, so `cursor -> (row, col)` depends on the sector width, the cell count and the band direction (`band.reverse` in `ASSIGN`).

**Position check.** The journal pose is dead reckoning, so a move counted wrong puts the turtle one or more cells off, and in a large region it then digs in the sector of another turtle. So the turtle checks its pose with GPS where it thinks it is:

1. A turtle that comes from outside its sector stops at the lane base `T` above the shaft and checks there, before it digs down into the region.
2. It checks again at cell 0.

Two GPS fixes must agree before they replace the pose, so one bad fix never moves a turtle that is in the correct cell. With no fix, or two fixes that disagree, the turtle logs a warning and keeps its journal pose. When GPS wins, the turtle logs both positions and travels again from the corrected pose. If the second try also misses, the facing is probably wrong (it turns every move), so the turtle runs the facing check (7.4) before the third try. After 3 misses it reports `STUCK` without digging into the sector.

For each cell: dig forward until clear (up to 32 digs, with a short wait for falling gravel and sand), move, `digUp`, `digDown`, drop junk (6.5), then increment the cursor and save the state file. The cursor is the only progress state: `cursor -> (row, col)` is a pure function of the unit, so resume is exact.

For a 1- or 2-layer bottom band, the turtle walks the top layer of the band and skips `digUp` (or both). Before each cell the turtle stops at a safe point: it handles pause, revoke, release, recall, move, update and reboot commands there, and checks the self-park rule (10.4) and the service rule (8.4).

Progress reports: every 16 cells the turtle sends `PROGRESS{unit, cursor, blocksMined, skipped}`. The hub renews the lease on each report and on each `HEARTBEAT` that names the held unit. A state change sends a `HEARTBEAT` at once. When the hub replies `REVOKE` to a `PROGRESS`, the turtle drops the unit and goes to `IDLE`.

The hub sends a `REVOKE` only once, and it can get lost. A turtle that missed it digs on in a sector the hub can give to another turtle, so two turtles mine one sector. So when a `HEARTBEAT` names a unit that the turtle does not hold (the lease expired or went to another turtle, or a recheck or layout made the unit stale), the hub sends `REVOKE` again. A turtle in `FAULT` is the exception: it does not move, and the `HELLO` after `RESUME` revokes the unit. A `REVOKE` for a unit other than the current one is ignored at the next safe point, so a heartbeat that crosses a `UNIT_DONE` does no harm.

### 6.3 What the turtle never digs

Before every dig, the turtle calls `turtle.inspect*`. It does not dig blocks whose name matches:

- `computercraft:turtle_normal`, `computercraft:turtle_advanced` (another turtle: wait, see 7.3)
- Anything in the config `protect` list. The default is `minecraft:chest`, `minecraft:barrel`, `enderstorage:ender_chest` and `computercraft:*`. A `*` matches any text, so `computercraft:*` covers computers, modems and turtles. The hub sends the list in `WELCOME`, and the turtle uses the default list until then.

The only exception is the turtle's own ender chest during `SERVICE` (8.1), which it placed itself one step before.

A protected block in a cell of the unit makes that cell skipped (6.4). A protected block on a travel route stops the trip with `STUCK`.

### 6.3.1 Player ores

Some ores give their drops only to a real player. The `playerOres` list holds the block ids of these ores. It uses the same `*` patterns as `protect`. The turtle does not dig a block that matches the list:

- In a cell of the unit, the block makes that cell skipped (6.4), the same as a protected block.
- On a travel route, the block stops the trip with `STUCK`. The fault message gives the block id and its position.

The turtle records the position and the block id of each player ore that it finds. It sends the records to the hub in the `ores` list of the next `PROGRESS`, `UNIT_DONE` or `FAULT`. Until a reply comes, the records stay in the state file. The hub stores each position once per site, up to 1000 per site, in `hub.state`. `quarry ores found` lists them, and `quarry status` shows the count per site. After a player mines the ores, `quarry ores clear` removes them from the list.

The list is in `hub.cfg` (`playerOres`) only for the first boot. After that, the hub keeps the list in `hub.state`, and the operator changes it with `quarry ores add` and `quarry ores remove`. The hub sends the list in `siteCfg`, and it sends a changed list at once to every turtle with the `ores` command. A removed pattern does not make the skipped cells pending again. Use `quarry recheck` to mine them.

A player ore in the walk layer can stand between a turtle and the shaft of its sector. In that case, the turtle goes up one layer and tries again (7.1).

### 6.4 Bedrock and unbreakable blocks

If `dig` fails on a block that is not a turtle, not protected and not bedrock (for example a block from a mod that refuses to break), the turtle marks that cell as skipped and carries on. If the move into the next cell is impossible, the turtle tries the direct way, then over the top layer of the band (if the band digs up), then under its bottom layer (if the band digs down). If all three fail, it skips only that cell.

The turtle finds `minecraft:bedrock` with `inspect` and does not try to dig it. Bedrock is never a skipped cell, because the operator cannot clear it. Bedrock is up to 5 layers thick and has no fixed shape, so it can fill the walk layer, the layers above it and the shaft. The turtle mines around it:

- If bedrock stops the way into the next cell, the turtle also tries the layers above the band, up to 5 layers over the walk layer and never above the region top. The bands above are DONE, so these layers are open.
- If bedrock stops the turtle in the column of the cell, the turtle digs the band layers above and below it from that point. The blocks under bedrock in that column stay in the ground. If the turtle cannot get into the column, it goes on to the next cell.
- If bedrock hangs over the turtle when it must go up, the turtle steps to a next cell of the same layer in its sector and tries again. It backs up from dead ends.
- If bedrock blocks the shaft above the walk layer, the turtle stops on it and starts the band from there.

Each sector mines its last band to the bedrock. Bedrock in one sector has no effect on the other sectors.

Skipped cell indexes go to the hub in the `skipped` list of the next `PROGRESS` or `UNIT_DONE`. The hub counts them per sector. The map shows a sector with skipped cells in red, and `quarry status` prints the count per region, so the operator knows the region is not fully clear.

Inside its own sector a turtle waits for another turtle until the stuck limit (60 s) instead of rerouting, because sector exclusivity says it is alone. A move that fails with no block in the way (a mob or an item entity) makes the turtle attack and try again.

### 6.5 Junk handling

The turtle can drop items in the config `junk` list into mined space. After each cell it drops them down into the cell below, or up when the band does not dig down. Off by default: it runs only when `junkEnabled` is true and the list is not empty. The default list is empty. With ender chests, junk costs only a service stop, not a trip, so the main use is to keep junk out of the main storage. A site in `hub.cfg` can have its own `junk` list. A site with no list uses the global one.

## 7. Movement and traffic

Collisions can only happen outside sectors, because of sector exclusivity. So all traffic rules apply to travel between sectors, and between a sector and a dock or the pickup point. Because turtles service themselves in place, this traffic is small. Turtles in different sites never meet, so every site has its own lanes.

### 7.1 Altitude layers

Above the regions of a site, the hub defines a travel base altitude `T = max(region.max.y) + 2` over all regions of the site (configurable per site; it must be above terrain and buildings and the lanes must fit under the dimension ceiling). Each horizontal direction gets its own layer, so turtles on the same layer always move the same way and can never meet head-on:

| Layer | Altitude | Allowed horizontal movement |
| --- | --- | --- |
| L0 | T | +X only |
| L1 | T+1 | -X only |
| L2 | T+2 | +Z only |
| L3 | T+3 | -Z only |
| Park | T+4 | none (holding and waiting) |

A route from A to B is: vertical to the X layer for the needed direction, move along X, vertical to the Z layer, move along Z, vertical down to the target. A turtle in any layer digs any block in its way except turtles and protected blocks, so the lanes clear themselves on first use.

A turtle that starts inside a pit first leaves through the shaft of its sector up to T. A trip that stays inside the same sector goes to the shaft on the current layer, then vertical, then along X and Z, because those cells are already mined. If a protected block, a player ore, an undiggable block or bedrock stops the way to the shaft, the turtle goes one layer up and tries again, up to the region top. It never goes one layer down, because that layer can be below the region. If bedrock is over the turtle or in the shaft above it, the turtle climbs beside it in its sector (6.4). A turtle that gets a new unit while it is still in the pit of its last sector leaves through the shaft of that last sector. A site with no regions has no lanes, and the turtle moves straight (y, then x, then z).

### 7.2 Shaft

Each sector has one shaft column at its min-X, min-Z corner. A turtle leaves the sector up the shaft. A turtle that comes from outside the sector goes down the column of cell 0 of its band: the shaft for a forward band, the last cell of the path for a reversed band (6.2). The bands above are DONE, so both columns are open. Between two bands of one sector, the turtle goes straight down from where it stopped. If something other than bedrock blocks that column, it goes through the shaft. If bedrock blocks the shaft, the turtle starts the band from the point where it stops (6.4). Because bands above are DONE (rule 7 in 5.3) and the sector is exclusive (rule 6 in 5.3), the shaft is always clear of other turtles below the region top.

Parked and waiting turtles hold the Park layer above the shaft of their last sector. The entry cell for a turtle outside the claims (4.7) is never a shaft column, so it does not land on top of a waiting turtle.

### 7.3 Blocked by another turtle

A turtle that finds another turtle in front of it (`inspect` returns a turtle):

1. Waits with randomized backoff (0.5 to 2 s), up to 10 tries.
2. Sends `BLOCKED{pose, dir}` to the hub on the 3rd try. `dir` is `forward`, `up` or `down`. The hub knows every pose in the site from heartbeats. It finds the turtle in the blocked cell and, if that turtle is `IDLE`, `PARK` or sent its own `BLOCKED` in the last 10 s, sends it `YIELD{move}`. `move` is `park` (climb to the Park layer) when the blocker is below the Park layer, and `aside` (one step to the right, else to the left, else up) when it is in the Park layer.
3. After 10 tries, steps back one cell (or up, when it cannot step back), waits 0 to 2 s and tries again with a fresh route.
4. After 60 s total, stops the trip with `STUCK`, goes to FAULT and reports.

A turtle that gets `YIELD` while it waits for another turtle does the yield first and then plans a fresh route.

Same-direction queues on one lane resolve by themselves (the turtle in front moves on). Vertical crossings through a lane are short and resolve with backoff.

### 7.4 Pose tracking

The turtle keeps `{dim, x, y, z, facing}` in memory and updates position and facing after every successful move or turn. See 10.1 for how it survives a reboot.

Facing check: `gps.locate`, move forward one cell, `gps.locate` again, compare, move back. The turtle first tries all four directions without digging, and only then tries them again with digging (never a turtle or a protected block). It runs at first boot, after a pending turn (10.1), after GPS disagreed with the journal, and after a dimension change. It needs 1 fuel: a turtle with none burns mined coal, or refuels to 500 from its fuel ender chest. With no fuel the turtle logs `NO_FUEL`, and with no free direction it logs `STUCK`. In both cases it tries again every 30 s. It has not registered yet, so the hub does not see these two faults.

## 8. Service: unloading and refuelling

### 8.1 In-place service with ender chests

Slot 15 holds an ender chest on the **output frequency**; slot 16 holds an ender chest on the **fuel frequency**. The frequencies are set by the operator with dye before the chests go into the turtle; the turtle cannot read them, so it relies on the slot. Slots 1 to 14 hold mined items.

Service happens only inside the turtle's own sector, during `MINE`, so a placed chest can never block another turtle. The cell above the turtle is normally air there: it is either the top layer of the current band (dug by `digUp`) or the band above (DONE by rule 7 in 5.3).

The turtle places the chest above itself. If that cell is not free, it digs the block there (never a turtle or a protected block), and if that fails it uses the cell below. With no free side it reports `NO_PERMISSION`. The text below says "up"; the "down" case uses the matching calls.

Unload:

1. `select(15)`, `placeUp()`.
2. For each slot 1 to 14 with items: `select(slot)`, `dropUp()`.
3. `select(15)`, `digUp()`. The chest returns to slot 15 with its frequency (its contents live in the frequency, not in the block). If the chest lands in another slot, the turtle moves it to slot 15.

Refuel:

1. Burn mined fuel first, when `autoRefuel` is on (8.4). Stop if that reaches the target.
2. `select(16)`, `placeUp()`. A refuel needs one free mining slot; with none, the turtle skips the refuel.
3. `suckUp()` into the free slot, then `refuel(1)` item by item, and repeat until the refuel target (8.5) is reached or the chest is empty. An item that is not fuel stops the loop.
4. Put the leftover back with `dropUp()`, then `select(16)`, `digUp()`.

The turtle saves `service = {chest = 15 or 16, step, side}` in its state file before `placeUp` (`step` is `placing`, then `placed`), so a reboot during service knows that the block on that side is its own chest and digs it back first.

After each unload or refuel the turtle sends `SERVICED{kind, items, fuelDrawn, fuel}`.

Failures:

| Case | Detection | Action |
| --- | --- | --- |
| Main storage full | Items left in the mining slots after the drops | `STORAGE_FULL` (reported once, the state stays `SERVICE`): dig the chest back, wait in place, retry every 60 s. The fault clears after the next full unload |
| No fuel on the frequency | `suckUp` returns false before the target | Refuel what was there. If fuel is below `fuelReserve`: `NO_FUEL_IN_STORAGE`, wait in place, retry every 60 s |
| Chest not returned | The chest slot has no ender chest after `digUp` | `CHEST_LOST`: stop, report pose. The turtle falls back to docks after operator `RESUME` |
| Claim protection | `placeUp` or `digUp` refused with a "protected" error | `NO_PERMISSION` (4.7) |

A command (recall, move, release, revoke) ends a retry wait at once.

### 8.2 Main storage at the base

At the base, one ender chest on the output frequency is drained by hoppers or pipes into the storage system. One ender chest on the fuel frequency is kept stocked (by hand or by automation) with coal blocks or charcoal. Both frequencies work across dimensions, so turtles in every site feed the same storage and draw from the same fuel.

### 8.3 Docks (fallback and pickup)

Docks are optional. They serve turtles without ender chests (for example after `CHEST_LOST`) and are the pickup point for dimension moves (4.5). Each dock is one cell with:

- an **output chest** directly below (turtle uses `dropDown`),
- a **fuel chest** in front (turtle uses `suck`).

Docks are reached from above, through the Park layer, so their columns must stay clear. A turtle only uses docks of its own site. At the dock, the turtle turns to the dock's `facing` (0=+Z 1=-X 2=-Z 3=+X), so the fuel chest is in front of it.

Dock leasing:

1. The turtle sends `DOCK_REQUEST`. The hub replies `DOCK_GRANT{dock, pos}` or `DOCK_WAIT{position}`. A site with no docks gives `DOCK_WAIT{noDocks = true}`, and the turtle reports `NO_DOCK`.
2. A waiting turtle hovers in the Park layer and asks again every 5 s. A free dock goes to the first turtle in the queue. A queued turtle that stops asking for 30 s leaves the queue.
3. After service the turtle climbs back to the Park layer, sends `DOCK_RELEASE` and travels back to the cell where it stopped.

Each site has its own dock queue. A dock lease expires after `dockLeaseTimeout` (default 120 s) of live time of silence, like a unit lease. Any `HEARTBEAT` or `DOCK_REQUEST` from the holder renews it.

Dock service unloads into the chest below and takes fuel from the chest in front. The turtle burns mined fuel first, and refuels to the target of 8.5. If the output chest is full it reports `DOCK_FULL`. If the fuel chest is empty while the fuel is below the route back plus `fuelReserve`, it reports `NO_FUEL_AT_DOCK`. Both retry every 30 s.

### 8.4 When to service

The turtle checks before every cell:

- **Inventory:** service when fewer than `minFreeSlots` (default 1) of slots 1 to 14 are empty.
- **Fuel in place:** with ender chests, refuel when `fuel < refuelAt` (default 500).
- **Fuel without ender chests:** return to a dock when `fuel < routeCost(pos, first dock) + fuelReserve`. `routeCost` is the distance along the lane route: up or down to the Park layer, along X and Z, and down to the target. `fuelReserve` defaults to 200. A site with no docks has no fuel check without ender chests.
- **Before travel:** a turtle never leaves its sector with `fuel < routeCost(pos, target) + fuelReserve`. It burns mined fuel first, then refuels in place with its ender chests. A turtle without ender chests starts the trip with the fuel it has.
- **Auto-refuel:** if `autoRefuel` is on (the default), the turtle first burns mined fuel items (`minecraft:coal`, `minecraft:charcoal`, `minecraft:coal_block`) before it uses the fuel frequency or the dock fuel chest.

### 8.5 Refuel target

The turtle refuels to `min(fuelLimit, estimate(unit) * 2 + fuelReserve)`, where:

- `estimate(unit)` = cells left in the unit + 2 x shaft depth (from the walk layer to T) + 2 x (sector width + sector depth) + 50,
- `estimate` is 1000 when the turtle holds no unit.

Before travel the target is the larger of this value and the fuel the route needs. A turtle that gets `CMD move` refuels to `min(fuelLimit, 2000)` before `PICKUP`, so it can work right away at the new site.

## 9. Network protocol

### 9.1 Transport

- Rednet over ender modems. Protocol name `ccquarry` for all requests and replies. The hub broadcasts viewer snapshots on `ccquarry.view`. Every computer uses the first wireless modem that `peripheral.find` returns.
- Hub discovery: the hub calls `rednet.host("ccquarry", "hub:" .. quarryName)`; turtles, anchors, viewers and the installer call `rednet.lookup("ccquarry", "hub:" .. quarryName)`. Rednet lookup works across dimensions with ender modems. A remote also takes the sender of any valid `ccquarry` message as the hub. `quarry new` hosts the new name.
- Messages are Lua tables (rednet serializes them).
- Dimension probe: raw modem on the probe channel (4.2), because it needs the distance.
- The hub drops messages from ids that are not in `whitelist` (when set), and messages with the wrong quarry name or key.

### 9.2 Envelope

Every rednet message has:

| Field | Type | Meaning |
| --- | --- | --- |
| `v` | number | Protocol version (3) |
| `q` | string | Quarry name |
| `t` | string | Message type |
| `seq` | number | Sender-local counter, for reply matching and dedup. It starts at `os.epoch("utc")` when the program starts, so a rebooted sender never reuses a `seq` that the hub has cached |
| `key` | string | Shared quarry key (weak auth, rejects strays) |
| `ts` | number | `os.epoch("utc")` at send time |
| `cv` | string or nil | Commit the sender's code was installed from (`ccquarry.version`), nil if unknown. Remotes compare the hub's `cv` with their own to catch up (12.4) |
| `re` | number or nil | Only in replies: the `seq` of the request this message answers |

Payload fields must not use the envelope names. A message is valid when `q` and `key` match and `t` and `seq` are present. A message with another `v` is valid only under the compatibility rule (12.4).

### 9.3 Message types

Turtle to hub:

| Type | Payload | Reply |
| --- | --- | --- |
| `HELLO` | status (see below), done (queued `UNIT_DONE` payloads) | `WELCOME` |
| `HEARTBEAT` | status | none. Renews the unit lease and the dock lease. `REVOKE` when the turtle names a unit it does not hold and is not in `FAULT` (6.2) |
| `REQUEST_WORK` | pose | `ASSIGN` or `NO_WORK` |
| `PROGRESS` | unit, cursor, blocksMined (since the last report), skipped? (cell indexes), ores? (player ores {x, y, z, name}, 6.3.1) | `ACK`, or `REVOKE` when the turtle no longer holds the unit |
| `UNIT_DONE` | unit, stats {cells}, skipped (cell indexes), ores?, blocksMined, pose | `ACK` with an optional `next` unit (an `ASSIGN` payload, 5.3) |
| `RELEASE` | unit, cursor, reason (`operator`, `recall`, `move`, `moved`) | `ACK` |
| `SERVICED` | kind (`unload` or `refuel`), items moved, fuelDrawn, fuel after | none (feeds metrics) |
| `DOCK_REQUEST` | pose | `DOCK_GRANT` or `DOCK_WAIT` |
| `DOCK_RELEASE` | dock | `ACK` |
| `BLOCKED` | pose, dir (`forward`, `up`, `down`) | none (hub may send `YIELD` to the blocker) |
| `FAULT` | code, message, pose, unit?, fatal?, ores? | `ACK`. With `fatal` and `unit`, the hub marks the unit FAILED |

The status payload of `HELLO` and `HEARTBEAT` is: label, state, dim, dimVerified, site, pose, fuel, fuelLimit, freeSlots, enderChests, heldUnit?, cursor?, fault?. Before a `HELLO`, the turtle sends its queued `RELEASE` messages, so the hub frees an old unit before it places the turtle.

Anchor to hub:

| Type | Payload | Reply |
| --- | --- | --- |
| `ANCHOR_HELLO` | dim (nil when not known), site, pos | `ACK{ok, dim}`, or `ACK{ok = false, error}` when the site does not exist or the dimension does not match. Sent on boot, every 10 s until accepted, then every 300 s |
| `ANCHOR_BEAT` | dim, site | none, every 10 s. The hub records the anchor's `cv` |
| `FAULT` | code (`UPDATE_FAILED`), message | `ACK` |

Viewer to hub:

| Type | Payload | Reply |
| --- | --- | --- |
| `VIEW_HELLO` | none | `ACK`. Sent every 60 s. The hub keeps the viewer in its registry, so the update push reaches it |
| `OP` | action (`pause`, `resume`, `recall`), opKey, target? | `ACK{ok, text}`, or `ACK{ok = false, error}` when the hub has no `operatorKey` or the key is wrong. The viewer sends no target, so the action covers the whole fleet |

Any computer (the installer uses it):

| Type | Payload | Reply |
| --- | --- | --- |
| `CV_QUERY` | none | `ACK`. The reply carries the hub's commit in `cv` |

Hub to turtle:

| Type | Payload | Meaning |
| --- | --- | --- |
| `WELCOME` | site (or nil), siteCfg, timeouts {heartbeat, leaseTimeout, staleAfter, lostAfter}, leaseCheck, unit?, reason? | Registration accepted. `leaseCheck` is `held` when the turtle keeps its held unit (then `unit` is its full `ASSIGN` payload), `revoked` when it must drop it, nil when it held none. `reason` is `no_site_in_dimension` or `dim_unverified` when there is no site |
| `ASSIGN` | unit, site, region, sector {i, x1, z1, x2, z2}, band {index, top, bottom, layers, walkY, digUp, digDown, last, reverse}, regionTop, cursor, cells, leaseUntil | Lease granted. `leaseUntil` is `leaseTimeout` in live seconds |
| `NO_WORK` | retryIn, reason, enter? | Nothing eligible now (see the table below) |
| `REVOKE` | unit | The lease is gone (expired, or the hub no longer has the turtle as holder). Turtle stops at the next safe point and returns to IDLE |
| `DOCK_GRANT` / `DOCK_WAIT` | dock index + pos / queue position, noDocks? | Dock lease |
| `YIELD` | move (`park` or `aside`) | Step aside to clear a lane (7.3) |
| `CMD` | `pause`, `resume`, `recall`, `move{site, dim}`, `abort`, `reboot`, `relocate`, `release`, `update{ref}`, `ores{ores}` (the new `playerOres` list, 6.3.1) | Fleet, site or single-turtle command. The remote ACKs at once and acts at its next safe point. `update` also goes to anchors and viewers (12.4). Anchors also take `reboot` |
| `ACK` | `re` | Request handled. Some replies carry more fields (above) |

`siteCfg` holds: name, dim, lanes {T, L0, L1, L2, L3, park}, docks, pickup (the first dock, or nil), protect, junk, junkEnabled, playerOres, limits, minFreeSlots, refuelAt, fuelReserve, autoRefuel, enderChests, paused, recalled.

`NO_WORK` reasons:

| Reason | retryIn (s) | Turtle action |
| --- | --- | --- |
| `all_leased` | 15 | Wait |
| `paused` | 10 | Wait |
| `site_suspended` | 10 | Wait |
| `site_finished` | 60 | Go to `PARK` |
| `no_site_in_dimension` | 60 | Go to `PARK` |
| `dim_unverified` | 30 | Wait |
| `code_mismatch` | 30 | Wait; the reply also starts the catch-up (12.4) |
| `outside_claims` | 2 | Travel to `enter` on the Park layer (4.7) |
| `unregistered` | 2 | Send `HELLO` again |

Before a wait, a turtle that is still inside a pit climbs to the Park layer above its last sector (6.1).

Hub to viewers:

| Type | Payload | Meaning |
| --- | --- | --- |
| `SNAPSHOT` | snap {progress, paused, alerts, hints, sites, turtles} | Broadcast on `ccquarry.view` every 5 s. Each site has name, dim, state, progress, eta, turtles, paused, finished. Each turtle has id, label, site, state, liveness, fuel, fuelLimit, freeSlots, fault code, unit |

Probe (raw modem, not rednet):

| Type | Direction | Payload |
| --- | --- | --- |
| `DIM_PROBE` | turtle to all anchors, on the probe channel | q, key, nonce |
| `DIM_REPLY` | anchor to turtle, on probe channel + 1 | nonce, dim, site, pos |

### 9.4 Reliability

Rednet has no delivery guarantee. So:

- **Request/response with retry.** Every message that expects a reply is resent with the same `seq` every 2 s, up to 5 sends in total. A turtle whose request gets no reply treats the hub as lost and sends `HELLO` every 10 s until it gets `WELCOME`.
- **Idempotent handlers.** The hub keeps the last 8 replies per sender, by `seq`. A duplicate request gets the cached reply, so a lost reply never causes a double `ASSIGN`. Only request types (the ones with a reply) use the cache.
- **Hub commands.** The hub resends each `CMD` every 2 s, up to 5 sends, until the remote sends `ACK`.
- **Heartbeat.** Every `heartbeat` seconds (default 5, sent in `WELCOME`), plus on every state change. Anchors beat every 10 s. With at most 32 turtles and about 8 anchors, the hub handles about 10 messages per second at steady state.
- **Liveness on the hub.** A turtle is `STALE` after `staleAfter` (20 s) of silence and `LOST` after `lostAfter` (120 s), counted in live time of its site. Its leases expire after `leaseTimeout` (default 10 min of live time) and go back to PENDING with their cursor. The hub sends `REVOKE` to the old holder.

## 10. Fault tolerance and persistence

### 10.1 Turtle persistence

The turtle writes `/ccquarry/state` (a compact `textutils.serialize` table, written to `state.tmp` and then moved over the old one, so a crash mid-write never leaves a broken file). A load that finds no valid file falls back to the temp file. The turtle writes the file before and after every move and turn, after every cell and on every state change.

```lua
{
  pose = { dim = "minecraft:overworld", x = 112, y = 64, z = -190, facing = 1 },  -- facing: 0=+Z 1=-X 2=-Z 3=+X
  site = "ow-north",
  siteCfg = { ... },                                   -- from the last WELCOME (9.3)
  timeouts = { heartbeat = 5, leaseTimeout = 600, ... },
  state = "MINE",
  resume = "MINE",                                     -- state to go back to after LOCATE and REGISTER
  unit = { unit = "ow-north/north-pit/s12/b3", cursor = 41, sector = { ... }, band = { ... }, ... },  -- the ASSIGN payload
  pending = { op = "forward", fuelBefore = 4120, from = { ... } },  -- journal for the move in flight
  service = nil,                                       -- { chest = 15, step = "placed", side = "up" } while an ender chest is out
  runSinceContact = 37.5,                              -- seconds this turtle ran since the last hub message
  doneQueue = {},                                      -- UNIT_DONE payloads the hub has not acknowledged
  releaseQueue = {},                                   -- RELEASE payloads the hub has not acknowledged
  skipped = {},                                        -- skipped cell indexes not yet reported
  ores = {},                                           -- player ores {x, y, z, name} not yet reported
  lastRect = { x1 = 104, z1 = -192, x2 = 111, z2 = -185, top = 70 },  -- last sector, for the Park position
  fault = nil,                                         -- { code, message }
  selfParked = nil,
  moveTarget = nil,                                    -- { site, dim } while in PICKUP
}
```

The turtle does not save the hub id. It finds the hub again with `rednet.lookup`.

The journal makes moves recoverable:

1. Before a move, write `pending = {op, fuelBefore = turtle.getFuelLevel(), from = pose}`.
2. Do the move.
3. Update `pose`, clear `pending`, write.

On boot, if `pending` is set: a successful move always costs exactly 1 fuel, so `fuel == fuelBefore - 1` means the move happened and any other value means it did not. Turns cost no fuel, so a pending turn (or a pending facing check) clears the facing, and the facing check (7.4) finds it again.

On boot, if `service` is set, the turtle first inspects the block on the side named in `service.side`. If it is an ender chest and the slot named in `service.chest` is empty, the turtle digs it back into that slot before the facing check.

On every boot the turtle also runs the dimension probe and `gps.locate`. If GPS and the journal disagree, GPS wins, the turtle logs the difference and runs the facing check again.

The startup wrapper (12.4) runs the turtle program on every boot, and the program always resumes from the state file, so a reboot from a chunk reload goes straight back to work. The turtle logs to `/ccquarry/turtle.log`.

### 10.2 Hub persistence

The hub writes `/ccquarry/hub.state` (atomic, as above) every 5 s, after each lease change and after each plan change. Before the move it keeps the old file as `hub.state.bak`. A load falls back to `hub.state.tmp`, then to `hub.state.bak`, and logs which copy it used. The file holds `{version = 1, plan, sites, registry}`:

- `plan`: sites, regions, sector records (5.2), docks with dock leases, dock queues, paused and finished flags,
- `sites`: each site's state, live time and rate samples, and the anchor registry (id, site, dim, pos, cv, last seen),
- `registry`: the turtle records (id, label, site, state, liveness, dim, pose, fuel, free slots, ender chest status, held unit, cursor, cv, fault, last sector, move target, paused and recalled flags, totals) and the viewer records.

The `sites` list in `hub.cfg` only seeds the first plan. The hub reads it only when there is no `hub.state`. After that the terminal commands change the plan, and `hub.state` is the only copy of it.

### 10.3 Hub restart

On boot, the hub loads its state, sets every site to `UNKNOWN` and every turtle to `STALE`. Lease clocks do not run until a site is `LIVE` again. Turtles that lost the hub keep mining their held unit and send `HELLO` again every 10 s. They queue `UNIT_DONE` and `RELEASE` messages in the state file. They do not queue `PROGRESS`: the cursor goes in the next `HELLO`. The queued `RELEASE` messages go before the `HELLO`, and the queued `UNIT_DONE` payloads go in its `done` list.

When a turtle reconnects, the hub reconciles. The turtle keeps its held unit (`leaseCheck = "held"`) when the unit is still the current band of its sector, is not FAILED, and the hub has that turtle or nobody as the holder. The hub then takes the larger cursor and releases any other lease it still has for that turtle. In all other cases the reply is `revoked`, and any lease of that turtle is released. A held unit in another site than the one the turtle gets is also released and revoked. A turtle with no held unit loses any lease the hub still had for it.

### 10.4 Turtle out of contact or unloaded

From the hub's view, a turtle whose chunk unloaded and a turtle that lost its modem look the same: silence. The design keeps both safe:

- If the whole site is silent, the site is `SUSPENDED` and no lease expires (4.4).
- If only this turtle is silent, it keeps its lease until `leaseTimeout` of live time. While silent, nobody else gets its sector.
- When the lease expires, the unit goes back to PENDING with the last reported cursor. The cells mined after that report are mined again by the next turtle (they are already air, so this costs moves, not correctness).
- If the old turtle comes back, its `HELLO` shows a held unit that is no longer its own. The hub replies with `leaseCheck = "revoked"`. The turtle drops the unit and goes to IDLE without digging further.

A single turtle can unload while its site stays live when it walks out of the force-loaded claims. Section 4.7 prevents this by claiming every chunk of the regions and lane routes. The scheduler gives no unit whose route leaves the chunks that `quarry chunks` lists, and sends a turtle outside them into the region first.

Self-park rule: a turtle that gets no hub message while it runs stops mining and goes to the Park layer when `runSinceContact` reaches `leaseTimeout - 60 s`. It keeps its unit. The counter adds only time the turtle itself was running (it is saved in the state file and grows with `os.clock()`), so a turtle that was frozen in an unloaded chunk does not park the moment it wakes up. Any valid hub message sets it to 0. When the turtle has contact again (registered and `runSinceContact` below 60 s), it goes back to `IDLE` and resumes its unit. With ender modems this rule should never fire; it is a guard against a broken modem or a hub that is down for a long time.

### 10.5 Turtle found in another dimension

On boot, if the probed dimension differs from `pose.dim` in the state file, the turtle was moved by hand:

1. Drop `pending`, `service`, `siteCfg`, the last sector and the old position. Take the new GPS position and run the facing check.
2. Queue `RELEASE{unit, cursor, reason = "moved"}` and drop `unit`. The queued release goes before the next `HELLO`, so the hub returns the unit to PENDING with the cursor at once, instead of waiting for the lease to expire.
3. Clear `site` and send `HELLO` with the new dimension. The hub assigns a site in that dimension, if one exists.

If the dimension is `unverified` (no anchor answered), the turtle does not dig. It stays in `LOCATE`, reports `NO_ANCHOR` and retries every 30 s (4.2), because mining with a wrong dimension would dig at the right coordinates in the wrong world.

### 10.6 Fault codes

| Code | Cause | Turtle action |
| --- | --- | --- |
| `NO_ANCHOR` | No same-dimension probe reply after 5 tries | Stay in `LOCATE`, register so the monitor shows it, retry every 30 s |
| `NO_GPS` | No GPS fix after 5 tries | Stay in `LOCATE`, register so the monitor shows it, retry every 30 s |
| `NO_FUEL` | Fuel 0 before it can refuel | Stay put, report pose so the operator can rescue it |
| `STUCK` | Blocked longer than 60 s, or a travel route blocked by a protected or unbreakable block, or an unloaded chunk | Stay put, report |
| `NO_TOOL` | Dig returns "No tool to dig with" | Stay put, report |
| `NO_PERMISSION` | FTB Chunks claim refuses a dig or place, or no free side for an ender chest | Stay put, report pose and the block |
| `STORAGE_FULL` | Output frequency refuses items | Dig the chest back, wait in place, retry every 60 s |
| `NO_FUEL_IN_STORAGE` | Fuel frequency empty and fuel below `fuelReserve` | Wait in place, retry every 60 s |
| `CHEST_LOST` | An ender chest did not return to its slot | Stop, report, use docks after `RESUME` |
| `NO_DOCK` | No ender chests and the site has no docks | Stop, report |
| `DOCK_FULL` | Dock output chest refuses items | Stay at dock, report, retry every 30 s |
| `NO_FUEL_AT_DOCK` | Dock fuel chest empty | Stay at dock, report, retry every 30 s |
| `UPDATE_FAILED` | The updater could not fetch or compile the commit the hub asked for | Keep running the current code, retry after the next reboot or the next hub commit (12.4). Turtles and anchors report it; viewers only log it |

A turtle with no site does not raise a fault: it parks and asks again (4.5). `STUCK`, `NO_TOOL` and `NO_PERMISSION` in `MINE` are fatal for the unit: the hub marks it FAILED (5.4). `RESUME` clears a fault, and a reboot does not: a turtle in `FAULT` boots back into `FAULT`. After `RESUME`, the turtle checks its ender chests again and sends `HELLO` before it digs, because the hub may have marked its unit FAILED.

`STORAGE_FULL` and `NO_FUEL_IN_STORAGE` usually hit every turtle at once, because all turtles share the frequencies. The monitor shows them as one quarry-wide alert with a turtle count (for example `STORAGE_FULL (12 turtles)`), not 32 separate faults. `LOST` turtles do not count.

## 11. Hub monitoring and control

### 11.1 Hub program structure

The hub runs one `parallel.waitForAny` with these loops:

- **net**: receive and dispatch rednet messages on `ccquarry` and `ccquarry.view`.
- **tick**: every 1 s, update site states, advance unit and dock lease clocks of `LIVE` sites, send `REVOKE` for expired leases, update turtle liveness, resend unacknowledged `CMD` messages, advance the anchor push (12.4), recompute the quarry-wide alerts, and save state every 5 s.
- **plan**: every 60 s, take rate samples and recompute rates, ETAs and rebalance hints (4.6).
- **ui**: every 0.5 s, redraw the monitor when state changed.
- **touch**: `monitor_touch` events.
- **view**: broadcast a compact snapshot on `ccquarry.view` every 5 s for viewers.
- **input**: the terminal command prompt (`quarry>`). The `exit` command ends this loop, so the hub stops, unhosts its name and saves.

The hub needs an ender modem and stops at boot without one. The monitor is optional. The hub logs to `/ccquarry/hub.log` and does not echo the log to the terminal, which belongs to the prompt.

### 11.2 Monitor layout

The monitor has an overview page and one page per site.

Overview:

```
CCQuarry: main   Running   48.9%   ETA 9h40m          Code 66c0ea7 (3 behind)
2 sites   18 turtles (15 ok, 1 fault, 1 pickup, 1 stale, 0 lost)
ALERT: none
-------------------------------------------------------------------------------
Site          Dimension     State      Turtles  Done    ETA
ow-north      overworld     LIVE       13       41.7%   3h12m
end-1         the_end       LIVE       5        63.5%   9h40m
-------------------------------------------------------------------------------
Hint: move 1 turtle ow-north -> end-1 (9h40m -> 7h05m)                     [OK]
[PAUSE ALL] [RESUME] [RECALL ALL]                              touch a site row
```

The first line shows `Running`, `Paused` or `Finished`. The State column shows `DONE` for a finished site and `PAUSED` for a paused site, else the site state (4.4). Touch a site row to open its page. The hint line shows the last action result for a moment after a touch.

Site page:

```
end-1 (the_end)  LIVE   63.5%   ETA 9h40m                              [< back]
-------------------------------------------------------------------------------
Map: region outer-1 (1/2)              | Turtles              [list] [anchors]
########....                           | ID  Label  State     Fuel  Inv
##3###1.4..                            | 3   t-03   MINE      62%   9/14
#####2##:::                            | 1   t-01   SERVICE   18%   14/14
....!......                            | 7   t-07   PICKUP    90%   0/14
-------------------------------------------------------------------------------
Lanes y 72..75, park 76, 1 docks                            [LAYOUT] [RECHECK]
[PAUSE SITE] [RESUME] [RECALL SITE] [<] [>] [pg-] [pg+]
```

Map cells (advanced monitor colour, and a character for monochrome):

| Sector | Colour | Character |
| --- | --- | --- |
| Not started | grey | `#` |
| Started (some bands done or a cursor above 0), no lease | light grey | `:` |
| Leased | yellow | `+` |
| All bands done | green | `.` |
| FAILED, or has skipped cells | red | `!` |

The last digit of a turtle id marks the sector of the turtle's held unit. With more sectors than map cells, one map cell shows a square of several sectors and takes the "worst" class (failed, then leased, started, not started, done).

Touch a sector to see its current band, status, cursor, holder and skipped count on the info line. The map shows the touched cell in black on magenta (black on white on a monochrome monitor). Touch the cell again to clear the selection. `[<]` and `[>]` change the region. `[pg-]` and `[pg+]` page the right panel.

With a sector selected, the info line also has `[RETEST]`. It asks `Retest <region> s<i>, all bands?` with `[YES]` and `[x]`, then makes every band of that sector PENDING again (`quarry recheck <site> <region> <sector>`). Only the holder of that sector gets `REVOKE`, and any turtle can take the sector next. A selected turtle's highlight takes the place of the sector highlight when both are in the same cell.

`[RECHECK]` rechecks the region on the map. The bottom line first asks `Recheck <region>, all bands?` with `[YES]` and `[x]`, because a stray touch must not start it. A recheck is the same as `quarry recheck <site> <region>` (11.4).

`[LAYOUT]` shows when the site has 2 or more regions. It asks `Cut region overlaps?` with `[YES]` and `[x]` in the same way, then runs `quarry layout <site>` (5.1) and shows the first region on the map. When regions overlap, the info line shows `Regions <a> and <b> overlap: touch LAYOUT` in red in place of the lane altitudes.

The right panel shows the turtles of the site, or its anchors after a touch on `[anchors]`. The turtle State column shows the fault code, else `STALE` or `LOST`, else the `NO_WORK` reason for an idle turtle, else the turtle state. Faulted and `LOST` rows are red, `STALE` rows are yellow. The anchor panel shows id, position (as the anchor sends it in GPS replies, so a typo shows up), and the time since it was last heard. An anchor not heard for 30 s is red, and an anchor on another commit is yellow. Its last line warns `Need 4 or more anchors` when the site has fewer than 4, else it shows the anchor count and their y range.

Turtle list (after a touch on `[list]`):

```
end-1 (the_end)  LIVE   63.5%   ETA 9h40m                              [< back]
-------------------------------------------------------------------------------
Turtles of end-1                                                          [map]
ID  Label  State     Fuel  Inv   Sector                  Bands   Status  Done
3   t-03   MINE      62%   9/14  s12 outer-1             4/44    MINING  9%
1   t-01   SERVICE   18%   14/14 s3 outer-1              44/44   DONE    100%
7   t-07   PICKUP    90%   0/14  --                      --      --      --
-------------------------------------------------------------------------------
s12: band 4/44 LEASED cursor 17/64 holder 3 skipped 0
[PAUSE SITE] [RESUME] [RECALL SITE] [<] [>] [pg-] [pg+]
```

The turtle list hides the map and shows only the turtles of the site, one per row, with the sector of each turtle (found as for the map selection below), the bands done in that sector, the sector status and the part of the sector that is mined. The status is `DONE`, `FAILED`, `MINING` (this turtle holds the lease), `LEASED` (another turtle holds it), `STARTED` or `NEW`. On a monitor narrower than 69 characters, the Label, Inv and then Fuel columns drop out. Touch a row to select the turtle and show its sector on the info line. `[pg-]` and `[pg+]` page the list and `[map]` goes back to the map.

With a turtle selected, the info line of the list has `[RELOCATE]` and `[RETEST]` in place of `[LAYOUT]` and `[RECHECK]`. `[RELOCATE]` is `quarry relocate <id>`: the turtle reboots and takes its position and facing from GPS again. `[RETEST]` shows when the turtle is in a sector. It asks `Retest <region> s<i>, all bands?` with `[YES]` and `[x]`, then makes every band of that sector PENDING again (`quarry recheck <site> <region> <sector>`). The turtle releases any other unit it holds, and the scheduler gives it this sector next through sector affinity (rule 8 in 5.3), so the same turtle walks the sector again from the top band. A result message takes the place of the sector detail on the info line until the next touch.

Touch a turtle row to select the turtle. The map then shows the turtle's map cell with its last id digit in black on white. That cell is the sector under the turtle's position, or the sector of its held unit when the turtle is outside the region (on a lane, for example). When that sector is in another region, the map changes to that region. The selected turtle also gets per-turtle buttons on the bottom line: `PAUSE`, `RESUME`, `RECALL`, `MOVE` (then one button per other site), `REBOOT`, `RELEASE` (release the held unit) and `x`. The overview has the same row for the selected turtle.

A site that is not `LIVE` is drawn dimmed, with the time since it was last heard (`unloaded 340s`). The alert line shows quarry-wide faults (`STORAGE_FULL`, `NO_FUEL_IN_STORAGE`). The info line shows the lane altitudes when no sector is selected.

Scale: on the first draw the UI picks the largest text scale of 2, 1.5, 1 and 0.5 that gives at least 50 x 16 characters. On a monochrome monitor, buttons are drawn as `[label]`.

### 11.3 Metrics

- Blocks mined (per site, per region, per turtle), from `blocksMined` in `PROGRESS` and `UNIT_DONE`.
- Progress per site and quarry: mined volume / total volume, from the sector records (5.2), not from the block counts.
- Rate: blocks per live minute per turtle over the last 15 minutes (ETA and rebalancing, 4.6). The hub also computes the site rate over the last 5 minutes, but no screen shows it yet.
- ETA per site: remaining blocks / (per-turtle rate x working turtles). Quarry ETA = the largest ETA of the sites that are not finished.
- Items sent to storage and fuel drawn, from `SERVICED`.
- Per turtle totals: blocks mined, service stops, items, fuel drawn, faults, dimension moves. The hub keeps them in the registry, but no screen shows them yet.

### 11.4 Terminal commands

| Command | Action |
| --- | --- |
| `quarry new <name> [--force]` | Create an empty quarry plan. It also clears the site states, anchors and turtle registry, and hosts the new name. `--force` is needed when the plan has sites. Remotes must use the new quarry name |
| `quarry site add <site> <dim> [travelBase] [chunkBudget]` | Add a site in a dimension. Give `nil` as `travelBase` for the default lanes. Warns when the dimension has no limits |
| `quarry site budget <site> <chunks>` | Change the chunk budget of a site and print the chunks it needs |
| `quarry region add <site> <x1> <y1> <z1> <x2> <y2> <z2> [name] [priority]` | Add a cuboid region; refuses if it breaks the dimension limits; prints the sectors, bands, lanes and chunk count, and warns when the region overlaps an earlier one (5.1) |
| `quarry layout <site>` | Cut each region of the site around the earlier regions it overlaps, so no block is in two regions (5.1). Holders of a lease in a cut region get `REVOKE` |
| `quarry region remove <site> <name>` | Remove a region with no active lease |
| `quarry dock add <site> <x> <y> <z> <facing>` | Add a dock (optional). `facing` is 0=+Z 1=-X 2=-Z 3=+X |
| `quarry chunks <site>` | List the chunks to force-load with FTB Chunks (4.7) |
| `quarry status [site]` | Print the quarry, each site (state, progress, turtles, ETA), each region (priority, progress, failed sectors, skipped cells), anchor and dock counts, each turtle with its `NO_WORK` reason, and the computers on another commit |
| `quarry ores [list]` | Print the `playerOres` patterns (6.3.1) |
| `quarry ores add <pattern>` / `quarry ores remove <pattern>` | Add or remove a player ore pattern, for example `allthemodium:*_ore`. The hub sends the new list to every turtle at once |
| `quarry ores found [site]` | List the player ores that turtles found: site, x y z and block id |
| `quarry ores clear <site> [<x> <y> <z>]` | Remove one found ore, or all found ores of the site, after a player mined them |
| `quarry pause [site or id]` / `quarry resume [site or id]` | Pause or resume fleet, one site or one turtle. `resume` also clears recall and faults. When a wider pause covers the target of `resume`, that pause moves down one level: a fleet pause becomes a pause of each site, and a site pause becomes a pause of each other turtle in the site. The target then runs, and everything else stays paused |
| `quarry recall [site or id]` | Send turtles to Park, releasing their units with cursors |
| `quarry move <id> <site>` | Start the dimension move flow (4.5) |
| `quarry hints` | Show rebalance hints |
| `quarry retry <unit>` | FAILED to PENDING |
| `quarry recheck <site> [region]` | Make every band of the region (or of all regions of the site) PENDING again, with cursor 0 and skipped count 0, and open a finished site again. Holders of a lease in those regions get `REVOKE`. Turtles walk every band again: an empty cell costs one move and no dig, so they dig only blocks that are left or came back. The region gives out its sectors from the min corner until it is done again (rule 12 in 5.3). Site progress starts again from 0% |
| `quarry recheck <site> <region> <sector>` | The same for one sector (its index, as in `s12`), with no min-corner order. Only the holder of that sector gets `REVOKE` |
| `quarry relocate <id>` | The turtle reboots at its next safe point (with `pending` and `service` empty) and forgets its facing, so the boot takes the position from GPS and runs the facing check again (10.1). It keeps its unit, and a turtle in `FAULT` boots back into `FAULT` |
| `quarry forget <id>` | Remove a dead turtle, release its unit and dock leases now, and drop its queued commands |
| `quarry update [--ref <commit>]` | Update the hub from git, restart, then push the same commit to every turtle, anchor and viewer (12.4). Hub terminal only |
| `quarry abort [site]` | Recall and mark the site (or the quarry) finished |
| `quarry log [lines]` | Print the last lines of the hub log (default 15) |
| `quarry help` | List the commands |
| `quarry exit` | Stop the hub program |

The `quarry` prefix is optional at the `quarry>` prompt. The monitor also offers release and reboot for a single turtle (11.2); the terminal does not.

## 12. Code layout and deployment

### 12.1 Source tree

```
src/
  common/
    proto.lua      envelope, message constructors, validation, retry/ACK helper
    geom.lua       vectors, facing, Manhattan distance, serpentine cursor <-> cell, chunk coordinates
    dims.lua       built-in dimension limits, merge with config
    persist.lua    atomic save/load of serialized tables
    log.lua        ring-buffer log to file + optional terminal
    config.lua     defaults + merge with user config, config file paths
    client.lua     remote side of the protocol: hub discovery, requests with retry, receive loop, updater call, catch-up
  turtle/
    main.lua       state machine
    locate.lua     dimension probe, GPS fix, facing check, ender chest slot check
    nav.lua        pose, journaled moves, lane routing, collision backoff
    miner.lua      mine one unit from a cursor
    service.lua    ender chest unload and refuel, dock fallback, fuel estimate
    net.lua        hub discovery, heartbeat, queued sends
  hub/
    main.lua       boot, message handlers, fleet actions, push flow, parallel loops
    plan.lua       sites, regions, sectors, bands, sector records, progress, chunk lists
    scheduler.lua  eligibility rules, lease issue/renew/expire in live time, reconcile, dock queues
    sites.lua      site liveness, anchor registry, rates, ETAs, rebalance hints
    registry.lua   turtle and viewer records, turtle liveness
    ui.lua         monitor rendering and touch hit-testing
    cli.lua        terminal commands
  anchor/
    main.lua       GPS host loop, probe replies, hub heartbeat, update and reboot commands
  viewer/
    main.lua       snapshot display for pocket and desktop computers, operator keys
update.lua         git updater: role file lists, commit pinning, self-update, staged install (12.4)
install.lua        first install of a role: writes config, fetches update.lua, runs it at the hub's commit, writes startup.lua
README.md          short install guide
tests/
  run.lua          runner for the unit tests
  test_*.lua       unit tests for geom, dims, proto, plan, scheduler, sites, registry, ui
  sim/cc.lua       small CC: Tweaked emulator (only the APIs that CCQuarry uses)
  sim.lua          end-to-end run: hub, anchors, a viewer and 4 turtles in 2 dimensions, with reboots
  sim_update.lua   end-to-end run of install, update push, catch-up, a refused commit and rollback
docs/
  DESIGN.md
```

On a computer, the files go under `/ccquarry/`: `src/` (the role's files), `update.lua`, the role config (`hub.cfg`, `turtle.cfg`, `anchor.cfg` or `viewer.cfg`), the state file (`state` or `hub.state`) and the log (`hub.log`, `turtle.log`, `anchor.log` or `viewer.log`). Each program adds `/ccquarry/src/?.lua` to `package.path` and loads modules as `common.proto`, `hub.plan` and so on.

`plan.lua`, `scheduler.lua`, `sites.lua`, `registry.lua`, `dims.lua`, `geom.lua` and `proto.lua` have no dependency on CC APIs, so they are tested on desktop Lua 5.2 (the language level of CC: Tweaked). The tests pass the time in as an argument, so they can suspend and resume sites. The UI test draws to a recording monitor. `sim.lua` and `sim_update.lua` run the real programs of every role in the emulator. The mod behaviour (section 13.3) still needs a test world on the target modpack with an Overworld and an End site.

```
lua tests/run.lua
lua tests/sim.lua [-v]
lua tests/sim_update.lua [-v]
```

### 12.2 Configuration

The hub owns the config and sends each turtle its site's part in `WELCOME`, so turtles need only a few local values. `install.lua` writes the remote configs:

| File | Fields |
| --- | --- |
| `/ccquarry/turtle.cfg` | `name`, `key`, `probeChannel` (default 6470) |
| `/ccquarry/anchor.cfg` | `name`, `key`, `site`, `pos {x, y, z}`, `dim` (optional, 4.2), `probeChannel` (default 6470) |
| `/ccquarry/viewer.cfg` | `name`, `key`, `opKey` (optional operator key) |

The probe channel is a local value of turtles and anchors. The hub does not send it, so the `probeChannel` field in `hub.cfg` has no effect, and a changed channel must be set on every turtle and anchor.

When a config file has a list (for example `protect`), the list replaces the default list. Tables that are not lists merge field by field with the defaults. A hub with no `hub.cfg` uses the defaults and logs a warning.

```lua
-- /ccquarry/hub.cfg
{
  name = "main",
  key = "change-me",
  operatorKey = nil,            -- key that viewers need for OP; nil = viewers are read-only
  dims = {                      -- added to or overriding the built-in limits
    ["mymod:mining_world"] = { floor = 0, ceiling = 200 },
  },
  sector = { x = 8, z = 8 },
  sites = {                     -- read only when there is no hub.state (10.2)
    {
      name = "ow-north",
      dim = "minecraft:overworld",
      travelBase = nil,         -- default: highest region top + 2
      chunkBudget = 30,
      junk = nil,               -- nil = use the global junk list
      docks = {
        { x = 92, y = 74, z = -208, facing = 2 },
      },
      regions = {
        { name = "north-pit", min = { x = 96, y = -60, z = -208 }, max = { x = 159, y = 70, z = -145 }, priority = 1 },
      },
    },
    {
      name = "end-1",
      dim = "minecraft:the_end",
      chunkBudget = 20,
      docks = { { x = 1000, y = 72, z = 1000, facing = 3 } },
      regions = {
        { name = "outer-1", min = { x = 1008, y = 10, z = 1008 }, max = { x = 1055, y = 70, z = 1055 }, priority = 1 },
      },
    },
  },
  enderChests = { outputSlot = 15, fuelSlot = 16 },
  protect = { "minecraft:chest", "minecraft:barrel", "enderstorage:ender_chest", "computercraft:*" },
  junk = {},                    -- default for sites with no list; empty = keep everything
  junkEnabled = false,          -- junk is dropped only when this is true
  playerOres = {},              -- first list only; later, quarry ores add/remove (6.3.1)
  minFreeSlots = 1,
  refuelAt = 500,
  fuelReserve = 200,
  autoRefuel = true,
  heartbeat = 5,                -- seconds
  staleAfter = 20,              -- live seconds
  lostAfter = 120,              -- live seconds
  leaseTimeout = 600,           -- live seconds
  dockLeaseTimeout = 120,       -- live seconds
  siteSuspendAfter = 30,        -- seconds without any message from the site
  probeChannel = 6470,          -- not used by the hub (see above)
  whitelist = nil,              -- list of computer ids, nil = any id with the key
}
```

`install.lua hub` writes a first `hub.cfg` with `name`, `key`, `sector`, an empty `dims` and `sites`, `protect`, `junk` and `leaseTimeout`. A second install keeps the file and changes only `name` and `key`.

### 12.3 Installing and updating

1. Install the hub: `wget run https://raw.githubusercontent.com/wolfcomp/CCQuarry/master/install.lua hub`, reboot, then create the sites and regions. The installer fetches `update.lua` and runs `update hub`, which pins the latest commit of the branch (12.4).
2. For each site, run `quarry chunks <site>` and force-load the listed chunks with FTB Chunks. Allow fake players in the team settings.
3. Install 4 anchors per site: `install.lua anchor <site> <x> <y> <z> [dim]`. Each anchor registers with the hub.
4. At the base, place the receiving ender chests on the output and fuel frequencies, connect the output chest to storage and stock the fuel chest.
5. Install each turtle: place it in a claimed chunk of its site, put the output ender chest in slot 15 and the fuel ender chest in slot 16, and run `install.lua turtle`.
6. The turtle probes its dimension, locates itself, registers, gets a site and starts work. Add more turtles the same way at any time, in any site.
7. Optional: install a viewer with `install.lua viewer` on a pocket or desktop computer.

The installer of every role:

1. Asks for the quarry name and the key (the key is required). A viewer install also asks for an operator key, which can be empty.
2. Writes the role config (12.2) and the `ccquarry.role` setting.
3. Fetches `update.lua` from the branch URL with cache bypass, checks that it compiles, and saves it as `/ccquarry/update.lua`.
4. Runs `update <role>` (with `--ref` for remotes, see below).
5. Writes the startup wrapper as `startup.lua`. An existing `startup.lua` that is not the CCQuarry wrapper stays as it is, and the installer tells the operator to run the role program from it.
6. Offers to reboot.

Anchors, turtles and viewers install the hub's commit, not the branch tip: the installer looks up the hub, sends `CV_QUERY` (3 tries, 2 s each), reads `cv` from the reply and runs `update <role> --ref <cv>`. Only when no hub answers, or the hub has no commit, does it fall back to the latest commit. So a new computer joins on the same code as the fleet.

The default repository is `https://github.com/wolfcomp/CCQuarry`, branch `master`. To use a fork, run `update url <repository url> [branch]` before the first update.

### 12.4 Updates from git and the push flow

Code comes from a git repository over the CC: Tweaked HTTP API, with the same updater design as CCTaskList. The hub picks one commit, updates itself first, and then tells every other computer to install exactly that commit. Computers that miss the push catch up the next time they hear from the hub.

#### Updater

`update.lua` installs and updates every role. It keeps the file list of each role (`common/*` plus `hub/*`, `turtle/*`, `anchor/*` or `viewer/*`) and installs them under `/ccquarry/src/`, with the repository layout below `src/`.

| Command | Action |
| --- | --- |
| `update <role>` | Install the files of `hub`, `turtle`, `anchor` or `viewer`, plus the updater |
| `update` | Update the files of the role already on this computer |
| `update check` | List new and changed files, write nothing |
| `update ref` | Print and return the latest commit of the branch (GitHub API) |
| `update version` | Print and return the commit installed on this computer |
| `update url [<url> [branch]]` | Show or set the repository and branch (settings `ccquarry.update_url`, `ccquarry.update_branch`) |
| `--ref <commit, branch or tag>` | On any form: pull that exact version instead of the branch tip |

The role of a computer is kept in the `ccquarry.role` setting.

Rules:

- **Commit URLs, not branch URLs.** `raw.githubusercontent.com` serves old copies of a branch for minutes after a push. The updater asks the GitHub API for the commit of the branch tip (or of the given branch or tag) and downloads `raw.githubusercontent.com/<user>/<repo>/<commit>/...`, which can never be stale. A `--ref` that is already a 40-digit commit needs no API call. When the API is not available (rate limit), the updater uses the branch or tag URL with `no-cache` headers and a unique `?nocache=` query string.
- **Other hosts.** For a repository that is not on GitHub, the updater maps GitLab, Gitea and Forgejo (Codeberg) page URLs to their raw form, and takes any other URL as a raw base URL. It always uses the cache bypass there, because it cannot pin a commit.
- **Self-update first.** The updater downloads `update.lua` before any other file (not for `update check`). If it changed, the updater compiles it with `load`, writes it, and runs the new copy with `--self-updated --ref <commit> <role>`. So file lists and URL handling always come from the commit that is being installed, and both halves of the run use the same commit.
- **All or nothing.** The updater downloads every file of the role and compiles each one before it writes any of them. It writes them to `/ccquarry/src.new/` and then swaps directories: `src` to `src.old`, `src.new` to `src`, then deletes `src.old`. A boot that finds `src.old` and no `src` moves `src.old` back (the updater and the startup wrapper both do this). A failed fetch or compile leaves the old version in place, so a turtle never runs a new `nav.lua` next to an old `proto.lua`.
- **No stray files.** A file in `src` that is not in the role's list (for example from an earlier install of another role) counts as a change. The swap removes it.
- **Safe refs.** A `--ref` that arrives over rednet must match `^[%w%._%-/]+$` and must not contain `..`, so it cannot change the shape of the URL.
- **Version record.** After a successful run at a commit, the updater saves the 40-digit commit in the `ccquarry.version` setting. After a run at a branch or tag name it clears the setting, because a name does not pin file contents. This setting is the `cv` that the computer sends in every message (9.2).
- **Return value.** The updater returns the number of files that changed (0 when it is up to date, nil when it failed), so the role program knows if it must restart. A self-update adds 1 for `update.lua`.
- **Never touched:** `/ccquarry/state`, `/ccquarry/hub.state`, the role config files, the logs, `.settings` and `startup.lua`.

Only the hub calls the GitHub API in normal use. The API allows 60 requests per hour per server IP, and 32 turtles that each ask on every boot would use that up. Turtles, anchors and viewers run the updater with `--ref` set to the hub's commit, and they do not run `update` from `startup.lua`. Only a push with no commit (the hub has none) makes a remote resolve the branch tip itself.

**Startup wrapper.** The installer writes `startup.lua` once, and no update changes it. It runs the role program from `/ccquarry/src/<role>/main.lua` with `shell.run`, in a loop:

- When the program ends normally, the wrapper ends too, except when the program set `_G.ccquarryRestart` (the viewer does this after an update). Then it runs the program again.
- When the program fails, the wrapper does not drop to the shell. A remote opens the modem and listens for 120 s for `CMD{update, ref}` from the hub with the quarry name and key. It sends `ACK`, checks the ref, runs `update [--ref <ref>]`, and then runs the role again. With no command in 120 s, it runs the role again. The hub waits 10 s and runs its program again.

So `quarry update --ref <good commit>` also repairs computers that crash on boot, which matters for turtles in other dimensions that the operator cannot easily reach.

#### Push flow

```mermaid
sequenceDiagram
    participant Op as Operator
    participant Hub
    participant GH as GitHub
    participant A as Anchors
    participant T as Turtles
    Op->>Hub: quarry update
    Hub->>GH: latest commit of branch
    GH-->>Hub: commit c
    Hub->>GH: download files at c
    Hub->>Hub: swap files, pending_push = c, restart
    Hub->>Hub: boot on c, load hub.state
    Hub->>A: CMD update, ref c, one anchor per site at a time
    Hub->>T: CMD update, ref c
    T->>T: wait for the next safe point
    T->>GH: download files at c
    T->>T: swap files, reboot
    T->>Hub: HELLO, cv c, held unit
    Hub->>T: WELCOME, leaseCheck held
```

1. The hub runs `update ref` and gets commit `c`. If the API does not answer, the hub updates from the branch URL and pushes with no ref.
2. The hub runs `update --ref c`. If this fails, the push stops and no remote is told.
3. If files changed, the hub saves `c` in the `ccquarry.pending_push` setting (`-` when there is no commit), saves `hub.state` and reboots on the new code. Plan, leases and registry come back from `hub.state` (10.3). If no file changed, the hub skips the restart and starts the push at once.
4. On boot, the hub finds `pending_push`, clears it and starts the push. A crash or reboot between steps 3 and 4 only delays the push to the next hub boot.
5. The hub sends `CMD{update, ref = c}` to every turtle in its registry (`LOST` ones included) and to every viewer that sent `VIEW_HELLO`, with the normal `CMD` retry (9.4).
6. Per site, the hub sends the command to one anchor. When that anchor sends `ANCHOR_HELLO` with `cv = c`, the hub sends the command to the next anchor of the site. If the anchor does not come back on `c` within 300 s, the hub logs a warning and moves on to the next anchor. So each site keeps most of its anchors up for GPS and dimension probes.

The hub goes first so that remotes that reboot and connect again find a hub that already runs the new code and speaks the new protocol.

`quarry update` is a hub terminal command only. It is not in the rednet command set and not in the viewer, so no remote can start a fleet-wide update. `quarry update --ref <commit>` pushes a given commit, for example to roll back. Remotes always match the hub exactly, so a rollback moves them back too.

#### What a remote does with `CMD{update, ref}`

| Role and state | When it updates | Then |
| --- | --- | --- |
| Turtle in `MINE` | At the next safe point: between two cells, with `pending` and `service` empty | Save state with the cursor, keep the unit lease, run the updater, reboot |
| Turtle in `TRAVEL` | When it reaches its target cell | Same |
| Turtle in `SERVICE` | When the ender chest is back in its slot, or during a retry wait (`STORAGE_FULL`, `NO_FUEL_IN_STORAGE`) | Same |
| Turtle in `RETURN` or `DOCK` | During a wait for a dock or a dock retry, else at the next cell after the dock trip | Same |
| Turtle in `IDLE`, `PARK`, `PICKUP` or `FAULT` | At once | Same; the turtle stays where it is |
| Turtle in `LOCATE` or `REGISTER` | When boot has finished | Same |
| Anchor | At once | Run the updater, reboot |
| Viewer | At once | Run the updater, restart the viewer program |

Every remote ignores an update ref that fails the safe-ref check.

The turtle keeps its unit, because the update takes seconds and the lease lasts `leaseTimeout`. After the reboot, `startup.lua` resumes from the state file (10.1), `HELLO` shows the same held unit, and the hub replies `leaseCheck = "held"`. If the updater changed no file, the turtle does not reboot.

If the updater fails (HTTP disabled, GitHub not reachable, a file does not compile), the remote keeps running its current code. Turtles and anchors report `UPDATE_FAILED` (10.6). Viewers only log it.

#### Catch-up

A computer that is off, in an unloaded chunk or in a `SUSPENDED` site misses the command. Every hub message carries the hub's commit in `cv` (9.2), so a remote that missed the push sees the difference on the next hub message it gets: `WELCOME` after a chunk reload, `ACK`, `NO_WORK` or a viewer snapshot.

When a remote gets a hub message whose `cv` is a 40-digit hex commit that differs from its own `ccquarry.version`, it acts as if it got `CMD{update, ref = cv}`. It tries the catch-up to a given commit once per run, so a commit that it cannot install does not cause an update loop. It tries again after its next reboot or when the hub moves to another commit. Turtles and anchors in a `SUSPENDED` site therefore update when the site comes back, with no operator step.

#### Code-version gate

The hub assigns no new unit to a turtle whose `cv` differs from its own. It replies `NO_WORK{reason = "code_mismatch"}`, and that reply also starts the catch-up. The hub still accepts `PROGRESS`, `UNIT_DONE` and `RELEASE` from any commit, so a held unit is never lost because of a version change. So two code versions never take new work at the same time.

The gate and the catch-up need a commit. If the repository is not on GitHub, or the hub was never updated from GitHub, the hub has no `cv`, and nothing is gated or caught up.

#### Compatibility rule

An old remote must always be able to learn the new commit. So the parts of the protocol that the update path uses must stay the same in every version:

- the envelope fields `t`, `q`, `seq`, `key`, `cv` and `re`,
- the messages `HELLO`, `WELCOME`, `ACK`, `NO_WORK`, `ANCHOR_HELLO`, `CV_QUERY` and `CMD{update, ref}`.

Every computer accepts these from a sender with any protocol version `v` (a `CMD` only when it is `update`), and ignores all other messages with the wrong `v`. The installer and the startup wrapper build their `CV_QUERY` and `ACK` messages by hand with `v = 3`. The compatibility rule keeps them valid after a change of `v`. A change to the format of the turtle state file must include code in the new version that reads the old format, because the turtle resumes its held unit from that file after the reboot.

The monitor overview shows the hub's commit (first 7 digits) and the count of turtles and anchors on another commit, for example `Code 66c0ea7 (3 behind)`. `quarry status` lists them by id. Viewers are not counted.

## 13. Risks, decisions and verification

### 13.1 Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| FTB Chunks stops force-loading (offline team, budget reached) | The site stops | Site `SUSPENDED` state and live-time leases keep all work safe; the monitor shows it; budget check on `region add` |
| A turtle leaves the claimed chunks | That turtle stops until reload | `quarry chunks` covers regions and lanes; the scheduler gives no unit whose route leaves the listed chunks, and sends a turtle outside them into the region first (4.7) |
| FTB Chunks claim protection blocks fake players | Turtles cannot dig or place chests | Team setting in the setup checklist; `NO_PERMISSION` fault names the block |
| Main storage full or fuel frequency empty | All turtles stop at once | Quarry-wide alert on the monitor; turtles wait in place and retry |
| An ender chest is lost (dig fails, wrong slot) | That turtle cannot service in place | `service` journal recovers after reboot; `CHEST_LOST` fault; dock fallback |
| All anchors of a site fail while its turtles run | Turtles report `NO_ANCHOR` on next boot and do not dig | Site stays `LIVE` from turtle heartbeats; use more than 4 anchors for redundancy |
| A turtle is moved by hand without `quarry move` | Its old unit is held until the turtle boots | Probe on every boot, `RELEASE{reason = "moved"}` (10.5) |
| Lane altitude crosses a structure | Turtles dig through it | `travelBase` is configurable per site; `protect` list; hub shows lane altitudes before start |
| Lava and water spill into the pit | Visibility, some items burn before pickup | Turtles are not damaged; optional "fill liquids" step per cell (place cobblestone into source blocks) as a later feature |
| Hub disk full or corrupted | Plan lost | Atomic writes; hub keeps the previous state file as `hub.state.bak` and loads it when the main file is broken; sector records keep the file small (5.2) |
| A broken commit is pushed | Every computer runs broken code | Each file must compile before any file is written; the hub updates first and stops the push if its own update fails; the startup wrapper listens for `CMD{update}` after a crash, so `quarry update --ref <good commit>` rolls back the whole fleet (12.4) |
| GitHub API rate limit (60 requests per hour per server IP) | The hub cannot resolve the branch tip | Only the hub calls the API; remotes use commit URLs; fallback to the branch URL with cache bypass |

### 13.2 Decisions

The open questions of revision 2 are answered. This table records each answer and how the design uses it.

| Question | Answer | Effect on the design |
| --- | --- | --- |
| Minecraft and CC: Tweaked versions | Minecraft 1.21.1 and CC: Tweaked 1.120.2 | Target line; dimension limits in 4.3; verification items 1 and 2 in 13.3 |
| Mod for turtles to use portals | No | Dimension moves stay an operator step (4.5) |
| Chunk-loading method | FTB Chunks | Section 4.7, `quarry chunks`, `chunkBudget`, `NO_PERMISSION` fault |
| Mining near the Nether roof | Nether is not a dimension that is required to take account of | Nether limits, examples and hazards removed; the Nether can still be configured as a plain dimension |
| Item delivery from other dimensions | Ender Chests from EnderStorage | In-place service with two ender chests per turtle (section 8); docks become a fallback |
| Fleet size above 32 | No | 32 turtles is the design limit (1.1, 9.4) |
| Non-cuboid regions | Regions should be based on cubes due to the simpler scheduling it makes | Regions are single cuboids; a site can hold several (non-goal in 1.2) |

### 13.3 Verification in a test world

These items are facts about the mods that the design depends on. Each must be checked in a test world on the target modpack before the milestone that needs it.

| # | Check | Needed by | If it fails |
| --- | --- | --- | --- |
| 1 | `modem_message` gives `nil` distance for an ender modem message from another dimension, on CC: Tweaked 1.120.2 | Milestone 3 | Replace the probe with a per-site config value set at install time, checked against GPS bounds |
| 2 | A turtle can place, use and dig back an EnderStorage ender chest, and the chest keeps its frequency | Milestone 5 | Use docks as the main service path |
| 3 | Turtles can dig and place in an FTB Chunks claim with the fake player setting enabled | Milestone 4 | Find the matching FTB Chunks team or server setting |
| 4 | FTB Chunks force-loading keeps a site running with no player in that dimension, and its behaviour when the team is offline | Milestone 6 | Document the required server setting; rely on `SUSPENDED` |
| 5 | The server's CC: Tweaked HTTP rules let computers in every dimension reach `raw.githubusercontent.com` and `api.github.com` | Milestone 9 | Serve the files from the hub over rednet in chunks, with the same push, catch-up and gate rules |

## 14. Milestones

1. **Single miner.** `geom`, `persist`, `nav` with journaled moves, `miner` for one unit, local config, no network. Reboot-resume works.
2. **Hub and protocol.** `proto` with retry/ACK, `registry`, heartbeat, terminal `status`. Turtles register and report.
3. **Anchors and dimensions.** Verification 1. `anchor` program (GPS host + probe + heartbeat), `locate.lua`, `dims.lua`, site model in `plan.lua`. Turtles know their dimension and get a site.
4. **Multi-turtle scheduling.** Verification 3. `scheduler` with all rules in 5.3, lane routing per site, collision backoff, `BLOCKED`/`YIELD`, `quarry chunks`.
5. **Service.** Verification 2. Ender chest unload and refuel in place with the `service` journal, fuel estimate, auto-refuel, dock fallback and dock leasing.
6. **Fault tolerance.** Verification 4. Live-time leases, site suspension, `REVOKE`, hub restart reconcile, self-park rule, moved-turtle detection.
7. **Cross-site operation.** `quarry move` flow, `PICKUP` state, rebalance hints.
8. **Monitor UI.** Overview and site pages, maps, alert line, touch controls, metrics, viewer program.
9. **Distribution.** Verification 5. `update.lua` with commit pinning, self-update and staged install; installer for all roles; startup wrapper; `quarry update` push flow, catch-up and code-version gate.

Status at revision 5: the repository has code for all nine milestones, and the emulator tests (12.1) cover them. These items are still open:

- The checks of 13.3 need a test world on the target modpack.
- The monitor does not show chunk-loading coverage. `quarry chunks` and `quarry region add` report it.
- No screen shows the 5-minute site rate or the per-turtle totals (11.3).
- The "fill liquids" step (13.1) is not built.
