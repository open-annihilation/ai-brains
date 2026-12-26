-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The networks beside production, and what the seat does with them
-- (README.md, "The networks in play"). At a network level, with the
-- package's networks loaded:
--
--   key       (key.lua)       every unit type's 32-number key, a slice a
--             tick from the first turn, ready before the enemy network
--             first runs (tick 452); until then that network reads zeros
--   strategy  (strategy.lua)  every 300 ticks: the plan's spending split
--             steers the production draw; its posture holds the strike
--             groups at home on "defend" only when DEFEND_HOLDS
--   value     (value.lua)     every 300 ticks: the chance of winning; a
--             low chance pulls the strike groups home (retreat), a high
--             one tilts spending toward economy (expansion); with
--             `net_value` "commander", only once the seat has seen an
--             enemy, and the baseline counts a commander at one metal
--   enemy     (enemy.lua)     every 300 ticks: the enemy's force by role;
--             it weights what the production draw counters, and the seen
--             centroid (or the map centre) is where its army is
--   matchup   (matchup.lua)   the exchange of an option against each enemy
--             type it counters, corrected by the fight lab's network
--   army      (army.lua)      every 60 ticks: where each squad goes; a unit
--             it orders is left alone by Classic's tasks for a while
--
-- Strategy, value, enemy and army each have an option, `net_<id>`, on by
-- default; a measurement copy turns one off (`pack.py --option`). Key and
-- matchup are off whatever the options (plan.OFF): the arena did not show
-- them ahead of zeros and of the fight lab's table (README.md, "Wiring,
-- measured"; decision 48), and their two option slots went to the tactical
-- layer (R11, tactics.lua). A network an option leaves on that the package
-- does not carry raises (required.lua): the part is never quietly off.
--
-- At every network level, networks on or off, the strike groups and the
-- commander play front.lua's rules (README.md, "Finishing the game"): by
-- default Classic's, passing over what no unit can reach, and with the
-- package options the ratio launch (which can read the enemy picture's
-- projected metal), the pull-back, the late launch and the commander's
-- radius; with R12's option `defence`, defend.lua's hold, hold point,
-- defences and strike after a wave breaks (README.md, "Defend, then
-- punish"). The tactical layer (tactics.lua, the option `tactics`, at
-- `commander` by default) then gives the groups' orders in a fight:
-- the commander's safety, gather, focus fire, repair and cover.
--
-- The plan's work in one turn is bounded so that the 250 millisecond rule
-- never stops the seat: the army network runs ARMY_PER_TURN squads a turn,
-- and none on the turns the 300-tick networks run; the strategy network's
-- terrain is read in `start` (plan.setup), not on the first turn.

local econ = require("econ")
local stagger = require("stagger")
local facts = require("facts")
local recorder = require("recorder")
local required = require("required")
local rows = require("rows")
local sight = require("sight")

local plan = {}

plan.IDS = {"key", "strategy", "value", "enemy", "matchup", "army"}
-- Networks that never run, whatever the options (decision 48, R11).
plan.OFF = {key = true, matchup = true}
plan.STEP = 300
-- The three 300-tick networks run on three turns, never on one: the state
-- is read on the first.
plan.STRATEGY_TICK = 150
plan.VALUE_TICK = 151
plan.ENEMY_TICK = 152
-- How strongly the plan's split moves the draw's mass per category: with
-- 1 the category's mass becomes the split; with 0.5, their geometric mean.
plan.SPLIT_WEIGHT = 0.5
-- The counter score's weight on an armed option's logit (log exchange).
plan.COUNTER_WEIGHT = 0.5
-- Value: below RETREAT the strike groups come home, above EXPAND spending
-- tilts toward economy by TILT (and below RETREAT toward the army). With
-- `net_value` "commander", neither acts before the seat has seen an enemy
-- (R04): until then the chance reads only the seat's own units and the
-- time (README.md, "The value baseline's commander").
plan.RETREAT = 0.3
plan.EXPAND = 0.65
plan.TILT = 0.1
-- Army first (R43 round 32): from ARMY_FIRST_FROM to ARMY_FIRST_UNTIL ticks
-- (minutes 3 to 15) the army's share of the strategy split is at least
-- ARMY_FIRST_SHARE (target_split).
plan.ARMY_FIRST_SHARE = 0.55
plan.ARMY_FIRST_FROM = 5400
plan.ARMY_FIRST_UNTIL = 27000
-- The army network: from this tick, once the seat remembers an enemy
-- (I09 trained on mid and late game squads, and a squad's destination
-- reads the enemies it remembers), and a unit it ordered is Classic's
-- again CLAIM ticks later.
plan.ARMY_FROM = 9000
plan.CLAIM = 120
-- Army network runs in one turn (each about 11 milliseconds and 9 million
-- operations on the laptop; four at once stopped a seat on a busy machine).
plan.ARMY_PER_TURN = 1

