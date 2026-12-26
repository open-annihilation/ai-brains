-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Transports: use them or never build them (R38, from the maintainer's
-- watch of a Bear, an unarmed hover transport, built at the unit limit).
--
-- The draw rule (always, at a network level). A type that carries units
-- (its record says it can load and has a transport capacity: facts.lua,
-- `info.carry`) is never drawn unless the transport task has a job for it:
-- the option `reach` at `carry`, the learned table (lua/transporttable.lua),
-- stranded units (the seat's armed ground units that cannot reach any
-- enemy start by their own movement) and a place to put them down. The
-- same goes for every other unarmed unit that moves, builds nothing and is
-- no commander and senses (a radar or sonar vehicle), beyond a scout (cheap,
-- fast or far-sighted among the units the players can build, R16's rule;
-- scouts are R20's): nothing in the brain uses it. It reads a type's
-- numbers, never its name.
--
-- The task (`reach` at `carry`, with the table). Strong players' use of
-- transports is learned from the archive (train/skills/transport): which
-- maps ask for it, how many carriers, how many units a trip, how early.
-- The task then
--
--   * counts the stranded units near home (reach.lua's `g0`);
--   * looks for a drop place on the line from the enemy start toward the
--     seat's start: a point where the cargo's movement class can stand and
--     has a route to the enemy start, a ground carrier has a route from
--     home, and nothing the seat remembers reaches, with a margin (one
--     route a turn, asked again as the enemy is seen);
--   * lets a carrier the job wants be drawn (the draw rule above);
--   * sends each idle carrier to load the dearest stranded units that fit
--     (an aircraft carries one; a hovercraft or a ship as many as its
--     capacity and the learned load allow), flies them to the drop place,
--     unloads, and returns for the next;
--   * puts the units down into a strike group of their own (squad 9,
--     front.lua) that fights from there.
--
-- Nothing is put down into anti-air: the drop place is chosen outside
-- what the seat remembers and checked again every beat of the flight; a
-- carrier whose place stops being safe, or that is hurt, takes its load
-- home and puts it down there.
--
-- Napping. The engine lets a carrier load any unit it can see, an enemy's
-- as well (a player's Atlas lifts an enemy commander in the original game),
-- and a carrier that dies takes its cargo with it, a self-destruct too. When
-- an enemy commander is in sight with little anti-air remembered about it,
-- an idle carrier of the seat that can carry it goes to it, loads it, and
-- destroys itself with it aboard. Attempts, pick-ups and kills are counted.
-- Against it: the enemy's air carriers the seat has seen raise the draw of
-- what shoots at aircraft while the seat's commander has none by it, and
-- the commander rule asks `transport.shelter` for the nearest cover.
--
-- No name of a unit, a mod or a map is read, and no full awareness: every
-- enemy here is one the seat has seen.

local econ = require("econ")
local stagger = require("stagger")
local enemy = require("enemy")
local facts = require("facts")
local front = require("front")
local reach = require("reach")
local required = require("required")
local rows = require("rows")
local sight = require("sight")
local squads = require("squads")

local transport = {}

-- The task runs on this phase of every BEAT ticks; the job is looked at
-- every JOB_EVERY ticks.
transport.BEAT = 30
transport.PHASE = 11
transport.JOB_EVERY = 90
-- Stranded units stand within this many world units of the seat's start.
transport.HOME_RADIUS = 1500
-- A carrier waits this long for its cargo (a ground carrier's loads take
-- longer), then goes with what it holds.
transport.LOAD_TICKS = 1200
transport.AIR_LOAD_TICKS = 600
-- A flight is given up after this long; a carrier called home is given this
-- long to be there.
transport.FLY_TICKS = 5400
transport.RETURN_TICKS = 2400
-- The unload order is given again this many times when it ends with cargo
-- still aboard or the carrier hovers over its place and cannot put the cargo
-- down (the ground is not clear): each time a little beside the place, by
-- OFFSET world units. A carrier within NEAR of its place for NEAR_TICKS with
-- cargo aboard is such a carrier.
transport.UNLOAD_TRIES = 6
transport.OFFSET = 128
transport.NEAR = 200
transport.NEAR_TICKS = 600
-- A drop place is looked for again after this long, or when it turns out
-- unsafe.
transport.DROP_KEEP = 1800
-- The distances from the enemy start a drop place is tried at, the farthest
-- first (the first that has a route to the enemy start is the edge of the
-- enemy's side of the gap: the shortest flight, the farthest from what is
-- not yet seen), the sides of the line it is tried on, and how far past a
-- remembered weapon's reach it must lie.
transport.DISTANCES = {1900, 1500, 1100, 900, 700, 500}
transport.SIDES = {0, 500, -500}
transport.MARGIN = 480
-- An enemy seen within this many ticks counts for the danger.
transport.FRESH = 5400
-- Routes asked in one beat, at most.
transport.ROUTES_PER_BEAT = 1
-- The squad the dropped units go to: a strike group of its own.
transport.BEACH = 9
-- A carrier that loaded nothing rests this many ticks, doubling with each
-- failure in a row, up to the most.
transport.FAIL_REST = 120
transport.FAIL_REST_MAX = 1800
-- A carrier hurt below this share of its health goes home with its load.
transport.HURT = 0.4
-- The least stranded metal that is a job when the table gives none.
transport.JOB_METAL = 400
-- Napping: the enemy commander in sight, the anti-air (and every armed
-- unit that is no commander) remembered within the weapons' reach and
-- NAP_DANGER of it at most NAP_AA_METAL, and the carrier within NAP_RANGE of
-- it. A pick-up not done after NAP_TICKS is given up. A carrier loses
-- NAP_COOLDOWN ticks to the attempt it gave up.
transport.NAP_DANGER = 300
transport.NAP_AA_METAL = 600
transport.NAP_RANGE = 6000
transport.NAP_TICKS = 1500
transport.NAP_COOLDOWN = 1800
-- The enemy's air carriers seen within this many ticks call for anti-air
-- near the commander: its own anti-air within COVER world units must come
-- to COVER_METAL, and the draw of what shoots at aircraft rises by
-- COVER_BONUS until it does. The commander looks for cover within
-- COVER_SEEK.
transport.SEEN = 5400
transport.COVER = 700
transport.COVER_METAL = 500
transport.COVER_BONUS = math.log(4)
transport.COVER_SEEK = 2500

-- ---------------------------------------------------------------- setup

transport.active = false
transport.rank_on = false
transport.disabled = false
transport.ferries = {}
transport.cargo_of = {}
transport.claimed = {}
transport.beach = {}
transport.jobs = nil
transport.drop = nil
transport.napped = nil
transport.cover = nil
transport.seen_carriers = nil
transport.me = nil
transport.said = false
transport.nap_said = false

local learned = nil
local routes_asked = {tick = -1, used = 0}
local route_cache = {}
local scout_marks = nil
local idle_cache = {}
local looked = -1e9

local function fresh_counts()
    return {
        built = 0,
        trips = 0,
        loaded = 0,
        dropped = 0,
        lost = 0,
        aborted = 0,
        routes = 0,
        left_out = 0,
        looks = 0,
        naps = 0,
        pickups = 0,
        kills = 0,
        covers = 0,
    }
end

transport.counts = fresh_counts()

-- The learned table (lua/transporttable.lua, written by use.py pack): read
-- when `reach` is `carry`, and a package without it raises (required.lua,
-- decision 83) instead of playing the draw rule alone.
local function load_table()
    local ok, found = pcall(require, "transporttable")
    if not ok or type(found) ~= "table" then
        learned = nil
        required.fail("table", "transporttable")
    end
    if type(found.use) ~= "table" then
        learned = nil
        error("learned: lua/transporttable.lua is not the table use.py writes (its `use` model is missing); the package "
            .. "cannot play reach carry", 0)
    end
    learned = found
end

-- Reads the option (choice.setup). The draw rule runs at every network
-- level; the task only when `reach` is `carry` and the package carries the
-- table.
function transport.setup(network)
    transport.active = network == true
    transport.rank_on = transport.active and reach.carry_on()
    transport.disabled = false
    transport.ferries = {}
    transport.cargo_of = {}
    transport.claimed = {}
    transport.beach = {}
    transport.jobs = nil
    transport.drop = nil
    transport.napped = nil
    transport.cover = nil
    transport.seen_carriers = nil
    transport.said = false
    transport.nap_said = false
    routes_asked = {tick = -1, used = 0}
    route_cache = {}
    scout_marks = nil
    idle_cache = {}
    looked = -1e9
    transport.counts = fresh_counts()
    learned = nil
    if transport.rank_on then
        load_table()
    end
end

-- The learned table, or nil.
function transport.table()
    return learned
end

-- Test hook: a table in the form transporttable.lua has.
function transport.set_table(value)
    learned = value
end

-- Whether the task runs: the option, the table, and no fault.
function transport.on()
    return transport.rank_on and learned ~= nil and not transport.disabled
end

-- A fault in the task turns it off for the rest of the match; the draw
-- rule stays, and with it no carrier is drawn.
function transport.fault(problem)
    transport.disabled = true
    print("transport: turned off: " .. tostring(problem))
end

-- ---------------------------------------------------------------- numbers

-- One line in the seat's log for each step of a trip or an attempt (a few
-- dozen a match at the most): what the measurement reads.
local function say(tick, text)
    print(string.format("transport: tick %d %s", tick or 0, text))
end

local function distance(ax, az, bx, bz)
    return math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))
