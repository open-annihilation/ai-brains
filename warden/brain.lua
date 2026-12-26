-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Learned: Classic's seat, with the choice of what to build taken over by
-- the level (choice.lua) and a recorder of every decision (recorder.lua).
--
-- Classic's part: the squad sort's countdown and one task per squad. Each
-- task's first act is to set the tick it runs on next. Structures,
-- construction and an armed factory's tick then choose builds and sites.
-- Strike groups recruit and attack, rallies follow them, the aircraft wing
-- scouts or raids, and the siege searches and attacks a point.
--
-- The learned part, on top:
--   each turn, before Classic's tasks
--                    at a network level, the builders the due structures
--                    and construction tasks will ask are named, and their
--                    menus are scored together (choice.prepare)
--   the first turn the seat owns a unit
--                    the menus, the map's facts, the match record
--   tick < 600       the seat count is brought up to date
-- The ticks below are the seat's own (stagger.lua): the match's for its first
-- computer seat, a few ticks later for each one after it.
--   tick % 30 == 7   the enemies in sight are remembered
--   tick % 300 == 0  a state record, when recording
--   from tick 0      at a network level, at record and on a replay seat,
--                    the routes to the nearest enemy start (routes.lua),
--                    two slices a turn until ready, or worked out in start
--                    and given on the turn those slices would finish; a
--                    network pick waits for them, at most ROUTE_WAIT_TICKS
--   every turn       at a network level, the other networks (plan.lua):
--                    the keys a slice a tick until ready; the strategy,
--                    value and enemy networks every 300 ticks (ticks 150,
--                    151 and 152 of each 300); the army network every 60
--                    ticks once the seat remembers an enemy, from tick 9,000
-- On a replay seat Classic's tasks do not run; the seat records the builds
-- its recorded player started (shadow.lua).

local air_raid = require("tasks.air_raid")
local army = require("army")
local stagger = require("stagger")
local choice = require("choice")
local construction = require("tasks.construction")
local econ = require("econ")
local facts = require("facts")
local finish = require("finish")
local knowledge = require("knowledge")
local net = require("net")
local opening = require("opening")
local plan = require("plan")
local profile = require("profile")
local raid = require("raid")
local rally = require("tasks.rally")
local recorder = require("recorder")
local report = require("report")
local required = require("required")
local rng = require("rng")
local routes = require("routes")
local rows = require("rows")
local shadow = require("shadow")
local siege = require("tasks.siege")
local sight = require("sight")
local squads = require("squads")
local strike = require("tasks.strike")
local structures = require("tasks.structures")
local transport = require("transport")
local types = require("types")
local voice = require("voice")
local water = require("water")
local rules = require("rules")

local hooks = {}