plan.on = {}
plan.active = false
plan.ready = false
plan.current = nil
plan.chance = nil
-- The tick the seat first remembered an enemy unit, or nil.
plan.enemy_seen = nil
-- Whether `net_value` is "commander" (plan.setup).
plan.commander_fix = false

-- Whether the value's tilt and retreat may act now.
local function value_acts()
    return not plan.commander_fix or plan.enemy_seen ~= nil
end
plan.projection = nil
plan.enemy_at = nil
plan.first_attack = nil
plan.counts = {strategy = 0, value = 0, enemy = 0, steered = 0, countered = 0, retreats = 0, holds = 0, army_orders = 0,
    errors = 0}

local modules = {}
local claimed = {}
-- Each option type's spending category (strategy.sort_type), read once.
local categories = {}
local sample = nil
local seat_state = nil
-- The strategy network's terrain, read in `start` until the first turn
-- takes it.
local strategy_terrain = nil

-- The strategy network's terrain: a 64 x 64 grid of water, height and
-- metal, as numbers, or nil with no match.
local function read_terrain()
    local terrain = brain.grid({"water", "height", "metal"}, 64)
    if terrain == nil then
        return nil
    end
    local values = {}
    local cells = terrain:totable()
    for at = 1, #cells do
        values[at] = cells[at]:tonumber()
    end
    return values
end

local function loaded(id)
    local ok, net = pcall(brain.network, id)
    if ok and net ~= nil then
        return net
    end
    return nil
end

-- Whether the options leave network `id` on: a toggle is a boolean and
-- `net_value` a choice ("none", "plain" or "commander"); an option the
-- seat was not given is on; a network of plan.OFF is never on.
function plan.wanted(options, id)
    if plan.OFF[id] then
        return false
    end
    local given = nil
    if type(options) == "table" then
        given = options["net_" .. id]
    end
    return given ~= false and given ~= "none"
end

-- Which networks run: a network level and the option not turned off; the
-- package must carry each of them.
function plan.setup(level, options, network_level)
    -- R43 round 20: the level's features (levels.lua), before any module reads its options.
    options = require("levels").apply(level, options)
    plan.on = {}
    plan.active = network_level == true
    plan.level = level
    -- R12's rules (defend.lua), R21's (placement.lua) and R13's (finish.lua),
    -- at a network level only.
    require("defend").setup(options, plan.active)
    require("placement").setup(options, plan.active)
    require("finish").setup(options, plan.active)
    -- R43 round 31 (early raid): the early ground raid (raid.lua), at a network level only.
    require("raid").setup(plan.active)
    if not network_level then
        return
    end
    -- The strike groups' and the commander's options (front.lua), and the
    -- tactical layer's (tactics.lua).
    require("front").configure(options)
    require("tactics").configure(options)
    for _, id in ipairs(plan.IDS) do
        if plan.wanted(options, id) then
            if loaded(id) == nil then
                required.fail("network", id, level)
            end
            plan.on[id] = true
        end
    end
    -- `net_value` "commander": the baseline counts a commander at
    -- value.COMMANDER_METAL, and the tilt and the retreat wait until the
    -- seat has seen an enemy (README.md, "The value baseline's commander").
    plan.commander_fix = type(options) == "table" and options.net_value == "commander"
    -- The terrain does not change, so it is read here, on the phase
    -- allowance: on the first turn it cost 24 milliseconds on Seven
    -- Islands (1,280 x 1,280 cells) on the laptop, and grows with the map's
    -- cells (R26).
    strategy_terrain = nil
    if plan.on.strategy then
        strategy_terrain = read_terrain()
    end
    if plan.on.key then
        local ok, spec = pcall(require, "keyspec")
        if not ok or type(spec) ~= "table" then
            plan.on.key = nil
        end
    end
end

local function module(id)
    local found = modules[id]
    if found == nil then
        found = require(id)
        modules[id] = found
    end
    return found
