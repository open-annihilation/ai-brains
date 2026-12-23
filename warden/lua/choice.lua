-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Where Classic picks a type for a builder, the level picks instead:
--
--   learned         the production network scores the builder's players'
--                   menu and an option is drawn from its softmax
--                   (temperature 1, the players' own mix), from the first
--                   build; a package without the network is refused when the
--                   seat starts (required.lua), never played as Classic;
--   learned-medium  the same, with Classic at medium;
--   learned-easy    the same, temperature 2, with Classic at easy;
--   learned-best    the network's best option every time, for comparison:
--                   it builds far less like the players and plays far worse
--                   (README, "Best option against a draw");
--   classic         Classic's own choice: the one level that plays Classic's
--                   rules, named for comparison;
--   record          every decision recorded. On a match seat, the network's
--                   draw at EXPLORE_TEMPERATURE, wider than `learned`'s,
--                   recorded with how the other networks and the rules moved
--                   it (`steer`), for learning from its own games (R05). A
--                   replay seat records its recorded player.
--
-- At a network level the draw's scores are steered by the other networks
-- before the draw (plan.steer): the strategy plan's spending split, the
-- value network's tilt and what counters the enemy's force; then by the
-- rules (water.lua, reach.lua, opening.lua, defend.lua).
--
-- No book is read at play time (decision 8b). A pick is pending until the
-- caller says whether the build was placed and ordered. A network pick
-- that found no site is not offered to that builder again for
-- UNPLACED_TICKS, twice the longest back-off, so a builder never comes
-- back from waiting to the building that sent it there. The caller then
-- asks `redraw`: a new draw from the same turn's scores with the options
-- that found no site left out, up to REDRAWS times a turn, with no network
-- run. A builder whose turn ends with no site for any of them backs off:
-- after its n-th such turn in a row it asks again only
-- BACKOFF_TICKS * 2^(n-1) ticks later (BACKOFF_LIMIT at most), and until
-- then picks nothing and stands idle. A builder whose every option found no
-- site lately backs off too.
--
-- Each turn, before Classic's tasks run, brain.lua tells `prepare` which
-- builders the due tasks will ask: their menus are scored together, as
-- many as fit in a network run side by side (net.lua), so a turn's runs
-- serve several builders each. A builder's prepared scores are its own
-- rows' scores, exactly as a run of its own would give them: nothing a row
-- reads changes within a turn. A builder the turn's runs cannot hold picks
-- nothing this turn and is scored first the next. At a level that plays,
-- Classic never chooses: a builder with no players' menu picks nothing.
--
-- At level `record` an ordered build's decision, with the rows of the
-- moment it was ordered, is held until the build starts (onUnitCreated
-- with that builder and type) and written then, with the rows of the start
-- beside them, so the record holds the builds that were made, at both
-- moments (`reviews/I01-review-2-full.md`, "Order time against start
-- time"). A later order for the same builder replaces a held one, and an
-- order that never starts is not written. A `record` seat that draws from
-- the network (choice.explore) writes the same way, with the order's rows
-- only, and beside them each option's `steer`:
-- the steered score the draw was made from less the network's own score,
-- so a trainer can put the same offsets on its scores (README, "Learning
-- from its own games").
--
-- With the brain option `measure` (off unless set: it is for measurement
-- only), a network level scores the start's rows too, while the turn's
-- network budget lasts, and the status lines count how often its best
-- option is the same at the order and at the start, by builder kind. In
-- play the check is off: it would spend the runs the builders' picks need.

local build = require("build")
local facts = require("facts")
local net = require("net")
local plan = require("plan")
local recorder = require("recorder")
local required = require("required")
local rows = require("rows")
local water = require("water")
local naval = require("naval")
local quality = require("quality")
local maker = require("maker")
local nuke = require("nuke")
local army = require("army")
local defend = require("defend")
local opening = require("opening")
local reach = require("reach")
local placement = require("placement")
local transport = require("transport")

local choice = {}

choice.level = "learned"
choice.measure = false
choice.counts = {network = 0, classic = 0}
-- Network levels: the softmax temperature (0 takes the best option).
-- R43 round 20: medium draws a little more loosely than hard (levels.lua).
local TEMPERATURES = {learned = 1, ["learned-medium"] = 1.3, ["learned-easy"] = 2, ["learned-best"] = 0}
-- A `record` match seat draws from the network wider than `learned`, so its
-- own games try more lines (choice.explore).
choice.EXPLORE_TEMPERATURE = 1.5
choice.explore = false
-- A steer offset below this is an option the rules left out.
choice.STEER_FLOOR = -30
choice.BACKOFF_TICKS = 90
choice.BACKOFF_LIMIT = 1800
-- Longer than any back-off: an option that found no site stays left out
-- until well after the builder asks again.
choice.UNPLACED_TICKS = 2 * choice.BACKOFF_LIMIT
choice.REDRAWS = 2
-- Picks a backed-off builder did not ask for, the builders scored in the
-- turns' shared runs, and the draws made again after a pick found no site.
choice.backed_off = 0
-- Picks a builder did not make while the routes were not yet known.
choice.route_waits = 0
-- Picks a builder with no players' menu did not make (it picks nothing).
choice.no_menu = 0
local no_menu_noted = {}
choice.prepared = 0
choice.redraws = 0

local pending = nil
-- The last network pick's decision and scores, for `redraw` in the same
-- turn: {builder, tick, decision, scores, best, redraws}.
local last = nil
-- Ordered decisions waiting for their build to start, by builder unit id.
local held = {}
-- Network picks a builder found no site for: builder id -> type -> tick.
local unplaced = {}
-- Order against start: by builder kind, how many started builds the
-- network scored at both moments, and how many kept the same best option.
choice.order_start = {
    commander = {same = 0, scored = 0},
    plant = {same = 0, scored = 0},
    mobile = {same = 0, scored = 0},
}
choice.first_generator = nil
-- Builder id -> {misses = turns in a row whose network picks found no site,
-- until = the tick it asks again}.
local backoff = {}
-- The scores `prepare` made this tick: builder id -> {decision, scores}.
local prepared = {}
local prepared_tick = -1
-- Builders the last turn could not score, by id: scored first next turn.
local waiting = {}

function choice.setup(level, options, rules, replay)
    choice.level = level
    choice.explore = level == "record" and replay ~= true
    choice.measure = type(options) == "table" and options.measure == true
    -- The opening rules and I12's water rule are the options `opening` and
    -- `afford_minutes` (opening.lua). I12's route wait and the army's reach
    -- check are fixes, always on (rows.ROUTE_WAIT_TICKS, army.reach_check).
    local given = type(options) == "table" and options or {}
    opening.setup(given, choice.network_level(), rules)
    -- R30's rules for what can reach the enemy, the option `reach`
    -- (reach.lua).
    reach.setup(given, choice.network_level())
    -- R38's draw rule (no transport or other mover nothing uses) and, with
    -- `reach` at `carry`, the transport task (transport.lua).
    transport.setup(choice.network_level())
    army.reach_check = true
end

function choice.network_level()
    return TEMPERATURES[choice.level] ~= nil or choice.explore
end

-- Whether the level writes every decision to the record.
function choice.recording()
    return choice.level == "record"
end

-- Per option, the steered score less the network's own, held within
-- STEER_FLOOR and -STEER_FLOOR (an option left out reads STEER_FLOOR).
local function steer_offsets(raw, steered)
    local out = {}
    local ceiling = -choice.STEER_FLOOR
    for at = 1, #raw do
        local offset = steered[at] - raw[at]
        if offset ~= offset or offset < choice.STEER_FLOOR then
            offset = choice.STEER_FLOOR
        elseif offset > ceiling then
            offset = ceiling
        end
        out[at] = offset
    end
    return out
end

local function kind_of(builder)
    local info = facts.info[builder.type_index or 0]
    if info == nil then
        return nil
    end
    if info.is_commander then
        return "commander"
    end
    if info.is_builder and not info.mobile then
        return "plant"
    end
    if info.is_builder then
        return "mobile"
    end
    return nil
end

-- The network's row for this builder, from 0, passing over options it
-- found no site for lately; nil when it found none for every option.
local function network_row(given, builder, tick, options)
    local scores = given
    local skipped = unplaced[builder.id]
    if skipped ~= nil then
        scores = {}
        for at = 1, #given do
            scores[at] = given[at]
        end
        for type_index, since in pairs(skipped) do
            if tick - since >= choice.UNPLACED_TICKS then
                skipped[type_index] = nil
            end
        end
        local kept = false
        for at = 1, #scores do
            if skipped[options[at]] ~= nil then
                scores[at] = -math.huge
            elseif scores[at] > -math.huge then
                -- An option an opening rule left out (opening.lua) is no
                -- option to draw either.
                kept = true
            end
        end
        if not kept then
            return nil
        end
    end
    -- Every option left out (placement.lua's slots for the army): the builder waits.
    local open = false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            open = true
            break
        end
    end
    if not open then
        return nil
    end
    local temperature = choice.explore and choice.EXPLORE_TEMPERATURE or TEMPERATURES[choice.level] or 0
    if temperature <= 0 then
        return net.best(scores)
    end
    return net.sample(scores, temperature)
end

-- The options this builder is not offered now: picks that found no site
-- lately (network_row leaves them out of the draw).
local function left_out(builder, tick)
    local skipped = unplaced[builder.id]
    if skipped == nil then
        return nil
    end
    local out = nil
    for type_index, since in pairs(skipped) do
        if tick - since < choice.UNPLACED_TICKS then
            out = out or {}
            out[type_index] = since
        end
    end
    return out
end

-- The options that found no site for `builder` within UNPLACED_TICKS (type index -> tick), or nil.
function choice.unplaced_of(builder, tick)
    return left_out(builder, tick)
end

local function backed_off(builder, tick)
    local held_off = backoff[builder.id]
    return held_off ~= nil and tick < held_off.until_tick
end

local function back_off(builder, tick)
    local held_off = backoff[builder.id] or {misses = 0, until_tick = 0}
    held_off.misses = held_off.misses + 1
    local wait = choice.BACKOFF_TICKS * (1 << math.min(held_off.misses - 1, 16))
    held_off.until_tick = tick + math.min(wait, choice.BACKOFF_LIMIT)
    backoff[builder.id] = held_off
end

-- Whether the turn should tell `prepare` who picks: a network level with
-- a network loaded.
function choice.packing()
    return choice.network_level() and net.available()
end

-- The builders that will pick this turn: their menus are scored now,
-- packed into as few runs as the turn's budget allows, those that waited
-- last turn first and the rest in the order they will ask. A builder backed
-- off asks nothing; one the runs cannot hold waits for the next turn; one
-- not named, or with a menu longer than a run, is scored at its pick while
-- the budget lasts.
function choice.prepare(seat, builders)
    if not choice.packing() then
        return
    end
    local tick = seat.me.tick or 0
    -- The reach table's gap searches, a route a turn (reach.lua).
    reach.tick(seat.me)
    if not rows.routes_settled(tick) then
        return
    end
    if prepared_tick ~= tick then
        prepared = {}
        prepared_tick = tick
    end
    local ordered = {}
    for pass = 1, 2 do
        for _, builder in ipairs(builders) do
            if (waiting[builder.id] == true) == (pass == 1) then
                ordered[#ordered + 1] = builder
            end
        end
    end
    local wanted, counts, named = {}, {}, {}
    for _, builder in ipairs(ordered) do
        local id = builder.id
        if id ~= nil and not named[id] and prepared[id] == nil and not backed_off(builder, tick) then
            named[id] = true
            local count = rows.menu_count(builder)
            if count > 0 then
                wanted[#wanted + 1] = builder
                counts[#counts + 1] = count
            else
                -- No players' menu: the network can never score it.
                waiting[id] = nil
            end
        end
    end
    if #wanted == 0 then
        return
    end
    local runs, used = net.plan(counts)
    for at, builder in ipairs(wanted) do
        -- A menu longer than one run never fits a plan: it takes the single
        -- path at its pick instead of waiting.
        waiting[builder.id] = (runs[at] == nil and counts[at] <= net.SLOTS) or nil
    end
    local packs = {}
    for run = 1, used do
        packs[run] = {}
    end
    for at, builder in ipairs(wanted) do
        local run = runs[at]
        if run ~= nil then
            local decision = rows.decide(seat.me, builder, nil)
            if decision ~= nil then
                local pack = packs[run]
                pack[#pack + 1] = decision
            end
        end
    end
    local scored = net.score_packs(packs)
    for _, pack in ipairs(packs) do
        for _, decision in ipairs(pack) do
            local scores = scored[decision]
            if scores ~= nil then
                prepared[decision.builder.id] = {decision = decision, scores = scores}
                choice.prepared = choice.prepared + 1
            end
        end
    end
end

-- The type the builder should start, or 0.
function choice.pick(seat, builder)
    pending = nil
    last = nil
    local level = choice.level
    local tick = seat.me.tick or 0
    local decision = nil
    local scores = nil
    local pick, source, best = 0, nil, nil
    local plays = choice.network_level()
    if plays and not net.available() then
        -- A level that plays draws from the production network or raises:
        -- never Classic's choice (decision 83, required.lua).
        required.fail("network", net.ID, level)
    end
    -- A builder with no players' menu has nothing the network can score. At
    -- a level that plays it picks nothing, and it never waits (nothing could
    -- ever score it): Classic does not pick for it either.
    local network = plays and rows.menu_count(builder) > 0
    if plays and not network then
        choice.no_menu = choice.no_menu + 1
        if not no_menu_noted[builder.type_index or 0] then
            -- A mod's data error, said once: the builder builds nothing.
            no_menu_noted[builder.type_index or 0] = true
            print(string.format("choice: builder type %d has no players' menu: it builds nothing", builder.type_index or 0))
        end
        return 0
    end
    if network and reach.holding(builder, tick) then
        -- On its way to a far shore for a shipyard (reach.lua).
        return 0
    end
    if network then
        if not rows.routes_settled(tick) then
            -- The first turns, until the routes to the nearest enemy start
            -- are known (brain.lua): the builder waits a turn.
            choice.route_waits = choice.route_waits + 1
            return 0
        end
        if backed_off(builder, tick) then
            choice.backed_off = choice.backed_off + 1
            return 0
        end
        local ready = prepared_tick == tick and prepared[builder.id] or nil
        if ready ~= nil then
            prepared[builder.id] = nil
            decision, scores = ready.decision, ready.scores
        elseif net.budget_left() > 0 and not waiting[builder.id] then
            decision = rows.decide(seat.me, builder, nil)
            if decision ~= nil then
                scores = net.scores(decision)
            end
        else
            -- Past the turn's network budget (net.lua): the builder waits
            -- for the next turn, where it is scored first.
            waiting[builder.id] = true
            net.over_budget = net.over_budget + 1
            return 0
        end
        if decision ~= nil and scores == nil then
            error("choice: the production network gave no scores (its output 'scores' is missing)", 0)
        end
    end
    local steer = nil
    if network and decision ~= nil and scores ~= nil then
        best = decision.options[net.best(scores) + 1]
        local raw = choice.explore and scores or nil
        -- The other networks steer the draw (plan.lua): the strategy's
        -- split, the value's tilt and what counters the enemy's force.
        scores = plan.steer(decision, scores)
        -- The water rule: on a map where land units cannot reach the enemy,
        -- or the enemy is on the water, boats and hovercraft (water.lua).
        scores = water.steer(decision, scores, seat.me)
        -- R43 round 7: ships as dear as strong players' fleets at this minute (naval.lua).
        scores = naval.steer(decision, scores, seat.me)
        -- R43 round 8: units as dear and as long-ranged as strong players' at this minute (quality.lua).
        scores = quality.steer(decision, scores, seat.me)
        -- R43 round 9: a metal maker only with spare energy, and not where an extractor does better (maker.lua).
        scores = maker.steer(decision, scores, seat.me)
        -- R43 round 18: launchers and anti-nukes late in the game (nuke.lua).
        scores = nuke.steer(decision, scores, seat.me)
        -- R30's reach table and the share of ground, air and sea strong
        -- players keep, when the option `reach` turns them on (reach.lua).
        scores = reach.steer(decision, scores, seat.me, left_out(builder, tick))
        -- R43 round 27: aircraft while a commander or a high-yield building is there to strike (reach.lua).
        scores = reach.raid_steer(decision, scores, seat.me)
        -- R43 round 31 (early raid): fast, cheap armed ground units for the early ground raid (raid.lua).
        scores = require("raid").steer(decision, scores, seat.me)
        -- R38's draw rule: no transport without a job for it, and no other
        -- unarmed mover nothing uses (transport.lua).
        scores = transport.steer(decision, scores, seat.me)
        -- The opening rules and the afford rule, when the options turn
        -- them on (opening.lua).
        scores = opening.steer(decision, scores, seat.me)
        -- R12's prepare rule: defences lifted while the approach wants
        -- them, when the option `defence` turns it on (defend.lua).
        scores = defend.steer(decision, scores, seat.me)
        -- R21's rules: the defences' share, walls and the unit limit, when
        -- the option `defence` turns them on (placement.lua).
        scores = placement.steer(decision, scores, seat.me)
        if reach.nothing_left(scores) then
            -- The rules left every option out (reach.lua holds back units that
            -- cannot reach): the builder waits, as with no site anywhere.
            back_off(builder, tick)
            choice.backed_off = choice.backed_off + 1
            return 0
        end
        if raw ~= nil then
            steer = steer_offsets(raw, scores)
        end
        local row = network_row(scores, builder, tick, decision.options)
        if row == nil then
            -- Every option found no site lately: the builder waits.
            back_off(builder, tick)
            choice.backed_off = choice.backed_off + 1
            return 0
        end
        pick = decision.options[row + 1]
        source = "network"
        last = {builder = builder, tick = tick, decision = decision, scores = scores, best = best, redraws = 0, steer = steer}
    end
    if pick == 0 and not plays then
        -- The level `classic`, named for comparison: Classic's own choice.
        pick = build.pick(seat, builder)
        source = "classic"
    end
    if pick ~= 0 then
        pending = {builder = builder, pick = pick, source = source, decision = decision, best = best, steer = steer}
    end
    return pick
end

-- After a network pick found no site (`ordered` with placed false): a new
-- draw from the same turn's scores, the options that found no site left
-- out, while REDRAWS last; no network run. 0 when there is none, and then
-- the builder backs off. A Classic pick is never drawn again.
function choice.redraw(seat, builder)
    local tick = seat.me.tick or 0
    local was = last
    if was == nil or was.builder ~= builder or was.tick ~= tick then
        return 0
    end
    local row = nil
    if was.redraws < choice.REDRAWS then
        was.redraws = was.redraws + 1
        row = network_row(was.scores, builder, tick, was.decision.options)
    end
    if row == nil then
        last = nil
        back_off(builder, tick)
        return 0
    end
    local pick = was.decision.options[row + 1]
    choice.redraws = choice.redraws + 1
    pending = {builder = builder, pick = pick, source = "network", decision = was.decision, best = was.best, steer = was.steer}
    return pick
end

-- The caller's answer for the last pick: `placed` is false when no site
-- was found (nothing was ordered), `accepted` whether the order was taken.
function choice.ordered(seat, builder, pick, placed, accepted)
    local was = pending
    pending = nil
    if was == nil or was.builder ~= builder or was.pick ~= pick then
        return
    end
    if not placed and was.source == "network" then
        -- Left out of this builder's draws for UNPLACED_TICKS; the caller
        -- asks `redraw` next, which backs the builder off when it gives up.
        local skipped = unplaced[builder.id] or {}
        skipped[pick] = seat.me.tick or 0
        unplaced[builder.id] = skipped
        -- A shipyard with no shore explored: the builder goes to the shore
        -- (reach.lua, option `reach` at `use`).
        reach.no_site(seat, builder, pick)
    elseif placed and was.source == "network" then
        backoff[builder.id] = nil
    end
    if not placed or not accepted then
        return
    end
    choice.counts[was.source] = (choice.counts[was.source] or 0) + 1
    -- The same network pick ordered again and again by one builder without
    -- its build starting (the order is dropped as soon as it is given): after
    -- REORDERS of them it is passed over, as a pick with no site is.
    local before = held[builder.id]
    if was.source == "network" and before ~= nil and before.source == "network" and before.pick == pick then
        was.reorders = (before.reorders or 0) + 1
        if was.reorders >= choice.REORDERS then
            held[builder.id] = nil
            local skipped = unplaced[builder.id] or {}
            skipped[pick] = seat.me.tick or 0
            unplaced[builder.id] = skipped
            choice.unstuck = choice.unstuck + 1
            return
        end
    end
    if (choice.recording() and was.decision ~= nil) or was.best ~= nil then
        -- Held for the record, the stuck-pick watchdog and, when measuring,
        -- the order/start check.
        was.ordered_at = seat.me.tick or 0
        held[builder.id] = was
    end
end

-- A builder stuck on a network pick: ordered STUCK_TICKS ago, the build not
-- started, and the builder standing within STUCK_DISTANCE world units of
-- one place for STILL_TICKS (a site at the map's edge or out of its
-- reach, where the order never finishes). The pick is given up and passed
-- over for that builder, and the caller stops the builder. Network levels
-- only: Classic's own picks keep Classic's behaviour.
choice.REORDERS = 3
choice.STUCK_TICKS = 1800
choice.STILL_TICKS = 450
local STUCK_DISTANCE = 16
choice.unstuck = 0

function choice.stuck(seat, builder)
    if not choice.network_level() then
        return false
    end
    local was = held[builder.id]
    if was == nil or was.ordered_at == nil or was.source ~= "network" then
        return false
    end
    local tick = seat.me.tick or 0
    if tick - was.ordered_at < choice.STUCK_TICKS then
        return false
    end
    local x, z = facts.number_of(builder.x), facts.number_of(builder.z)
    if was.still_x == nil or math.abs(x - was.still_x) > STUCK_DISTANCE or math.abs(z - was.still_z) > STUCK_DISTANCE then
        was.still_x, was.still_z, was.still_since = x, z, tick
        return false
    end
    if tick - was.still_since < choice.STILL_TICKS then
        return false
    end
    held[builder.id] = nil
    local skipped = unplaced[builder.id] or {}
    skipped[was.pick] = tick
    unplaced[builder.id] = skipped
    choice.unstuck = choice.unstuck + 1
    return true
end

-- The first generator a seat started: its kind, for the wind question.
local function note_generator(seat, unit, source)
    if choice.first_generator ~= nil then
        return
    end
    local info = facts.info[unit.type_index or 0]
    if info == nil or not info.generator then
        return
    end
    local values = info.values
    local kind = "other"
    if values.wind_generator > 0 then
        kind = "wind"
    elseif values.tidal_generator > 0 then
        kind = "tidal"
    elseif values.energy_use < 0 then
        kind = "solar"
    end
    local map = facts.map or {}
    choice.first_generator = kind
    print(string.format(
        "first generator: %s type %d tick %d source %s mean wind %.0f wind %.0f-%.0f tide %.0f",
        kind,
        unit.type_index or 0,
        seat.me.tick or 0,
        source or "none",
        map.wind_mean or 0,
        map.wind_min or 0,
        map.wind_max or 0,
        map.tidal or 0
    ))
end

-- A build of the seat's started: the decision that ordered it is written
-- (level record), and the network's best option is checked again on the
-- start's rows (network levels, with the option `measure`).
function choice.started(seat, unit, builder)
    if builder == nil then
        return
    end
    opening.note_started(unit, builder)
    local was = held[builder.id]
    if was ~= nil and was.pick == unit.type_index then
        held[builder.id] = nil
    else
        was = nil
    end
    note_generator(seat, unit, was ~= nil and was.source or nil)
    if was == nil then
        return
    end
    if choice.recording() and was.decision ~= nil then
        if was.steer ~= nil then
            recorder.decision(was.decision, was.pick, was.source, unit, false, nil, was.steer)
        else
            local at_start = rows.decide(seat.me, builder, was.pick)
            recorder.decision(was.decision, was.pick, was.source, unit, false, at_start)
        end
    end
    if choice.measure and was.best ~= nil and net.budget_left() > 0 then
        local kind = kind_of(builder)
        local at_start = rows.decide(seat.me, builder, nil)
        local scores = net.scores(at_start)
        if kind ~= nil and scores ~= nil then
            local tally = choice.order_start[kind]
            tally.scored = tally.scored + 1
            if at_start.options[net.best(scores) + 1] == was.best then
                tally.same = tally.same + 1
            end
        end
    end
end

return choice