end

local function world_of(unit)
    if unit == nil then
        return nil
    end
    local position = unit.position
    if type(position) ~= "table" then
        return nil
    end
    return squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536
end

local function raw_point(x, z)
    return {x = fixed.raw(math.floor(x * 65536)), y = fixed.raw(0), z = fixed.raw(math.floor(z * 65536))}
end

local function fighting(info)
    return info ~= nil and info.mobile and info.dps > 0 and not info.is_builder and not info.is_commander
end

-- What a type carries (capacity, the footprint it takes in, whether it
-- flies or hovers), or nil for a type that carries nothing.
function transport.carrier(type_index)
    local info = facts.info[type_index]
    return info ~= nil and info.carry or nil
end

local function quantile(values, q)
    table.sort(values)
    if #values == 0 then
        return 0
    end
    return values[math.min(#values, math.floor(q * #values) + 1)]
end

-- R16's marks of a scout: among the types the players can build that move,
-- are no commander and cost something, the lower quartile of the metal
-- and the upper quartile of the speed and of the sight.
local function marks()
    -- Looked for again until the players' menus are read (the first turn).
    if scout_marks ~= nil and (scout_marks.known or not facts.menus_ready) then
        return scout_marks
    end
    local metals, speeds, sights = {}, {}, {}
    -- What the players can build: on some builder's menu, or on a computer
    -- player's list.
    local buildable = {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and info.menu ~= nil then
            for _, made in ipairs(info.menu) do
                buildable[made] = true
            end
        end
    end
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and info.mobile and not info.is_commander and (info.cost_m or 0) > 0
            and (buildable[index] or (info.values.built_by_count or 0) > 0) then
            metals[#metals + 1] = info.cost_m
            speeds[#speeds + 1] = info.values.max_velocity or 0
            sights[#sights + 1] = info.values.sight_distance or 0
        end
    end
    scout_marks = {
        metal = quantile(metals, 0.25),
        speed = quantile(speeds, 0.75),
        sight = quantile(sights, 0.75),
        known = #metals > 0,
    }
    if scout_marks.known then
        print(string.format("transport: scout marks metal %.0f speed %.2f sight %.0f over %d types", scout_marks.metal,
            scout_marks.speed, scout_marks.sight, #metals))
    end
    return scout_marks
end

-- A firing weapon with a range and damage: its default, or the most it does
-- to some type (a flak gun's default damage is 0 and it shoots aircraft).
local function has_weapon(info)
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots[slot]
        if values ~= nil and (values[1] or 0) > 0 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
            return true
        end
    end
    return false
end

-- An unarmed unit that moves, builds nothing and carries nothing.
local function unarmed_mover(info)
    return info ~= nil and info.mobile and info.dps <= 0 and not has_weapon(info) and not info.is_builder
        and not info.is_commander and info.carry == nil
end

-- R16's scout-like unit (scouts are R20's: the draw leaves them alone).
function transport.scout_like(type_index)
    local info = facts.info[type_index]
    if not unarmed_mover(info) then
        return false
    end
    local found = marks()
    if not found.known then
        return true
    end
    local values = info.values
    return (info.cost_m or 0) <= found.metal or (values.max_velocity or 0) > found.speed
        or (values.sight_distance or 0) > found.sight
end

-- A mover nothing in the brain uses: an unarmed vehicle or ship that moves,
-- builds nothing and carries nothing, whose job is to sense (the enemy
-- picture's `intel`: a radar or sonar of 200 or more, no economy, nothing
-- that flies), and that is no scout. Economy units that move (a floating
-- reactor), units with a weapon that does no damage (an anti-missile
-- launcher) and the rest are not touched.
function transport.idle_mover(type_index)
    local cached = idle_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local found = unarmed_mover(info) and (info.values.canmove or 0) ~= 0 and enemy.role_of(type_index) == "intel"
        and not transport.scout_like(type_index)
    if scout_marks ~= nil and scout_marks.known then
        idle_cache[type_index] = found
    end
    return found
end

-- ---------------------------------------------------------------- the job

-- The job the seat has (transport.look): whether the task has one, how many
-- carriers it wants, the least footprint among the stranded units (a carrier
-- whose size is smaller carries none), the carriers the seat has (finished
-- or not) and the stranded units' count and metal.
local function no_job()
    return {open = false, wanted = 0, fleet = 0, fleet_air = 0, least = 0, metal = 0, count = 0, tick = -1}
end

function transport.job_now()
    return transport.jobs or no_job()
end

-- Test hook: the job the draw reads.
function transport.set_job(job)
    transport.jobs = job
end

-- Whether a carrier of this type has a job: the task is on, the job is
-- open, the type reaches the drop (an aircraft always, a ground carrier by
-- the route answer), it is big enough for what is stranded, and the fleet
-- is not full.
function transport.job_for(type_index)
    if not transport.on() then
        return false
    end
    local job = transport.jobs
    if job == nil then
        return false
    end
    local carry = transport.carrier(type_index)
    if carry == nil then
        return false
    end
    -- An attempt on an enemy commander in view: one aircraft that can carry it.
    if job.nap ~= nil and carry.flies and (job.fleet_air or 0) < 1 and carry.size >= job.nap then
        return true
    end
    if not job.open then
        return false
    end
    if not carry.flies and rows.option_reaches(type_index) ~= 1 then
        return false
    end
    if carry.size < (job.least or 0) then
        return false
    end
    return (job.fleet or 0) < (job.wanted or 0)
end

-- The learned chance that strong players carry units across on a map like
-- this one, from reach.lua's inputs; nil without the table or the route
-- answer.
function transport.use_chance(tick)
    local model = learned ~= nil and learned.use or nil
    if model == nil then
        return nil
    end
    local values = reach.features(tick)
    if values == nil then
        return nil
    end
    local sum = model.intercept or 0
    for at, name in ipairs(model.features or {}) do
        sum = sum + (model.weights[at] or 0) * (values[name] or 0)
    end
    return 1 / (1 + math.exp(-math.max(-30, math.min(30, sum))))
end

-- The enemy's air carriers the seat saw lately: how many remembered units
-- of a type that carries and flies were seen within SEEN ticks.
local function enemy_carriers(tick)
    local count = 0
    for _, entry in pairs(sight.memory) do
        if tick - (entry.tick or 0) <= transport.SEEN then
            local info = facts.info[entry.type]
            if info ~= nil and info.carry ~= nil and info.carry.flies then
                count = count + 1
            end
        end
    end
    return count
end

-- The seat's own cover: the anti-air metal within COVER of its commander,
-- and the places of its anti-air (where a commander can go for cover).
-- Looked at with the job.
local function look_cover(list, tick)
    local commander = nil
    local places = {}
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and econ.is_finished(unit) then
            if info.is_commander and commander == nil then
                local x, z = world_of(unit)
                if x ~= nil then
                    commander = {x = x, z = z}
                end
            elseif info.dps > 0 and reach.anti_air(unit.type_index) then
                local x, z = world_of(unit)
                if x ~= nil then
                    places[#places + 1] = {x = x, z = z, metal = math.max(1, info.cost_m or 0)}
                end
            end
        end
    end
    local covered = 0
    if commander ~= nil then
        for _, place in ipairs(places) do
            if distance(place.x, place.z, commander.x, commander.z) <= transport.COVER then
                covered = covered + place.metal
            end
        end
    end
    transport.cover = {tick = tick, commander = commander, places = places, metal = covered}
end

-- Whether the commander is nappable now: the enemy has air carriers the seat
-- has seen lately and the seat's anti-air by its commander is under
-- COVER_METAL.
function transport.commander_risk(tick)
    local cover = transport.cover
    if not transport.active or cover == nil or cover.commander == nil then
        return false
    end
    if enemy_carriers(tick) == 0 then
        return false
    end
    return cover.metal < transport.COVER_METAL
end

-- The nearest anti-air of the seat (its place) a commander at (x, z) could
-- shelter by, when the commander is at risk and out of cover; nil when it
-- has cover or none is near (the draw builds some).
function transport.shelter(x, z, tick)
    if not transport.commander_risk(tick) then
        return nil
    end
    local best, best_d = nil, nil
    for _, place in ipairs(transport.cover.places) do
        local d = distance(x, z, place.x, place.z)
        if d <= transport.COVER_SEEK and (best_d == nil or d < best_d) then
            best, best_d = place, d
        end
    end
    if best ~= nil and best_d > transport.COVER * 0.5 then
        transport.counts.covers = transport.counts.covers + 1
        return best
    end
    return nil
end

-- What shoots at aircraft is drawn more while the commander is at risk.
function transport.anti_air_bonus(tick)
    if transport.commander_risk(tick) then
        return transport.COVER_BONUS
    end
    return 0
end

-- The draw's scores with every option the seat has no use for left out (a
-- new list), or the same list: a carrier without a job, any other mover
-- nothing uses. A change that would leave nothing to draw is not made.
-- R43 round 13: from UNARMED_PRESSURE of the unit limit's pressure (placement.lua), no unarmed unit that moves,
-- builds nothing and carries nothing is drawn, scout or not: round 11's base draws stood at the 250 limit
-- with 8.5 such units (jammers, spies, radar vehicles) against the built-in player's 2.
transport.UNARMED_PRESSURE = 0.25
transport.counts_pressed = 0

function transport.steer(decision, scores, me)
    if not transport.active or decision == nil or scores == nil then
        return scores
    end
    local options = decision.options
    local tick = me ~= nil and me.tick or 0
    local placement = require("placement")
    local pressed = placement ~= nil and (placement.pressure_now or 0) >= transport.UNARMED_PRESSURE
    local left = nil
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local type_index = options[at]
            local info = facts.info[type_index]
            if info ~= nil and info.mobile then
                local out = false
                if info.carry ~= nil then
                    out = not transport.job_for(type_index)
                elseif transport.idle_mover(type_index) then
                    out = true
                elseif pressed and unarmed_mover(info) then
                    out = true
                    transport.counts_pressed = transport.counts_pressed + 1
                end
                if out then
                    left = left or {}
                    left[at] = true
                end
            end
        end
    end
    local bonus = transport.anti_air_bonus(tick)
    if left == nil and bonus <= 0 then
        return scores
    end
    local kept = false
    for at = 1, #scores do
        if not (left ~= nil and left[at]) and scores[at] > -math.huge then
            kept = true
            break
        end
    end
    if not kept then
        return scores
    end
    local out = {}
    for at = 1, #scores do
        local value = scores[at]
        if left ~= nil and left[at] then
            value = -math.huge
            transport.counts.left_out = transport.counts.left_out + 1
        elseif bonus > 0 and value > -math.huge and reach.anti_air(options[at]) then
            value = value + bonus
        end
        out[at] = value
    end
    return out
end

-- ---------------------------------------------------------------- the seat

local function route_answer()
    local answer = rows.route_answer
    if answer == nil or answer.known ~= 1 or answer.own_x == nil or answer.enemy_x == nil then
        return nil
    end
    return answer
end

local function budget(tick)
    if routes_asked.tick ~= tick then
        routes_asked.tick = tick
        routes_asked.used = 0
    end
    return routes_asked.used < transport.ROUTES_PER_BEAT
end

-- The engine's own search (a test replaces it): whether a unit of `class`
-- finds a route between two places. An error never blocks a place.
function transport.ask_route(class, fx, fz, tx, tz)
    local map = game.map
    local ok, found = pcall(map.route, map, {x = math.floor(fx), z = math.floor(fz)},
        {x = math.floor(tx), z = math.floor(tz)}, class)
    if ok then
        return found ~= nil
    end
    return true
end

-- Whether a unit of `class` has a route between two places: true, false, or
-- nil while this beat's route is spent. An answer is kept.
local function route_between(class, fx, fz, tx, tz, tick)
    if class == false or class == nil then
        return true
    end
    local cell = front.ROUTE_CELL
    local key = class .. ":" .. (math.floor(fx) // cell) .. ":" .. (math.floor(fz) // cell) .. ">"
        .. (math.floor(tx) // cell) .. ":" .. (math.floor(tz) // cell)
    local known = route_cache[key]
    if known ~= nil then
        return known
    end
    if not budget(tick) then
        return nil
    end
    routes_asked.used = routes_asked.used + 1
    transport.counts.routes = transport.counts.routes + 1
    local reached = transport.ask_route(class, fx, fz, tx, tz)
    route_cache[key] = reached
    return reached
end

-- What the seat remembers that reaches a place: the metal of the anti-air
-- and of every other armed unit or structure (no commander) whose weapon's
-- reach and the margin cover it, among what was seen in the last FRESH
-- ticks. `margin` is how far past the reach counts.
local function danger_at(x, z, tick, margin)
    local aa_metal, armed_metal = 0, 0
    for _, entry in pairs(sight.memory) do
        local info = facts.info[entry.type]
        -- A structure stays where it was seen until the seat sees it gone; a
        -- unit that moves counts for what was seen lately.
        if info ~= nil and (not info.mobile or tick - (entry.tick or 0) <= transport.FRESH) then
            if info.dps > 0 and not info.is_commander and (entry.build or 1) >= 0.99 then
                local found = reach.weapons_of(entry.type)
                local range = found.range
                if found.aa and range < 1 then
                    range = 600
                end
                if distance(x, z, entry.world_x, entry.world_z) <= range + margin then
                    local metal = math.max(1, info.cost_m or 0)
                    armed_metal = armed_metal + metal
                    if found.aa then
                        aa_metal = aa_metal + metal
                    end
                end
            end
        end
    end
    return aa_metal, armed_metal
end
transport.danger_at = danger_at

-- Whether a place is safe to put a load down: nothing remembered reaches it
-- (with the margin) and no remembered defence or commander's weapon does.
local function safe_place(x, z, tick)
    local aa, armed = danger_at(x, z, tick, transport.MARGIN)
    if aa > 0 or armed > 0 then
        return false
    end
    return front.threat_at(x, z, tick) == nil
end

-- One pass over the seat's units: the carriers (finished) and how many the
-- seat has in all (a carrier started counts), the stranded armed ground
-- units near home, and the cover.
local function look_units(me, tick, home_x, home_z)
    local carriers, stranded = {}, {}
    local list = me:units()
    local metal, count, least, fleet, fleet_air = 0, 0, nil, 0, 0
    local armed_seen, armed_done, ground_cut = 0, 0, 0
    for index = 1, #list do
        local unit = list[index]
        local type_index = unit.type_index or 0
        local info = facts.info[type_index]
        if info ~= nil then
            if info.carry ~= nil then
                fleet = fleet + 1
                if info.carry.flies then
                    fleet_air = fleet_air + 1
                end
                if econ.is_finished(unit) then
                    carriers[#carriers + 1] = unit
                end
            elseif fighting(info) then
                armed_seen = armed_seen + 1
            end
            if info.carry == nil and fighting(info) and econ.is_finished(unit) and unit.squad ~= transport.BEACH
                and not transport.cargo_of[unit.id] then
                armed_done = armed_done + 1
                local made = reach.reach_of(type_index)
                if made ~= nil and made.cat == "g0" then
                    ground_cut = ground_cut + 1
                    local x, z = world_of(unit)
                    if x ~= nil and distance(x, z, home_x, home_z) <= transport.HOME_RADIUS then
                        stranded[#stranded + 1] = unit
                        metal = metal + math.max(1, info.cost_m or 0)
                        count = count + 1
                        local footprint = info.values.footprint_x or 0
                        if least == nil or footprint < least then
                            least = footprint
                        end
                    end
                end
            end
        end
    end
    look_cover(list, tick)
    return carriers, stranded, {metal = metal, count = count, least = least or 0, fleet = fleet, fleet_air = fleet_air,
        armed = armed_seen, finished = armed_done, cut = ground_cut}
end

-- ---------------------------------------------------------------- the drop

-- The places a drop is tried at: points on the line from the enemy start
-- toward the seat's, at the DISTANCES (in their order), and beside it on the
-- SIDES, the line's own first.
local function candidates(answer)
    local ox, oz, ex, ez = answer.own_x, answer.own_z, answer.enemy_x, answer.enemy_z
    local length = distance(ox, oz, ex, ez)
    if length < 1 then
        return {}
    end
    local dx, dz = (ox - ex) / length, (oz - ez) / length
    local px, pz = -dz, dx
    local state = front.state() or {}
    local width, height = state.width or 0, state.height or 0
    local list = {}
    for _, d in ipairs(transport.DISTANCES) do
        if d < length - 200 then
            for _, side in ipairs(transport.SIDES) do
                local x, z = ex + dx * d + px * side, ez + dz * d + pz * side
                local inside = x >= 64 and z >= 64 and (width <= 0 or x < width - 64) and (height <= 0 or z < height - 64)
                if inside then
                    list[#list + 1] = {x = x, z = z, d = d, side = side}
                end
            end
        end
    end
    return list
end

-- The movement classes of a list of units (names), the key of the set, and
-- false for what flies.
local function classes_of(list)
    local classes, seen = {}, {}
    for _, unit in ipairs(list) do
        local class = front.class_of(unit.type_index or 0)
        if class and not seen[class] then
            seen[class] = true
            classes[#classes + 1] = class
        end
    end
    table.sort(classes)
    return classes
end

-- The drop place for cargo of these classes and a carrier of this class
-- (false for an aircraft): the first candidate that is safe, that the
-- cargo's classes can stand on and cross from to the enemy start, and that
-- a ground carrier reaches from home. Returns the place, false when none is
-- left to try, or nil while a route is still to be asked.
local function find_drop(answer, cargo, carrier_class, tick)
    local ex, ez = answer.enemy_x, answer.enemy_z
    local pending = false
    for _, spot in ipairs(candidates(answer)) do
        local ok = safe_place(spot.x, spot.z, tick)
        if ok then
            for _, class in ipairs(cargo) do
                if not front.enterable(class, spot.x, spot.z) then
                    ok = false
                    break
                end
            end
        end
        if ok then
            for _, class in ipairs(cargo) do
                local found = route_between(class, spot.x, spot.z, ex, ez, tick)
                if found == nil then
                    pending = true
                    ok = nil
                    break
                elseif found == false then
                    ok = false
                    break
                end
            end
        end
        if ok and carrier_class then
            local found = route_between(carrier_class, answer.own_x, answer.own_z, spot.x, spot.z, tick)
            if found == nil then
                pending = true
                ok = nil
            elseif found == false then
                ok = false
            end
        end
        if ok == true then
            return {x = spot.x, z = spot.z}
        end
        if ok == nil then
            -- A farther place might be settled, but the nearer one is still
            -- to be asked: wait for it rather than take a worse one.
            return nil
        end
    end
    if pending then
        return nil
    end
    return false
end

-- ---------------------------------------------------------------- the ferries

local function ferry_of(unit)
    local ferry = transport.ferries[unit.id]
    if ferry == nil then
        ferry = {unit = unit, mode = "idle", cargo = {}, loaded = {}, since = 0, fails = 0, tries = 0, ready = 0}
        transport.ferries[unit.id] = ferry
        transport.claimed[unit.id] = true
        transport.counts.built = transport.counts.built + 1
    end
    ferry.unit = unit
    return ferry
end

local function release(ferry)
    for id in pairs(ferry.cargo) do
        transport.cargo_of[id] = nil
        transport.claimed[id] = nil
    end
    ferry.cargo = {}
    ferry.loaded = {}
end

local function alive(unit)
    return unit ~= nil and unit.alive == true
end

-- Whether Classic's tasks leave a unit alone (plan.claimed): a carrier of
-- the task's, or cargo it holds.
function transport.owns(unit)
    local id = unit ~= nil and unit.id or nil
    return id ~= nil and transport.claimed[id] == true
end

-- Hurt below HURT of its health.
local function hurt(unit)
    local health, most = unit.health, unit.max_health
    if health == nil or most == nil then
        return false
    end
    health, most = facts.number_of(health), facts.number_of(most)
    return most > 0 and health / most < transport.HURT
end

-- Whether the unit has nothing to do: no order at its head, or one that is
-- only a standing order (`head_order` gives nothing, or the order's kind, whether
-- it is busy and whether it is idle).
local function without_orders(unit)
    local kind, _, idle = unit:head_order()
    return kind == nil or idle == true
end

local function aboard(ferry)
    local n = 0
    for _ in pairs(ferry.loaded) do
        n = n + 1
    end
    return n
end

-- The dearest stranded units a carrier can take that fit it, as many as its
-- capacity and the learned load allow (an aircraft carries one), the
-- dearest first and the nearest among equals.
local function pick_cargo(ferry, stranded)
    local info = facts.info[ferry.unit.type_index or 0]
    local carry = info ~= nil and info.carry or nil
    if carry == nil then
        return {}
    end
    local limit = carry.flies and 1 or carry.capacity
    local load = learned ~= nil and learned.load or nil
    if load ~= nil and not carry.flies then
        limit = math.max(1, math.min(limit, math.floor(load)))
    end
    local x, z = world_of(ferry.unit)
    local fit = {}
    for _, unit in ipairs(stranded) do
        local cargo_info = facts.info[unit.type_index or 0]
        if cargo_info ~= nil and (cargo_info.values.footprint_x or 0) <= carry.size and not transport.cargo_of[unit.id]
            and not transport.beach[unit.id] then
            local ux, uz = world_of(unit)
            fit[#fit + 1] = {
                unit = unit,
                metal = cargo_info.cost_m or 0,
                d = (x ~= nil and ux ~= nil) and distance(x, z, ux, uz) or 0,
            }
        end
    end
    table.sort(fit, function(a, b)
        if a.metal ~= b.metal then
            return a.metal > b.metal
        end
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.unit.id < b.unit.id
    end)
    local picked = {}
    for at = 1, math.min(limit, #fit) do
        picked[#picked + 1] = fit[at].unit
    end
    return picked
end

local function begin_loading(ferry, picked, tick)
    ferry.mode = "loading"
    ferry.since = tick
    ferry.tries = 0
    ferry.home_drop = false
    ferry.cargo = {}
    ferry.loaded = {}
    for at, unit in ipairs(picked) do
        ferry.cargo[unit.id] = unit
        transport.cargo_of[unit.id] = ferry.unit.id
        transport.claimed[unit.id] = true
        ferry.unit:load(unit, at > 1)
    end
    transport.counts.trips = transport.counts.trips + 1
    say(tick, string.format("carrier %d loads %d unit(s)", ferry.unit.id, #picked))
end

local function go_home(ferry, answer, tick)
    ferry.mode = "returning"
    ferry.since = tick
    ferry.unit:move(raw_point(answer.own_x, answer.own_z), false)
end

local function become_idle(ferry)
    ferry.mode = "idle"
    ferry.fails = 0
    ferry.nap = nil
end

local function depart(ferry, place, tick, home)
    ferry.mode = "flying"
    ferry.since = tick
    ferry.tries = 1
    ferry.home_drop = home == true
    ferry.drop = {x = place.x, z = place.z}
    ferry.unit:unload(raw_point(place.x, place.z), false)
    say(tick, string.format("carrier %d goes to %.0f,%.0f with %d aboard%s", ferry.unit.id, place.x, place.z, aboard(ferry),
        ferry.home_drop and " (home)" or ""))
end

-- The places beside a drop place a carrier tries, in turn.
local SPIRAL = {{0, 0}, {1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, -1}, {2, 0}, {-2, 0}}

-- A carrier's turn.
local function carrier_turn(ferry, answer, stranded, tick)
    local unit = ferry.unit
    local info = facts.info[unit.type_index or 0]
    local carry = info.carry
    local drop = transport.drop
    if ferry.mode == "idle" then
        if tick < ferry.ready then
            return
        end
        local job = transport.jobs
        if job == nil or not job.open or not drop then
            return
        end
        local picked = pick_cargo(ferry, stranded)
        if #picked > 0 then
            begin_loading(ferry, picked, tick)
        end
    elseif ferry.mode == "loading" then
        local wanted = 0
        for id, cargo in pairs(ferry.cargo) do
            if alive(cargo) then
                wanted = wanted + 1
            else
                ferry.cargo[id] = nil
                ferry.loaded[id] = nil
                transport.cargo_of[id] = nil
                transport.claimed[id] = nil
            end
        end
        local held = aboard(ferry)
        local waited = tick - ferry.since
        local limit = carry.flies and transport.AIR_LOAD_TICKS or transport.LOAD_TICKS
        if held > 0 and (held >= wanted or waited >= limit) then
            if drop then
                depart(ferry, drop, tick, false)
            else
                -- The place is gone: the load is put down at home.
                depart(ferry, {x = answer.own_x, z = answer.own_z}, tick, true)
            end
        elseif held == 0 and (wanted == 0 or waited >= limit) then
            ferry.fails = ferry.fails + 1
            transport.counts.aborted = transport.counts.aborted + 1
            release(ferry)
            unit:stop()
            ferry.mode = "idle"
            -- A carrier that loads nothing rests longer each time (a minute
            -- at most), and tries again.
            ferry.ready = tick + math.min(transport.FAIL_REST_MAX, transport.FAIL_REST * (1 << math.min(ferry.fails - 1, 6)))
        end
    elseif ferry.mode == "flying" then
        if aboard(ferry) == 0 then
            go_home(ferry, answer, tick)
            return
        end
        local unsafe = false
        if not ferry.home_drop and ferry.drop ~= nil then
            unsafe = not safe_place(ferry.drop.x, ferry.drop.z, tick)
        end
        if (unsafe or hurt(unit) or tick - ferry.since >= transport.FLY_TICKS) and not ferry.home_drop then
            -- No drop into anti-air: the load goes home and is put down there.
            transport.counts.aborted = transport.counts.aborted + 1
            if unsafe then
                transport.drop = nil
            end
            depart(ferry, {x = answer.own_x, z = answer.own_z}, tick, true)
            return
        end
        -- Over its place with the cargo still aboard: the ground there is not
        -- clear for it. Another try, a little beside the place.
        local stuck = false
        local x, z = world_of(unit)
        if x ~= nil and distance(x, z, ferry.drop.x, ferry.drop.z) <= transport.NEAR then
            ferry.near_since = ferry.near_since or tick
            stuck = tick - ferry.near_since >= transport.NEAR_TICKS
        else
            ferry.near_since = nil
        end
        if without_orders(unit) or stuck then
            if ferry.tries >= transport.UNLOAD_TRIES then
                if not ferry.home_drop then
                    depart(ferry, {x = answer.own_x, z = answer.own_z}, tick, true)
                end
            else
                ferry.tries = ferry.tries + 1
                ferry.near_since = nil
                local spot = SPIRAL[(ferry.tries - 1) % #SPIRAL + 1]
                local at_x, at_z = ferry.drop.x + spot[1] * transport.OFFSET, ferry.drop.z + spot[2] * transport.OFFSET
                unit:unload(raw_point(at_x, at_z), false)
                say(tick, string.format("carrier %d tries %d to put its load down at %.0f,%.0f", unit.id, ferry.tries, at_x, at_z))
            end
        end
    elseif ferry.mode == "returning" then
        local x, z = world_of(unit)
        if (x ~= nil and distance(x, z, answer.own_x, answer.own_z) <= 600) or tick - ferry.since >= transport.RETURN_TICKS
            or without_orders(unit) then
            release(ferry)
            become_idle(ferry)
        end
    end
end

-- ---------------------------------------------------------------- napping

-- The enemy commander worth lifting: seen in the last look, a handle the
-- seat sees now, whose surroundings hold at most NAP_AA_METAL of what
-- shoots at aircraft (and of any other armed units but commanders) within
-- their reach and NAP_DANGER. The nearest to the carrier.
local function nap_target(me, carrier_info, x, z, tick)
    local best, best_d = nil, nil
    local limit = (learned ~= nil and learned.nap ~= nil and learned.nap.aa_metal) or transport.NAP_AA_METAL
    for id, entry in pairs(sight.memory) do
        local info = facts.info[entry.type]
        if info ~= nil and info.is_commander and tick - (entry.tick or 0) <= transport.BEAT + 8 and entry.handle ~= nil
            and (info.values.footprint_x or 0) <= carrier_info.carry.size then
            local d = distance(x, z, entry.world_x, entry.world_z)
            if d <= transport.NAP_RANGE and (best_d == nil or d < best_d) then
                local aa = danger_at(entry.world_x, entry.world_z, tick, transport.NAP_DANGER)
                local ok_seen, seen = pcall(me.sees_unit, me, entry.handle)
                if aa <= limit and ok_seen and seen == true and transport.napped == nil then
                    best, best_d = entry, d
                end
            end
        end
    end
    return best
end

local function nap_turn(ferry, me, tick)
    local unit = ferry.unit
    local nap = ferry.nap
    if nap == nil then
        become_idle(ferry)
        return
    end
    if nap.aboard ~= nil then
        if not nap.boomed then
            nap.boomed = tick
            unit:self_destruct()
            say(tick, string.format("carrier %d has the commander %d aboard and destroys itself", unit.id, nap.target))
        end
        return
    end
    if tick - nap.since >= transport.NAP_TICKS then
        transport.napped = nil
        ferry.nap = nil
        ferry.mode = "idle"
        ferry.ready = tick + transport.NAP_COOLDOWN
        unit:stop()
        transport.counts.aborted = transport.counts.aborted + 1
        say(tick, string.format("carrier %d gives up the commander", unit.id))
    end
end

-- An idle aircraft carrier may go for an enemy commander in sight (a
-- hovercraft or a ship cannot catch one).
local function try_nap(ferry, me, tick)
    local unit = ferry.unit
    local info = facts.info[unit.type_index or 0]
    if info == nil or info.carry == nil or not info.carry.flies or ferry.mode ~= "idle" or tick < ferry.ready
        or transport.napped ~= nil then
        return false
    end
    local x, z = world_of(unit)
    if x == nil then
        return false
    end
    local entry = nap_target(me, info, x, z, tick)
    if entry == nil then
        return false
    end
    ferry.mode = "nap"
    ferry.nap = {target = entry.handle.id, handle = entry.handle, since = tick}
    transport.napped = {target = entry.handle.id, carrier = unit.id, since = tick}
    transport.counts.naps = transport.counts.naps + 1
    unit:load(entry.handle, false)
    say(tick, string.format("carrier %d goes for the commander %d seen at %.0f,%.0f", unit.id, entry.handle.id,
        entry.world_x, entry.world_z))
    return true
end

-- ---------------------------------------------------------------- events

-- A unit of the seat's was started (brain.lua, onUnitCreated): a carrier
-- counts at once in the job's fleet, so two builders that pick in one turn
-- do not both draw the carrier the job wanted one of.
function transport.created(unit)
    local job = transport.jobs
    if job == nil or unit == nil then
        return
    end
    local info = facts.info[unit.type_index or 0]
    if info ~= nil and info.carry ~= nil then
        job.fleet = (job.fleet or 0) + 1
        if info.carry.flies then
            job.fleet_air = (job.fleet_air or 0) + 1
        end
    end
end

-- A unit was put down: units the task carried go to the strike group of
-- their own, unless the load was put down at home.
function transport.unloaded(unit, carrier)
    if unit == nil or carrier == nil then
        return
    end
    local ferry = transport.ferries[carrier.id]
    if ferry == nil or not ferry.loaded[unit.id] then
        return
    end
    ferry.loaded[unit.id] = nil
    ferry.cargo[unit.id] = nil
    transport.cargo_of[unit.id] = nil
    transport.counts.dropped = transport.counts.dropped + 1
    say(transport.now, string.format("unit %d put down by carrier %d%s", unit.id, carrier.id, ferry.home_drop and " at home" or ""))
    if ferry.home_drop then
        transport.claimed[unit.id] = nil
    else
        -- The unit is the beachhead's now: Classic's tasks still leave it
        -- to front.lua's strike group (squad 9), which is not Classic's.
        transport.claimed[unit.id] = nil
        transport.beach[unit.id] = true
        if transport.me ~= nil then
            transport.me:assign(unit, transport.BEACH)
        end
    end
end

-- A unit was taken aboard: the task's cargo, or a nap's target.
function transport.loaded(unit, carrier)
    if unit == nil or carrier == nil then
        return
    end
    local ferry = transport.ferries[carrier.id]
    if ferry == nil then
        return
    end
    if ferry.nap ~= nil and ferry.nap.target == unit.id then
        ferry.nap.aboard = transport.now or 0
        transport.counts.pickups = transport.counts.pickups + 1
        say(transport.now, string.format("carrier %d has picked up the commander %d", carrier.id, unit.id))
        return
    end
    if ferry.cargo[unit.id] ~= nil then
        ferry.loaded[unit.id] = true
        transport.counts.loaded = transport.counts.loaded + 1
    end
end

-- A unit died where the seat may know it: a carrier of the seat's ends its
-- trip, a nap's target dying is a kill, and a unit put down is no more.
function transport.destroyed(unit)
    if unit == nil then
        return
    end
    local ferry = transport.ferries[unit.id]
    if ferry ~= nil then
        release(ferry)
        transport.ferries[unit.id] = nil
        transport.claimed[unit.id] = nil
        transport.counts.lost = transport.counts.lost + 1
        if ferry.nap ~= nil and transport.napped ~= nil and transport.napped.carrier == unit.id and ferry.nap.aboard == nil then
            -- Lost before it had the commander: the attempt is over. One that
            -- died with it aboard waits for the commander's own death.
            transport.napped = nil
        end
    end
    local napped = transport.napped
    if napped ~= nil and napped.target == unit.id then
        transport.counts.kills = transport.counts.kills + 1
        transport.napped = nil
        say(transport.now, string.format("the commander %d is dead", unit.id))
    end
    transport.claimed[unit.id] = nil
    transport.cargo_of[unit.id] = nil
    transport.beach[unit.id] = nil
end

-- ---------------------------------------------------------------- the turn

-- Whether an enemy commander has been seen lately with little to shoot at
-- aircraft about it: the footprint it takes in (a carrier of that size will
-- do), or nil.
local function nap_wanted(tick)
    local limit = (learned ~= nil and learned.nap ~= nil and learned.nap.aa_metal) or transport.NAP_AA_METAL
    local best = nil
    for _, entry in pairs(sight.memory) do
        local info = facts.info[entry.type]
        if info ~= nil and info.is_commander and tick - (entry.tick or 0) <= transport.SEEN then
            local aa = danger_at(entry.world_x, entry.world_z, tick, transport.NAP_DANGER)
            if aa <= limit then
                local footprint = info.values.footprint_x or 0
                if best == nil or footprint > best then
                    best = footprint
                end
            end
        end
    end
    return best
end

-- The job and the drop place, looked at every JOB_EVERY ticks.
local function look(me, tick, answer)
    transport.counts.looks = transport.counts.looks + 1
    local carriers, stranded, found = look_units(me, tick, answer.own_x, answer.own_z)
    local chance = transport.use_chance(tick)
    local minute = tick / 1800
    local wanted = 0
    local open = false
    local metal_floor = (learned ~= nil and learned.stranded_metal) or transport.JOB_METAL
    local from = (learned ~= nil and learned.first_minute) or 0
    local threshold = (learned ~= nil and learned.use ~= nil and learned.use.threshold) or 0.5
    if chance ~= nil and chance >= threshold and minute >= from and found.metal >= metal_floor and found.count > 0 then
        open = true
        local fleet_cap = (learned ~= nil and learned.fleet) or 3
        local per_trip = (learned ~= nil and learned.load) or 1
        wanted = math.max(1, math.min(math.floor(fleet_cap), math.ceil(found.count / math.max(1, per_trip * 4))))
    end
    local nap = nap_wanted(tick)
    if nap ~= nil and not transport.nap_said then
        transport.nap_said = true
        say(tick, string.format("an enemy commander is in view: a carrier of size %d is wanted for it", nap))
    end
    transport.jobs = {
        open = open,
        wanted = wanted,
        fleet = found.fleet,
        fleet_air = found.fleet_air,
        nap = nap,
        armed = found.armed,
        finished = found.finished,
        cut = found.cut,
        least = found.least,
        metal = found.metal,
        count = found.count,
        chance = chance,
        tick = tick,
    }
    return carriers, stranded
end

-- The drop place for the stranded units: asked for with the classes of what
-- is stranded and of the carriers' (the first the seat has, or the first a
-- carrier it could draw is of).
local function refresh_drop(answer, stranded, carriers, tick)
    if transport.drop ~= nil and transport.drop ~= false and tick - transport.drop.tick < transport.DROP_KEEP then
        return
    end
    if transport.drop == false and tick - (transport.drop_tick or 0) < transport.DROP_KEEP then
        return
    end
    if #stranded == 0 then
        return
    end
    local carrier_class = false
    local first = carriers[1]
    if first ~= nil then
        local info = facts.info[first.type_index or 0]
        if info ~= nil and info.carry ~= nil and not info.carry.flies then
            carrier_class = front.class_of(first.type_index) or false
        end
    end
    local found = find_drop(answer, classes_of(stranded), carrier_class, tick)
    if found == nil then
        return
    end
    if found == false then
        transport.drop = false
        transport.drop_tick = tick
    else
        found.tick = tick
        transport.drop = found
    end
end

local function turn(me, tick)
    local answer = route_answer()
    if answer == nil or not transport.on() then
        return
    end
    if stagger.of(tick) % transport.BEAT ~= transport.PHASE then
        return
    end
    transport.me = me
    transport.now = tick
    -- An attempt whose carrier went with the commander aboard and whose kill
    -- was never heard of is forgotten after a while.
    if transport.napped ~= nil and tick - transport.napped.since >= transport.NAP_TICKS + 900 then
        transport.napped = nil
    end
    local carriers, stranded = {}, {}
    if tick - looked >= transport.JOB_EVERY or transport.jobs == nil then
        looked = tick
        carriers, stranded = look(me, tick, answer)
    else
        local list = me:units()
        for index = 1, #list do
            local unit = list[index]
            local info = facts.info[unit.type_index or 0]
            if info ~= nil and info.carry ~= nil and econ.is_finished(unit) then
                carriers[#carriers + 1] = unit
            end
        end
        stranded = transport.stranded_now or {}
    end
    transport.stranded_now = stranded
    refresh_drop(answer, stranded, carriers, tick)
    for _, unit in ipairs(carriers) do
        local ferry = ferry_of(unit)
        if ferry.mode == "nap" then
            nap_turn(ferry, me, tick)
        elseif ferry.mode == "idle" and try_nap(ferry, me, tick) then
            -- The carrier is off to lift an enemy commander.
            transport.claimed[unit.id] = true
        else
            carrier_turn(ferry, answer, stranded, tick)
        end
    end
end

-- The seat's cover for its commander, looked at every JOB_EVERY ticks at a
-- network level (the nap defence needs no option).
local function watch(me, tick)
    if stagger.of(tick) % transport.BEAT ~= transport.PHASE or tick - (transport.cover ~= nil and transport.cover.tick or -1e9) < transport.JOB_EVERY then
        return
    end
    look_cover(me:units(), tick)
end

-- Every turn of a live seat at a network level, after Classic's tasks. A
-- fault turns the task off (printed once), the draw rule stays.
function transport.run(me, tick)
    if not transport.active then
        return
    end
    if not transport.said then
        transport.said = true
        say(tick, string.format("the task is %s (%s, %s)", transport.on() and "on" or "off", reach.value,
            learned ~= nil and "table" or "no table"))
    end
    if not transport.disabled then
        local ok, problem = pcall(watch, me, tick)
        if not ok then
            transport.fault(problem)
        end
    end
    if not transport.on() then
        return
    end
    local ok, problem = pcall(turn, me, tick)
    if not ok then
        transport.fault(problem)
    end
    if tick > 0 and tick % 6000 == 0 then
        print("transport status tick " .. tick .. ": " .. transport.status())
    end
end

-- Hooks the task into the seat (brain.lua, at start): Classic's tasks leave
-- the task's carriers and cargo alone, and with the task on squad 9 is a
-- strike group of its own (front.lua's rules, no recruiting) instead of the
-- siege, which never has members.
function transport.install(seat, strike)
    local plan = require("plan")
    plan.carrying = transport.owns
    if not transport.rank_on then
        return
    end
    local task = seat.tasks[transport.BEACH]
    task.kind = "strike"
    task.min_size = 0
    task.launch = 1
    task.merge_radius = 20000
    task.source = transport.BEACH
    task.every = 150
    task.run = function()
        strike.run(seat, task)
    end
end

-- Status text for the status line.
function transport.status()
    local counts = transport.counts
    local job = transport.jobs
    return string.format(
        "transport %s %s job %s wanted %d armed %d/%d/%d stranded %d/%d trips %d loaded %d dropped %d lost %d aborted %d left_out %d routes %d drop %s naps %d pickups %d kills %d covers %d",
        transport.on() and "on" or "off",
        learned ~= nil and "table" or "no-table",
        job ~= nil and job.open and "open" or "none",
        job ~= nil and job.wanted or 0,
        job ~= nil and job.armed or 0,
        job ~= nil and job.finished or 0,
        job ~= nil and job.cut or 0,
        job ~= nil and job.count or 0,
        job ~= nil and job.metal or 0,
        counts.trips,
        counts.loaded,
        counts.dropped,
        counts.lost,
        counts.aborted,
        counts.left_out,
        counts.routes,
        transport.drop and string.format("%.0f,%.0f", transport.drop.x, transport.drop.z) or "-",
        counts.naps,
        counts.pickups,
        counts.kills,
        counts.covers
    )
end

return transport