end

function plan.enabled(id)
    return plan.on[id] == true
end

-- On the first turn the seat owns a unit, after the facts are read.
function plan.first(game, me, start)
    seat_state = {game = game, me = me, start = start}
    if plan.on.key then
        local keys = module("key")
        keys.spec = require("keyspec")
        keys.begin(loaded("key"))
    end
    if plan.on.strategy then
        local values = strategy_terrain or read_terrain()
        strategy_terrain = nil
        local allies = me:allies()
        module("strategy").begin({
            types = facts.info,
            map = rows.map_values(),
            terrain = values,
            terrain_size = 64,
            players = facts.map.seats,
            allies = type(allies) == "table" and #allies or 0,
            route_values = rows.route_values,
        })
    end
    if plan.on.enemy then
        module("enemy").setup(game)
    end
    if plan.on.value then
        module("value").setup(plan.commander_fix)
    end
    if plan.on.matchup or plan.on.enemy then
        module("matchup").setup(plan.on.matchup and loaded("matchup") or nil)
    end
    if plan.active then
        module("front").setup(game)
        module("tactics").setup(game)
        local own, others = sight.starts()
        module("defend").begin(own, others)
        module("placement").begin(own, others)
        module("finish").begin()
        -- R43 round 31 (early raid): the early ground raid's starts and metal spots (raid.lua).
        module("raid").begin(me)
    end
    if plan.on.army then
        module("army").setup(game, {
            static_of = rows.static_of,
            static_names = rows.STATIC,
            memory = sight.sorted,
            economy = function(seat_me, tick)
                return recorder.economy_values(seat_me, tick)
            end,
            economy_read = recorder.economy_read_values,
            map_values = rows.map_values,
            held = function(handle)
                local held = plan.held
                -- R43 round 31 (early raid): the raid's units are its own (raid.lua), as a held unit is the tactical
                -- layer's.
                local raiding = plan.raiding
                return (held ~= nil and held(handle)) or (raiding ~= nil and raiding(handle))
            end,
            own_start = function()
                return seat_state.start
            end,
            network = loaded("army"),
            -- Level `record` records one army run in army.RECORD_EVERY.
            record = plan.level == "record",
        })
        module("army").PER_TURN = plan.ARMY_PER_TURN
    end
    plan.ready = true
end

-- The 300-tick picture: the state read once (strategy.read), then each
-- network on its own turn.
local function step_networks(me, tick)
    if tick < plan.STEP then
        -- The first picture comes at tick 450, after the keys (ready by
        -- about tick 280 in the largest package).
        return
    end
    local phase = stagger.of(tick) % plan.STEP
    if phase == plan.STRATEGY_TICK then
        sample = module("strategy").read(me, tick)
        sample.tick = tick
        if plan.on.strategy then
            local map = seat_state.game.map
            local width = (map.world_width or 0)
            local height = (map.world_height or 0)
            local made = module("strategy").run(sample, width, height)
            if made ~= nil then
                plan.current = made
                plan.counts.strategy = plan.counts.strategy + 1
            end
        end
    elseif phase == plan.VALUE_TICK and sample ~= nil then
        if plan.on.value then
            local chance = module("value").chance(sample, loaded("value"))
            if chance ~= nil then
                plan.chance = chance
                plan.counts.value = plan.counts.value + 1
            end
        end
    elseif phase == plan.ENEMY_TICK and sample ~= nil then
        local enemy = module("enemy")
        local keys = plan.on.key and module("key") or nil
        local picture = enemy.picture(sample, keys, plan.enemies(me), plan.on.enemy and loaded("enemy") or nil)
        plan.projection = picture
        plan.enemy_at = picture and picture.at or nil
        require("rows").set_enemy_picture(picture)
        if plan.on.enemy and picture ~= nil and picture.projected then
            plan.counts.enemy = plan.counts.enemy + 1
        end
        if plan.on.matchup or plan.on.enemy then
            module("matchup").set_enemies(picture)
        end
        sample = nil
    end
end

-- How many enemies the seat faces: the players that are neither the seat
-- nor its allies, beaten ones included, as the enemy trainer counts them.
function plan.enemies(me)
    local players = me:players()
    local count = 0
    if type(players) == "table" then
        for _, row in ipairs(players) do
            if row.player ~= me.player and row.allied ~= true then
                count = count + 1
            end
        end
    end
    return math.max(count, 1)