local function toward_zero_half(whole)
    if type(whole) ~= "number" then
        return 0
    end
    local value = math.tointeger(whole)
    if value == nil then
        value = math.modf(whole)
    end
    if value < 0 then
        return -((-value) // 2)
    end
    return value // 2
end

local function signed32(value)
    local bits = value & 0xFFFFFFFF
    if bits >= 0x80000000 then
        return bits - 0x100000000
    end
    return bits
end

-- Map centre in 16.16, from half the world width and height in whole units.
local function map_centre(game)
    local width = 0
    local height = 0
    local map = game.map
    if type(map) == "userdata" or type(map) == "table" then
        width = map.world_width or 0
        height = map.world_height or 0
    end
    return {
        x = signed32(toward_zero_half(width) * 65536),
        y = 0,
        z = signed32(toward_zero_half(height) * 65536),
    }
end

local function point_of(centre)
    return {x = centre.x, y = centre.y, z = centre.z}
end

local function blank(squad)
    return {
        kind = "none",
        squad = squad,
        next = 0,
        min_size = 0,
        launch = 0,
        merge_radius = 0,
        source = 0,
        attacking = 0,
        every = 0,
        run = function() end,
    }
end

-- The route helper whole, in `start` (R26). On the largest maps one slice
-- (a `map:route` search) took up to 150 milliseconds of processor time on
-- the laptop, and two a turn stopped a seat on a busy computer. In a match
-- the starts are known in `start`, and the helper gives the answer its
-- slices give from tick 0 (the same terrain and starts). Returns the slices
-- it took, or nil when the answer is not known, with the helper begun again
-- for the turns (a replay seat, whose starts come with its commanders).
local START_SLICES_MOST = 1000

local function routes_in_start()
    for slices = 1, START_SLICES_MOST do
        if routes.advance() then
            local answer = routes.result
            if answer ~= nil and answer.known == 1 then
                return slices
            end
            break
        end
    end
    routes.begin()
    return nil
end

function hooks.start(game, me, saved)
    if hooks.seat ~= nil then
        -- A second start reloads the profile. The grids, the tasks and the
        -- metal spots stay, and this start draws nothing.
        profile.reload(hooks.seat)
        return
    end
    -- A package for play carries every network and table its options need
    -- (decision 83, required.lua): at a level that plays it raises, naming
    -- each piece it lacks, and the seat is not seated. Classic's rules play
    -- only at the level `classic`, by name; a replay seat plays nothing.
    required.check(me.level, me.options, me.replay == true)
    if saved ~= nil then
        -- A saved seat is accepted. This timetable does not apply it.
        -- A loaded game starts in a new seat, so saved is nil and the
        -- timetable below is the same one a new game builds.
    end
    local loaded_rules = rules.load(game)
    local seat = {
        player = me.player,
        me = me,
        game = game,
        sort_countdown = 30,
        moved = {},
        rules = loaded_rules,
        types = types.load(game),
        tasks = {},
    }
    for index = 0, 9 do
        seat.tasks[index] = blank(index)
    end
    local wave = loaded_rules.attack_wave
    seat.tasks[1].kind = "structures"
    seat.tasks[1].every = 30
    seat.tasks[2].kind = "strike"
    seat.tasks[2].min_size = 3
    seat.tasks[2].launch = wave
    seat.tasks[2].merge_radius = 20000
    seat.tasks[2].source = 3
    seat.tasks[2].every = 300
    seat.tasks[3].kind = "rally"
    seat.tasks[3].source = 2
    seat.tasks[3].every = 150
    seat.tasks[4].kind = "construction"
    seat.tasks[4].every = 90
    if loaded_rules.squad5_factory_tick then
        seat.tasks[5].kind = "structures"
        seat.tasks[5].every = 30
    else
        seat.tasks[5].kind = "idle"
    end
    seat.tasks[6].kind = "strike"
    seat.tasks[6].min_size = 3
    seat.tasks[6].launch = wave
    seat.tasks[6].merge_radius = 50000
    seat.tasks[6].source = 7
    seat.tasks[6].every = 300
    seat.tasks[7].kind = "rally"
    seat.tasks[7].source = 6
    seat.tasks[7].every = 150
    seat.tasks[8].kind = "air_raid"
    seat.tasks[8].every = function()
        return 30 + rng.below(900)
    end
    seat.tasks[8].run = function()
        air_raid.run(seat, seat.tasks[8])
    end
    -- @quirk The sort never fills squad 9, so the siege task only keeps its
    -- timetable unless a unit was already in that squad.
    local centre = map_centre(game)
    seat.tasks[9].kind = "siege"
    seat.tasks[9].every = function()
        return 30 + rng.below(150)
    end
    seat.tasks[9].siege_target = point_of(centre)
    seat.tasks[9].siege_probe = point_of(centre)
    seat.tasks[9].siege_step = point_of(centre)
    seat.tasks[9].siege_weight = 0
    seat.tasks[1].run = function()
        structures.run(seat, seat.tasks[1].squad)
    end
    seat.tasks[2].run = function()
        strike.run(seat, seat.tasks[2])
    end
    seat.tasks[3].run = function()
        rally.run(seat, seat.tasks[3])
    end
    seat.tasks[4].run = function()
        -- R43 round 33: builders left to ask are asked on the next tick
        -- (construction.TURN_PICKS).
        if construction.run(seat, seat.tasks[4].squad) then
            seat.tasks[4].next = ((seat.me.tick or 0) + 1) & 0xFFFFFFFF
        end
    end
    seat.tasks[5].run = function()
        structures.run(seat, seat.tasks[5].squad)
    end
    seat.tasks[6].run = function()
        strike.run(seat, seat.tasks[6])
    end
    seat.tasks[7].run = function()
        rally.run(seat, seat.tasks[7])
    end
    seat.tasks[9].run = function()
        siege.run(seat, seat.tasks[9])
    end
    stagger.begin(me)
    knowledge.create(seat)
    if me.handed_over then
        profile.apply_handed(seat)
    else
        profile.apply_all(seat)
    end
    knowledge.scan_metal(seat)
    hooks.seat = seat
    facts.load_units()
    hooks.replay = me.replay == true
    choice.setup(me.level, me.options, loaded_rules, hooks.replay)
    -- R38's transport task puts the units it carries down into squad 9, a
    -- strike group of its own (which the siege task never fills).
    if not hooks.replay then
        transport.install(seat, strike)
    end
    plan.setup(me.level, me.options, choice.network_level() and not hooks.replay)
    -- R43 round 30 (decision 103): the voice speaks for a playing seat only.
    if not hooks.replay then
        voice.setup(me)
    end
    recorder.on = hooks.replay or choice.recording()
    -- The routes the production rows read (rows.lua, `group_routes`).
    hooks.routes = choice.network_level() or recorder.on
    if hooks.routes then
        routes.begin()
        rows.routes_running = true
        hooks.route_slices = routes_in_start()
    end
    -- The record's catalog is laid out here, on the phase allowance: the
    -- first turn has the 250 milliseconds of any turn, which a busy
    -- computer stretches. The menus come only on the first turn.
    recorder.prepare()
end

function hooks.report()
    return report.write(hooks.seat)
end

-- The schema's starts the match publishes (`map:starts()`): index (the
-- StartPos number), x and z in world units.
local function schema_starts(game)
    local out = {}
    local map = game.map
    if map == nil or type(map.starts) ~= "function" then
        return out
    end
    local listed = map:starts()
    if type(listed) ~= "table" then
        return out
    end
    for _, spot in ipairs(listed) do
        out[#out + 1] = {index = spot.index, x = facts.number_of(spot.x), z = facts.number_of(spot.z)}
    end
    return out
end

local function nearest_of(starts, spot)
    local best, best_distance = nil, nil
    for _, start in ipairs(starts) do
        local distance = (start.x - spot.x) * (start.x - spot.x) + (start.z - spot.z) * (start.z - spot.z)
        if best_distance == nil or distance < best_distance then
            best, best_distance = start, distance
        end
    end
    return best
end

-- Whether the players' start fields may be read. A match gives them; a
-- replay seat gives them from engine ticket F23 on (game.starts is then
-- `fixed` or `random`). Before F23 a replay seat's start fields name the
-- first start for every player, and game.starts is nil.
local function start_fields_readable(game, me)
    return me.replay ~= true or game.starts ~= nil
end

-- Every player's start the match gives: player -> {index, x, z}, and how
-- many players play (a watcher is never alive).
local function player_starts(game, me)
    local known = {}
    local seats = 0
    local players = me:players()
    local readable = start_fields_readable(game, me)
    if type(players) == "table" then
        for _, row in ipairs(players) do
            if row.alive == true then
                seats = seats + 1
            end
            if readable and row.start_x ~= nil then
                known[row.player] = {
                    index = row.start,
                    x = facts.number_of(row.start_x),
                    z = facts.number_of(row.start_z),
                }
            end
        end
    end
    return known, math.max(seats, 1)
end

-- Whether every playing player's start is known, when the match can give
-- them all: a replay seat under fixed starts sees each start once that
-- player's commander is created, up to two ticks after its own.
local function starts_complete(game, me)
    if me.replay ~= true or game.starts ~= "fixed" then
        return true
    end
    local players = me:players()
    if type(players) ~= "table" then
        return true
    end
    local alive, known = 0, 0
    for _, row in ipairs(players) do
        if row.alive == true then
            alive = alive + 1
            if row.start_x ~= nil then
                known = known + 1
            end
        end
    end
    return alive > 0 and known >= alive
end

-- The seat's start in world units, with its StartPos number when known:
-- its start field when the match gives one, else where its commander is
-- (the first unit, for a seat with none), matched to the schema's nearest
-- start when the schema lists any.
local function start_of(game, me, known, schema)
    local own = known[me.player]
    if own ~= nil then
        return own
    end
    local list = me:units()
    local first = nil
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if unit.x ~= nil then
            local spot = {x = facts.number_of(unit.x), z = facts.number_of(unit.z)}
            if info ~= nil and info.is_commander then
                first = spot
                break
            end
            first = first or spot
        end
    end
    if first == nil then
        return nil
    end
    return nearest_of(schema, first) or first
end

-- The players who play, now: the seat count is the most seen in the first
-- 600 ticks (a replay seat's players come alive over the first ticks).
local function seat_count(game, me)
    local _, seats = player_starts(game, me)
    return seats
end

-- The facts are read on the first turn the seat owns a unit. A replay seat
-- owns none on tick 0, and the recording creates the players' commanders
-- on tick 1 or 2, so it waits two ticks past its own first unit, for every
-- player to be alive (the seat count) and, under fixed starts, for every
-- start to be known (four ticks at the most).
local function first_tick(seat)
    local game = seat.game
    local me = seat.me
    local list = me:units()
    if #list == 0 then
        return
    end
    local tick = me.tick or 0
    hooks.first_seen = hooks.first_seen or tick
    if me.replay == true and tick < hooks.first_seen + 2 then
        return
    end
    if not starts_complete(game, me) and tick < hooks.first_seen + 4 then
        return
    end
    -- The units the seat starts with: a replay seat's commander read as
    -- unfinished until its first full unit record before F23.
    facts.load_menus()
    rows.menus_loaded()
    local known, seats = player_starts(game, me)
    local schema = schema_starts(game)
    local start = start_of(game, me, known, schema)
    local others = {}
    for player, spot in pairs(known) do
        if player ~= me.player then
            others[#others + 1] = spot
        end
    end
    facts.load_map(me, start, others, seats, schema, known)
    opening.begin(seat, start, others)
    econ.start(me, list, tick)
    sight.setup(game, me, start)
    recorder.match(me)
    if not hooks.replay then
        plan.first(game, me, start)
    end
    hooks.ready = true
end

-- The route answer in a status line: class, reach (land, steep, hover,
-- amphibious, ships), the two harbour distances, or "waiting"/"unknown".
local function route_text()
    local answer = rows.route_answer
    if answer == nil then
        return rows.routes_running and "waiting" or "off"
    end
    if answer.known ~= 1 then
        return "unknown"
    end
    local reach = answer.reach or {}
    return string.format("%s/%d%d%d%d%d/%d,%d", tostring(answer.class), reach.land or 0, reach.steep or 0,
        reach.hover or 0, reach.amphibious or 0, answer.sea_shared or 0, answer.harbour or -1, answer.enemy_harbour or -1)
end

local function status_line(tick, why)
    local counts = brain.order_counts("match")
    print(string.format(
        "status tick %d (%s) level %s orders given %d not_own %d dead %d not_seen %d not_buildable %d over_limit %d"
            .. " by_engine %d replay %d picks network %d classic %d records %d/%d misses %d network runs %d"
            .. " shadow %d no_builder %d restarted %d complete %d agree %d/%d"
            .. " order/start same commander %d/%d plant %d/%d mobile %d/%d unstuck %d over_budget %d"
            .. " backed_off %d prepared %d rows %d shared_runs %d measure %s redraws %d routes %s route_waits %d"
            .. " squad_unreachable %d water %d %s %s income %.1f/%.0f",
        tick,
        why,
        choice.level,
        counts.given or 0,
        counts.not_own or 0,
        counts.dead or 0,
        counts.not_seen or 0,
        counts.not_buildable or 0,
        counts.over_limit or 0,
        counts.by_engine or 0,
        counts.replay or 0,
        choice.counts.network or 0,
        choice.counts.classic or 0,
        recorder.decisions,
        recorder.states,
        recorder.misses,
        net.runs,
        shadow.decisions,
        shadow.no_builder,
        shadow.restarted,
        shadow.complete,
        shadow.agree,
        shadow.agree + shadow.disagree,
        choice.order_start.commander.same,
        choice.order_start.commander.scored,
        choice.order_start.plant.same,
        choice.order_start.plant.scored,
        choice.order_start.mobile.same,
        choice.order_start.mobile.scored,
        choice.unstuck,
        net.over_budget,
        choice.backed_off,
        choice.prepared,
        net.rows_scored,
        net.shared_runs,
        choice.measure and "on" or "off",
        choice.redraws,
        route_text(),
        choice.route_waits,
        army.unreachable,
        water.steered,
        plan.status(),
        opening.status(),
        facts.number_of(hooks.seat.me.metal_produced),
        facts.number_of(hooks.seat.me.energy_produced)
    ))
end

-- Refused orders over the match: a status line is printed as soon as the
-- count grows, so no refusal goes unshown when the match ends between the
-- regular lines.
local refused_seen = 0

local function refused_now()
    local counts = brain.order_counts("match")
    return (counts.not_own or 0) + (counts.dead or 0) + (counts.not_seen or 0) + (counts.not_buildable or 0)
        + (counts.over_limit or 0) + (counts.by_engine or 0)
end

-- The builders this turn's due build tasks will ask for a pick, in the
-- order the tasks will ask them.
local function picking_now(seat, tick)
    local picking = {}
    for index = 0, 9 do
        local task = seat.tasks[index]
        if task.next <= tick then
            local found = nil
            if task.kind == "structures" then
                found = structures.picking(seat, task.squad)
            elseif task.kind == "construction" then
                found = construction.picking(seat, task.squad)
            end
            if found ~= nil then
                for _, unit in ipairs(found) do
                    picking[#picking + 1] = unit
                end
            end
        end
    end
    return picking
end

-- The ticks to the next run of one of Classic's regular tasks: its interval,
-- and once, as the seat's own beat begins (stagger.lua), the way to that beat.
local function regular_interval(seat, name, tick, interval)
    if tick < stagger.FROM or seat.moved[name] then
        return interval
    end
    seat.moved[name] = true
    return stagger.move(tick, interval)
end

local function classic_turn(seat, tick)
    if seat.builds_ready ~= 1 then
        types.refresh_builds(seat.types, seat.game)
        seat.builds_ready = 1
    end
    if seat.grids_ready ~= 1 then
        knowledge.seed_grids(seat)
    end
    seat.sort_countdown = seat.sort_countdown - 1
    if seat.sort_countdown < 1 then
        seat.sort_countdown = regular_interval(seat, "sort", tick, 30)
        brain.section("sort")
        squads.sort(seat)
    end
    if choice.packing() then
        brain.section("prepare")
        choice.prepare(seat, picking_now(seat, tick))
    end
    for index = 0, 9 do
        local task = seat.tasks[index]
        if task.kind ~= "none" and task.next <= tick then
            if task.kind ~= "idle" then
                brain.section("task" .. index)
                local interval = task.every
                local moved = seat.moved[index]
                if type(interval) == "function" then
                    interval = interval()
                else
                    interval = regular_interval(seat, index, tick, interval)
                end
                local due = (tick + interval) & 0xFFFFFFFF
                task.next = due
                task.run()
                if task.next ~= due then
                    -- The task goes on next tick: it moves to the seat's beat when it is done.
                    seat.moved[index] = moved
                end
            end
        end
    end
end

-- Slices of the route helper a turn runs until it is ready: about 20 in
-- all on a two-player map, so the answer is there by the tenth turn. A
-- slice is at most about a million instructions and 27 milliseconds (a
-- harbour search that finds none, D15's review), so two keep a turn well
-- inside its allowance.
local ROUTE_SLICES = 2

local function advance_routes()
    brain.section("routes")
    if hooks.route_slices ~= nil then
        -- Worked out in start: the rows have it on the turn the slices
        -- would have finished, so the play is the same.
        hooks.route_slices = hooks.route_slices - ROUTE_SLICES
        if hooks.route_slices <= 0 then
            rows.set_routes(routes.result)
            hooks.routes = false
        end
        return
    end
    for _ = 1, ROUTE_SLICES do
        if routes.advance() then
            rows.set_routes(routes.result)
            hooks.routes = false
            return
        end
    end
end

function hooks.onTick(tick)
    local seat = hooks.seat
    local me = seat.me
    if not hooks.ready then
        first_tick(seat)
    end
    if hooks.routes then
        advance_routes()
    end
    if hooks.ready then
        if tick < 600 then
            -- A replay seat's players come alive as their commanders are
            -- created, over the first ticks: the seat count is the most seen.
            local alive = seat_count(seat.game, me)
            if alive > facts.map.seats then
                facts.map.seats = alive
            end
        end
        if stagger.of(tick) % 30 == 7 then
            sight.look(tick, me)
            sight.prune(me, tick)
        end
    end
    if not hooks.replay then
        if hooks.ready then
            brain.section("plan")
            plan.tick(me, tick)
        end
        classic_turn(seat, tick)
        if hooks.ready then
            brain.section("transport")
            transport.run(me, tick)
            brain.section("voice")
            voice.tick(me, tick)
        end
        if stagger.of(tick) % 30 == 13 then
            local refused = refused_now()
            if refused > refused_seen then
                refused_seen = refused
                status_line(tick, "refused")
            end
        end
    end
    if recorder.on and hooks.ready and tick % 300 == 0 then
        recorder.state(me, tick)
    end
    net.end_turn()
    if tick % 6000 == 0 and tick > 0 then
        status_line(tick, "every 6000")
    end
end

function hooks.onUnitCreated(unit, builder)
    if not hooks.ready then
        return
    end
    local me = hooks.seat.me
    if hooks.replay then
        shadow.created(me, unit)
        return
    end
    if builder ~= nil and unit.type_index ~= nil then
        choice.started(hooks.seat, unit, builder)
        econ.started_build(me, unit.type_index, unit, builder)
        transport.created(unit)
        -- R43 round 31 (early raid): a raider a plant starts for the early ground raid (raid.lua).
        raid.created(unit, builder)
    end
end

function hooks.onUnitFinished(unit, builder)
    if unit.type_index ~= nil then
        econ.finished_build(hooks.seat.me, unit)
        finish.finished(unit)
        voice.finished(unit)
        -- R43 round 31 (early raid): a raider joins the early ground raid (raid.lua).
        raid.finished(unit)
    end
    if hooks.replay then
        shadow.finished(unit, builder)
    end
end

function hooks.onUnitLoaded(unit, carrier)
    if not hooks.replay then
        transport.loaded(unit, carrier)
    end
end

function hooks.onUnitUnloaded(unit, carrier)
    if not hooks.replay then
        transport.unloaded(unit, carrier)
    end
end

function hooks.onUnitDestroyed(unit, killer)
    if finish.on() then
        local ok, problem = pcall(finish.destroyed, unit, hooks.seat.me.tick or 0)
        if not ok then
            finish.fault(problem)
        end
    end
    voice.destroyed(hooks.seat.me, unit)
    -- R43 round 31 (early raid): the raid's losses and kills (raid.lua; the killer is given when the seat sees it),
    -- before the seat forgets the unit.
    raid.destroyed(unit, killer)
    sight.forget(unit)
    transport.destroyed(unit)
    if hooks.ready then
        econ.destroyed(hooks.seat.me, unit)
    end
end

function hooks.onPlayerDefeated(player)
    voice.defeated(hooks.seat.me, player)
end

function hooks.onChat(from, text, to)
    voice.heard(hooks.seat.me, from, text, to)
end

return hooks
