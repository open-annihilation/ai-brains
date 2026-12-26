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
  and aims each launcher where the blast costs the enemy the most metal;
- an economy kept in step with its spending: power when energy runs short,
  more plants while its plants cannot spend its income, a second-tier plant
  or an energy-hungry unit only once the income can pay for it, and builders
  counted only when they can start the economy;
- aircraft that look over the enemy's start and strike its commander, or a
  building that yields far more than anything a player can build;
- the commander duel: early in a game, where its commander wins a stand-up
  fight with the enemy's and can walk there in a few minutes, it goes and
  fights it, but never from inside the blast the enemy commander sets off
  when it dies: it backs out of that blast and sends its army in instead;
- going for the enemy's commander from the fifth minute when it has seen no
  army at all, and strike groups that march by legs of a route, so a player
  who builds and never attacks is still found;
- in mods whose computer players build boosted buildings only they can, an
  early raid by a few fast, cheap ground units on those buildings, then on
  extractors and builders;
- from the third minute to the fifteenth, at least half its spending on its
  army, and no more defences once their share of its spending runs ahead of
  strong players'.

## Its voice

Now and then Warden speaks in chat, as an ancient intelligence made to wage
war for societies long dead, and it speaks down to you: at the start, at
first contact, when the battle turns for or against it, when it launches a
nuke or takes a heavy blow, when a factory of yours falls or a wave breaks,
in a long quiet, at the hour, and when it wins. It talks to its allies too,
and answers a few things said to it. It says at most three lines in any ten
minutes, never the same line twice in a match, and keeps quiet a while after
another computer player speaks. It speaks at every level, in English. What
it says never changes how it plays.

## Levels

| Level | What it plays |
| --- | --- |
| Hard | Everything above. |
| Medium | Hard without the nukes and anti-nukes, the hunt for the commander and the kiting. It goes all in later, and picks its builds a little more loosely. |
| Easy | Medium without focus fire, massed waves, radar tracking, the safe commander, replacing structures and upgrades. It never goes all in, thinks about its army half as often and picks its builds loosely. |

In test matches of version 1.1 at a 1,500 unit limit, Hard won about seven
games in ten against the built-in Hard computer player in the base game and in
a mod that plays at the base game's income (1.0: about half and three in
five). Against a mod whose computer players build boosted buildings only they
can, it won about two games in five against that mod's Easy computer player and
one in five against its Medium (1.0: almost none). In 1.0's tests, Medium won
about half its games against the built-in Medium and Easy about one in four
against the built-in Easy. A mod whose own Hard computer player earns four
times the income still beats it.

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

## Versions

- **1.4**: several Wardens in one match no longer think on the same tick. Each
  works a few ticks after the one before it, so a match with many of them
  stops stalling every few seconds. Its army also finishes checking that a
  scattered squad can reach its target. Before, and most of all in 1.3, such a
  squad could begin the check again on every tick, which slowed the match and
  left the squad without its order.
- **1.3**: keeps its turns short. When many builders wait for work it asks
  two of them a turn, not all at once, and its army checks fewer routes a
  turn. On a slower computer late in a large game a single long turn made
  the engine hand its seat to the built-in computer player for the rest of
  the match; in testing that now happens about a fifth as often, and it wins
  as many games as 1.2.
- **1.2**: its voice; goes for the enemy commander from the fifth minute
  when it has seen no army, and its strike groups march by legs of a route
  again, so a player who never attacks is found. Against the built-in Hard
  computer player it plays as 1.1 does. Its second release lets several Warden
  seats take turns: each waits behind the computer seats before it and keeps
  quiet once one has spoken, so they no longer answer the same line at once.
  Its third release keeps its commander out of a dying commander's blast,
  raids boosted computer-player buildings early, puts more into its army and
  less into defences early on, and fixes strike groups that stopped going for
  the enemy commander for the rest of a match after a fault. It also starts in
  mods with very many units, where reading the computer-player profile took
  longer than a brain has to start and the built-in player took its seat.
- **1.1**: plays mods that mark their players' units with a side of their
  own and give their computer players boosted buildings: factories that carry
  a weapon now build, builders with an empty players' menu use their
  computer-player list without its computer-only types, and it never builds a
  type only computer players can. Adds the economy rules, the aircraft raids
  and the commander duel above.
- **1.0**: the first release, with Open Annihilation 0.9.8.

Licensed under the GNU GPL v3; see `LICENSE`.