end

-- Every turn of a live seat at a network level, before Classic's tasks.
-- A network part that raises is turned off for the rest of the match and
-- the error printed once, so one part's fault never stops the seat
-- (`errors` in the status line counts them).
local function guarded(ids, work, ...)
    local ok, problem = pcall(work, ...)
    if not ok then
        plan.counts.errors = plan.counts.errors + 1
        for _, id in ipairs(ids) do
            plan.on[id] = nil
        end
        print("plan: " .. table.concat(ids, ",") .. " turned off: " .. tostring(problem))
    end
    return ok
end

local function army_turn(me, tick)
    local army = module("army")
    local orders_before = army.stats.orders
    army.turn(me, tick)
    local given = army.stats.orders - orders_before
    if given > 0 then
        plan.counts.army_orders = plan.counts.army_orders + given
        for id in pairs(army.last_ordered) do
            claimed[id] = tick
        end
    end
    army.last_ordered = {}
end

-- Every turn of a live seat at a network level, before Classic's tasks.
function plan.tick(me, tick)
    plan.now = tick
    if not plan.ready then
        return
    end
    if plan.enemy_seen == nil and sight.count() > 0 then
        plan.enemy_seen = tick
    end
    if plan.on.key and not module("key").ready then
        guarded({"key"}, module("key").advance)
    end
    if plan.on.strategy or plan.on.value or plan.on.enemy or plan.on.matchup then
        guarded({"strategy", "value", "enemy", "matchup"}, step_networks, me, tick)
    end
    if plan.on.matchup or plan.on.enemy then
        guarded({"matchup", "enemy"}, module("matchup").advance)
    end
    local phase = stagger.of(tick) % plan.STEP
    local networks_turn = tick >= plan.STEP and phase >= plan.STRATEGY_TICK and phase <= plan.ENEMY_TICK
    if plan.on.army and tick >= plan.ARMY_FROM and sight.count() > 0 and not networks_turn then
        guarded({"army"}, army_turn, me, tick)
    end
    if plan.active then
        local front = module("front")
        if front.active() then
            local ok, problem = pcall(front.guard, me, tick)
            if not ok then
                front.fault(problem)
            end
        end
        local defend = module("defend")
        if defend.on() then
            local ok, problem = pcall(defend.tick, me, tick)
            if not ok then
                defend.fault(problem)
            end
        end
        local placement = module("placement")
        if placement.sites_on() then
            local ok, problem = pcall(placement.tick, me, tick)
            if not ok then
                placement.fault(problem)
            end
        end
        if placement.limit_on() then
            local ok, problem = pcall(placement.reclaim, me, tick)
            if not ok then
                placement.fault(problem)
            end
            -- R43 round 8: better extractors on the spots of weaker ones, and slots from the least worth.
            ok, problem = pcall(module("replace").turn, me, tick)
            if not ok then
                placement.fault(problem)
            end
        end
        -- R43 round 18: the launchers' aim (nuke.lua).
        do
            local nuke = module("nuke")
            local ok, problem = pcall(nuke.turn, me, tick)
            if not ok then
                nuke.fault(problem)
            end
        end
        -- The tactical layer (tactics.lua) guards its own faults, and so
        -- does the finishing rules' turn (finish.lua).
        module("tactics").tick(me, tick)
        module("finish").tick(me, tick)
        -- R43 round 31 (early raid): the early ground raid (raid.lua), which guards its own faults.
        module("raid").turn(me, tick)
    end
end

-- A unit the tactical layer holds (tactics.lua: gone back for repair), or
-- nil: set by tactics.setup only when its repair rule is on.
plan.held = nil
-- An aircraft sent for the enemy commander (finish.lua), or nil: set by
-- finish.begin only when its `air` rule is on.
plan.striking = nil

-- A unit the transport task holds (transport.lua: a carrier, or cargo it is
-- loading or carrying), or nil.
plan.carrying = nil

-- R43 round 31 (early raid): a unit of the early ground raid (raid.lua), or nil: set by raid.begin.
plan.raiding = nil

