<!--
SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
SPDX-License-Identifier: GPL-3.0-only
-->

# Warden

Warden is a computer player for [Open Annihilation](https://github.com/open-annihilation/open-annihilation)
that learned to play Total Annihilation from thousands of recorded games
between strong players. By SteveG.

## How it plays

Neural networks trained on those games make its big decisions:

- **what to build**, scored over every builder's menu at each pick;
- **its plan**: how much to spend on economy, army and tech as the game goes;
- **where its defences stand**, on the lanes and high ground the enemy comes by;
- **where its squads go**, when its strike groups launch and where they head;
- **what the enemy has built** that it has not seen.

A formula fitted to the same games judges its chances: when they look poor
its strike groups come home, and when they look good it spends more on its
economy.

Rules of its own run the fight and the late game. Each rule reads the
units', weapons' and map's own numbers, so it plays any mod, not only the
base game:

- focus fire on damaged units, keeping a target rather than turning a slow
  turret away from it;
- kiting: a unit that outranges a slower enemy steps back to keep its range;
- the hunt for the enemy commander, as a target and for its strike groups;
- a commander kept safe once the battle is underway, walking back behind its
  base when radar shows an enemy near;
- massed waves when its army is large, and broken waves that come home to
  join the next;
- upgrades, and better extractors and structures in place of weaker ones as
  the game grows;
- late in a game, nuclear launchers and anti-nukes: it stocks their missiles
  and aims each launcher where the blast costs the enemy the most metal.

## Levels

| Level | What it plays |
| --- | --- |
| Hard | Everything above. |
| Medium | Hard without the nukes and anti-nukes, the hunt for the commander and the kiting. It goes all in later, and picks its builds a little more loosely. |
| Easy | Medium without focus fire, massed waves, radar tracking, the safe commander, replacing structures and upgrades. It never goes all in, thinks about its army half as often and picks its builds loosely. |

In test matches at a 1,500 unit limit, in the base game and in a mod that
plays at the base game's income, Hard won about two games in three against the
built-in Hard computer player, Medium about half its games against the built-in
Medium, and Easy about one in four against the built-in Easy. A mod whose own
Hard computer player earns four times the income still beats it.

## Using it

Warden needs Open Annihilation 0.9.8 or later. Install it from the Library's
**Brains** tab, or open a packed `.oabrain` with the game, then choose it for
a computer seat in the skirmish setup or the battle room, at Easy, Medium or
Hard.

To pack and check this folder yourself:

```sh
oa-tool brain pack warden --out warden.oabrain
oa-tool brain check warden.oabrain --game-dir /path/to/totala --level learned
```

## What is in the folder

- `oabrain.yaml`: the manifest, with the levels and the options.
- `brain.lua` and `lua/`: the player, in Lua. It began as a copy of the
  engine's Classic brain, and the networks and rules above took over its
  decisions one by one.
- `nets/`: the trained networks, as `.oann` files the engine runs. Seven of
  the ten play; `value`, `key` and `matchup` stay idle, because simpler fits
  did as well in testing.
- `lua/*table.lua`: tables fitted to the same recorded games, such as where
  strong players keep their commander and how dear their armies and fleets
  are at each minute.

Licensed under the GNU GPL v3; see `LICENSE`.