-- Whether Classic's tasks leave this unit alone: the tactical layer holds
-- it, the finishing rules sent it for the enemy commander, or the army
-- network ordered it within the last CLAIM ticks.
function plan.claimed(unit, tick)
    local held = plan.held
    if held ~= nil and held(unit) then
        return true
    end
    local striking = plan.striking
    if striking ~= nil and striking(unit) then
        return true
    end
    -- A carrier of R38's transport task, or the cargo it holds (set by
    -- transport.install).
    local carrying = plan.carrying
    if carrying ~= nil and carrying(unit) then
        return true
    end
    -- R43 round 31 (early raid): a unit of the early ground raid (raid.lua).
    local raiding = plan.raiding
    if raiding ~= nil and raiding(unit) then
        return true
    end
    local at = claimed[unit.id]
    if at == nil then
        return false
    end
    if tick - at >= plan.CLAIM then
        claimed[unit.id] = nil
        return false
    end
    return true
end

-- The share of spending each category should take: the plan's split, or
-- the draw's own mass without it, tilted by the value network.
local function target_split(mass)
    local target = {mass[1], mass[2], mass[3]}
    local current = plan.current
    if current ~= nil then
        target = {current.split.economy, current.split.army, current.split.tech}
    end
    local chance = plan.chance
    if chance ~= nil and value_acts() then
        if chance >= plan.EXPAND then
            target[1] = target[1] + plan.TILT
        elseif chance <= plan.RETREAT then
            target[2] = target[2] + plan.TILT
        end
    end
    -- Army first (R43 round 32). From ARMY_FIRST_FROM to ARMY_FIRST_UNTIL ticks the army's share of the target
    -- is at least ARMY_FIRST_SHARE: one mod's computer player put about 5,600 metal into its army by minute ten
    -- in the seat's lost games against the seat's 2,000, three quarters of whose spending went to its economy and
    -- defences. ARMY_FIRST_SHARE 0 turns it off.
    local now = plan.now or 0
    if plan.ARMY_FIRST_SHARE > 0 and now >= plan.ARMY_FIRST_FROM and now < plan.ARMY_FIRST_UNTIL then
        local rest = target[1] + target[3]
        local least = plan.ARMY_FIRST_SHARE / (1 - plan.ARMY_FIRST_SHARE) * rest
        if target[2] < least then
            target[2] = least
            plan.counts.army_first = (plan.counts.army_first or 0) + 1
        end
    end
    local total = target[1] + target[2] + target[3]
    if total <= 0 then
        return nil
    end
    return {target[1] / total, target[2] / total, target[3] / total}
end

-- The scores a pick draws from, steered: each category's mass moves
-- toward the target split, and armed mobile options toward what counters
-- the enemy's force. `scores` are the network's, one per option; the
-- result is a new list (the network's are kept for the record).
function plan.steer(decision, scores)
    local ok, steered = pcall(plan.steer_scores, decision, scores)
    if ok then
        return steered
    end
    plan.counts.errors = plan.counts.errors + 1
    plan.on.strategy, plan.on.value, plan.on.enemy, plan.on.matchup = nil, nil, nil, nil
    plan.current, plan.chance = nil, nil
    print("plan: steering turned off: " .. tostring(steered))
    return scores
end

function plan.steer_scores(decision, scores)
    if not plan.ready or decision == nil or scores == nil then
        return scores
    end
    local use_split = plan.current ~= nil or plan.chance ~= nil
    local matchup = (plan.on.matchup or plan.on.enemy) and module("matchup") or nil
    local use_counter = matchup ~= nil and matchup.has_enemies()
    if not use_split and not use_counter then
        return scores
    end
    -- The category rule is strategy.lua's, from a type's numbers, whether
    -- or not the strategy network runs.
    local strategy = module("strategy")
    local count = #scores
    local best = -math.huge
    for at = 1, count do
        if scores[at] > best then
            best = scores[at]
        end
    end
    local weights, category = {}, {}
    local mass = {0, 0, 0}
    local total = 0
    for at = 1, count do
        local option = decision.options[at]
        local kind = categories[option]
        if kind == nil then
            local info = facts.info[option]
            kind = info ~= nil and strategy.sort_type(info).category or 0
            categories[option] = kind
        end
        category[at] = kind
        local weight = math.exp(scores[at] - best)
        weights[at] = weight
        total = total + weight
        if kind > 0 then
            mass[kind] = mass[kind] + weight
        end
    end
    local out = {}
    for at = 1, count do
        out[at] = scores[at]
    end
    if use_split and total > 0 then
        local shares = {mass[1] / total, mass[2] / total, mass[3] / total}
        local target = target_split(shares)
        if target ~= nil then
            for at = 1, count do
                local kind = category[at]
                if kind > 0 and shares[kind] > 0 and target[kind] > 0 then
                    out[at] = out[at] + plan.SPLIT_WEIGHT * (math.log(target[kind]) - math.log(shares[kind]))
                end
            end
            plan.counts.steered = plan.counts.steered + 1
        end
    end
    if use_counter then
        local values, sum, armed = {}, 0, 0
        for at = 1, count do
            local value = matchup.counter(decision.options[at])
            if value ~= nil then
                values[at] = value
                sum = sum + value
                armed = armed + 1
            end
        end
        if armed > 1 then
            local mean = sum / armed
            for at, value in pairs(values) do
                out[at] = out[at] + plan.COUNTER_WEIGHT * (value - mean)
            end
            plan.counts.countered = plan.counts.countered + 1
        end
    end
    return out
end

-- Whether a strike group of `count` units attacks now: nil leaves Classic's
-- rule (count above min_size, and attacking or at the launch size). A low
-- chance of winning calls every group home (retreat); with `net_value`
-- "commander", once the seat has seen an enemy. The strategy's
-- posture holds the groups at home on "defend" only when DEFEND_HOLDS:
-- the first wiring also launched a group at half Classic's size on
-- "attack" and sent a group with no enemy in sight to the plan's target
-- cell, and it lost matches Classic's rule won (README, "The networks in
-- play").
plan.DEFEND_HOLDS = false

function plan.attack(task, count)
    if not plan.ready then
        return nil
    end
    local chance = plan.chance
    if chance ~= nil and value_acts() and chance <= plan.RETREAT then
        if task.attacking ~= 0 then
            plan.counts.retreats = plan.counts.retreats + 1
        end
        return false
    end
    local current = plan.current
    if plan.DEFEND_HOLDS and current ~= nil and count > task.min_size and current.posture == "defend" then
        plan.counts.holds = plan.counts.holds + 1
        return false
    end
    return nil
end

-- A strike group launched (strike.lua): the first launch's tick is the
-- army's timing in the status lines.
function plan.note_attack(tick)
    if plan.first_attack == nil then
        plan.first_attack = tick
    end
end

-- The seat's finished army units (armed, moving, not builders) and its
-- extractors, for the status lines.
local function army_and_extractors()
    if seat_state == nil then
        return 0, 0
    end
    local list = seat_state.me:units()
    local army, extractors = 0, 0
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and econ.is_finished(unit) then
            if info.dps > 0 and info.mobile and not info.is_builder and not info.is_commander then
                army = army + 1
            elseif info.extractor then
                extractors = extractors + 1
            end
        end
    end
    return army, extractors
end

-- One status-line part.
function plan.status()
    local keys_ready = "-"
    if plan.on.key then
        local keys = module("key")
        keys_ready = keys.ready and tostring(keys.ready_tick or 0) or "no"
    end
    local on = {}
    for _, id in ipairs(plan.IDS) do
        if plan.on[id] then
            on[#on + 1] = id
        end
    end
    local current = plan.current
    local matchup = modules.matchup
    local army_count, extractor_count = army_and_extractors()
    return string.format(
        "nets %s keys %s plans %d posture %s chance %s pictures %d steered %d countered %d pairs %d/%d"
            .. " retreats %d holds %d army runs %d orders %d errors %d army %d extractors %d first_attack %s %s",
        #on > 0 and table.concat(on, ",") or "none",
        keys_ready,
        plan.counts.strategy,
        current and current.posture or "-",
        plan.chance and string.format("%.2f", plan.chance) or "-",
        plan.counts.enemy,
        plan.counts.steered,
        plan.counts.countered,
        matchup and matchup.stats.network or 0,
        matchup and matchup.stats.pairs or 0,
        plan.counts.retreats,
        plan.counts.holds,
        modules.army and modules.army.stats.runs or 0,
        plan.counts.army_orders,
        plan.counts.errors,
        army_count,
        extractor_count,
        plan.first_attack and tostring(plan.first_attack) or "-",
        plan.active and (module("front").status() .. " " .. module("defend").status() .. " " .. module("placement").status()
            .. " " .. module("replace").status() .. " " .. module("tactics").status() .. " " .. module("finish").status()
            .. " " .. module("raid").status()) or "front off"
    )
end

return plan
