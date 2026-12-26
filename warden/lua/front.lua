-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Finishing the game (README.md, "Finishing the game"): the strike groups'
-- and the commander's rules at a network level, each a package option
-- (oabrain.yaml; `front.configure`). With every option at its default the
-- strike groups and the commander play Classic's rules, as version 0.4 did:
-- a group launches at Classic's launch size and attacks while it has more
-- than Classic's floor, it attacks the nearest enemy in sight, and with none
-- in sight it patrols toward the nearest place an enemy was last seen, or
-- the nearest other start. One fix stays on whatever the options: with no
-- enemy in sight, a place no unit of the group can reach (map:route over the
-- terrain) is passed over for the next nearest one it reaches, while one is
-- reachable (R01's army parked for 90 minutes at a place it never got to).
--
-- The options, off by default (their ranges are in README.md):
--
--   pull_back     a launched group comes home when its fighting metal where
--                 it fights falls below this many times the enemy's, and a
--                 group outweighed near its target does not launch
--   commander_radius  the commander builds within this share of the
--                 distance to the nearest enemy start, and backs away from a
--                 remembered enemy commander or static defence in range
--
-- Three rules were options and are constants at their defaults, since R12
-- took two of the brain standard's sixteen options (front.JOIN and
-- front.LEAD_LEG, off) and R30 a third (front.UNSEEN_CAP, 0):
--
--   UNSEEN_CAP    the launch ratios count the enemy network's units not yet
--                 seen, at most this many times the remembered ones
--   work          R24's army at work (default `split` since 0.14) (the end of this file): standing
--                 groups go, where they head, and a second front, each
--                 decided by networks trained on strong players' games
--
-- One rule was an option and is a constant at its default since R24 took
-- its slot among the brain standard's sixteen options (front.LATE_MINUTE,
-- off): from this game minute a group that leads (its fighting metal at
-- least the enemy's whole) launches at any size. A launch at a fixed minute
-- is the timetable the learned go draw replaces.
--
-- Three rules were options and are constants at their defaults since R12
-- and R13 took their three of the brain standard's sixteen options
-- (front.LAUNCH_RATIO, front.JOIN and front.LEAD_LEG, off):
--
--   LAUNCH_RATIO  a group also launches below the launch size on fighting
--                 metal, at least this many times the enemy's it remembers
--                 near the target (with no enemy in sight, also this many
--                 times the enemy's whole fighting metal), and an enemy in
--                 sight near home is always fought
--   JOIN          on a map whose starts meet by land, the navy's units that
--                 need no water join the land army
--   LEAD_LEG      with no enemy in sight a group heads for the nearest enemy
--                 start it has not stood at, then the nearest remembered
--                 place, forgets what it remembered where it stands, passes
--                 over a lead it never closes on and fliers as targets, sends
--                 only the units whose class reaches, and walks a long route
--                 in legs of this many world units (0 off)
--
-- The counters keep 0.4's cap on the projection (enemy.SCALE_LIMIT, 4); the
-- option that set it was folded away to fit the brain standard's sixteen
-- options beside the opening rules.
--
-- With R12's option `defence` (defend.lua) the groups hold at home while
-- the first wave is due, and strike the enemy's economy after a wave breaks.
-- With R13's option `finish` (finish.lua) a group that is ahead goes for the
-- enemy commander, and from the option's minute every group does.
--
-- Everything here reads what the seat has seen, the map's terrain and the
-- enemy network's estimate. No rule reads a unit the seat has not seen, and
-- no rule names a unit, a mod or a map.

local defend = require("defend")
local stagger = require("stagger")
local econ = require("econ")
local enemy = require("enemy")
local facts = require("facts")
local finish = require("finish")
local required = require("required")
local rng = require("rng")
local sight = require("sight")
local squads = require("squads")

local front = {}

-- The options and their defaults (0.4's play; 0.6 played the values in
-- README.md's table). A value of 0 turns a number option's rule off.
front.DEFAULTS = {
    pull_back = 0,
    commander_radius = 0,
    work = "split",
}
front.option = {}
for key, value in pairs(front.DEFAULTS) do
    front.option[key] = value
end
-- The options `launch_ratio` (until R13), `join` and `lead_leg` (until
-- R12), as constants at their defaults (off; README.md, "Options").
front.LAUNCH_RATIO = 0
front.JOIN = false
-- R43 round 30 (decision 102): the leads on, in legs of 768 world units. With them off a group patrolled straight
-- for the enemy start, and its units' own path search stopped in a dead end: in a skirmish against an idle human
-- a strike group of 14 to 43 units stood still 900 world units short of the human's commander for six minutes,
-- under a fresh patrol order every 10 seconds. 0 turns it off (round 29's play).
front.LEAD_LEG = 768
-- The option `late_minute` until R24, as a constant at its default (off).
front.LATE_MINUTE = 0
-- R30 took the option `unseen_cap`'s slot for `reach`: it only acted with
-- `launch_ratio` above 0, which is off by default, and R06's search found
-- nothing in it. It is a constant at its default, 0 (the launch ratios
-- count only what is remembered).
front.UNSEEN_CAP = 0

-- "Near" a point, in world units.
front.NEAR = 640
-- A remembered mobile enemy counts near a point for this many ticks after
-- it was last seen; a static defence counts while it is remembered.
front.FRESH = 900
-- A group whose centre comes this close to a place has stood there.
front.VISIT = 384
-- A lead the group has not closed on by STUCK_CLOSER world units in
-- STUCK_RUNS runs while attacking is passed over for STUCK_TICKS.
front.STUCK_RUNS = 6
front.STUCK_CLOSER = 64
front.STUCK_TICKS = 9000
-- The defence radius: this share of the distance to the nearest enemy
-- start, at least DEFEND_MIN world units.
front.DEFEND_SHARE = 0.3
front.DEFEND_MIN = 640
-- The commander's radius is at least COMMANDER_MIN world units. It backs
-- away from a threat whose reach plus COMMANDER_MARGIN covers it, to
-- COMMANDER_STEP beyond.
front.COMMANDER_MIN = 512
front.COMMANDER_MARGIN = 128
front.COMMANDER_STEP = 96
-- A threat is a weapon that reaches at most this far: there is no backing
-- away from a long-range plasma cannon's reach.
front.THREAT_REACH = 1000
-- The commander is looked at on this tick of every GUARD_EVERY.
front.GUARD_EVERY = 30
front.GUARD_PHASE = 8
-- Routes asked of the map in one turn; places are compared in cells of
-- ROUTE_CELL world units, and a class's answer for a place is kept for the
-- match: the terrain does not change, and a class's units stand in one
-- connected region (the base's, or the sea's), so the answer is asked once
-- from where one of them stands on ground its class can enter.
front.ROUTES_PER_TURN = 1
front.ROUTE_CELL = 64
-- How many of the enemies in sight nearest a group are looked at, and of
-- the remembered places nearest it.
front.SEEN_TARGETS = 8
front.PLACES = 64
-- Squad members a strike group's recruit may look at in one run while it
-- sheds stragglers (squads.recruit): about 6 million instructions.
front.SCAN_LIMIT = 10000
-- A game minute in ticks.
local MINUTE = 1800

local LAND_STRIKE, LAND_ARMY, NAVY_STRIKE, NAVY = 2, 3, 6, 7
local FIGHTING = {army = true, air = true, ship = true}
local SUBMERGED_DEPTH = 8

-- Development: print every land group decision (off in the package).
front.TRACE = false

front.counts = {
    launches = 0, pullbacks = 0, defends = 0, joined = 0, starts = 0, places = 0, forgotten = 0, stuck = 0,
    routes = 0, unreachable = 0, nowhere = 0, backed = 0, returned = 0, sites = 0, commander_leads = 0,
}
-- R43 round 8 (decision 91, "high value targets (i.e. commanders) ... go after them aggressively"): with no
-- enemy in sight, a group heads for an enemy commander seen within COMMANDER_FRESH ticks when the group's metal
-- that reaches it is COMMANDER_STRIKE times the commander's at least; the launch rule still decides whether
-- it goes.
front.COMMANDER_FRESH = 900
front.STAY_SHARE = 0.5
-- R43 round 15: from MASS_PRESSURE of the unit limit's pressure, or from the finishing option's all-in minute,
-- a group at home launches only with MASS_SHARE of the seat's army (Classic's wave stays the least). Round 14's
-- base draws at the limit sent waves of 6 to 28 against some 64 towers, each ground down to one unit and
-- called home while the next gathered (trace: Ror Shock, 13 such waves), with an army 2.4x the built-in
-- player's.
front.MASS_PRESSURE = 0.8
-- R43 round 20: off at the levels that leave massing out, and the commander lead at those that leave the
-- pursuit of the enemy commander out (levels.lua).
front.MASS_ON = true
front.COMMANDER_LEAD_ON = true
front.MASS_SHARE = 0.4
front.counts_massed = 0
-- R43 round 16: while massing applies, a launched group whose source squad at home holds at least as many units
-- as it still has out comes home to join them, so the next wave is one army. Round 15's full-length trace
-- (Core Prime Industrial Area): a 50-unit wave went in at minute 34, broke by minute 70, and its remnant stayed
-- "attacking" to minute 120 while 40 units waited at home, never launched.
front.counts_regrouped = 0
-- Only a spent wave regroups: one down to REGROUP_SHARE of what it launched with, out for REGROUP_AFTER ticks
-- at least (the first form, at any size, sent groups home as soon as they left: 211 launches, 210 recalls).
front.REGROUP_SHARE = 0.3
front.REGROUP_AFTER = 1800
front.COMMANDER_STRIKE = 3
-- The land group's last decision: its fighting metal, the enemy's near the
-- target and the enemy's whole (for the status lines).
front.last = {own = 0, near = 0, total = 0}
front.disabled = false

-- The values of the choice `work`, each adding one (the end of this file).
front.WORK = {"classic", "go", "aim", "split"}
front.WORK_LEVEL = {classic = 0, go = 1, aim = 2, split = 3}

-- The seat's options (`me.options`): each of DEFAULTS takes the package's
-- value when it has the default's type (for `work`, one of its values),
-- else the default.
function front.configure(options)
    for key, value in pairs(front.DEFAULTS) do
        local given = type(options) == "table" and options[key] or nil
        if type(given) == type(value) and (key ~= "work" or front.WORK_LEVEL[given] ~= nil) then
            front.option[key] = given
        else
            front.option[key] = value
        end
    end
end

-- Whether a group's rules (any of LAUNCH_RATIO, pull_back, LATE_MINUTE) or
-- the leads are on.
local function ratios_on()
    local o = front.option
    return front.LAUNCH_RATIO > 0 or o.pull_back > 0 or front.LATE_MINUTE > 0
end

local function leads_on()
    return front.LEAD_LEG > 0
end

local state = nil

local function plan_module()
    return require("plan")
end

-- At a network level, and not turned off by a fault.
function front.active()
    return state ~= nil and not front.disabled and plan_module().active == true
end

-- A fault in a rule turns the rules off for the rest of the match and is
-- printed once; Classic's rules play on.
function front.fault(problem)
    if not front.disabled then
        front.disabled = true
        print("front: turned off: " .. tostring(problem))
    end
end

local function distance2(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

-- On the first turn the seat owns a unit (plan.first), after sight.setup.
function front.setup(game_facts)
    local own, others = sight.starts()
    local map = game_facts ~= nil and game_facts.map or nil
    state = {
        own = own,
        starts = {},
        visited = {},
        stuck = {},
        routes = {},
        legs = {},
        lengths = {},
        left = {},
        nolegs = {},
        route_tick = -1,
        route_used = 0,
        classes = {},
        land = nil,
        width = map ~= nil and (map.world_width or 0) or 0,
        height = map ~= nil and (map.world_height or 0) or 0,
    }
    local span = nil
    for index, spot in ipairs(others or {}) do
        state.starts[index] = {x = spot.x, z = spot.z}
        if own ~= nil then
            local d = math.sqrt(distance2(own.x, own.z, spot.x, spot.z))
            if span == nil or d < span then
                span = d
            end
        end
    end
    state.span = span
    if span ~= nil then
        if front.option.commander_radius > 0 then
            state.commander_radius = math.max(front.COMMANDER_MIN, front.option.commander_radius * span)
        end
        state.defend_radius = math.max(front.DEFEND_MIN, front.DEFEND_SHARE * span)
    else
        state.defend_radius = front.DEFEND_MIN
    end
    front.disabled = false
    front.work_disabled = false
    front.load_work_nets()
end

-- A stand-in state for a test (plan_selftest.lua): starts in world units.
function front.setup_for_test(own, starts, width, height)
    state = nil
    front.setup({map = {world_width = width, world_height = height}})
    state.own = own
    state.starts = {}
    local span = nil
    for index, spot in ipairs(starts) do
        state.starts[index] = {x = spot.x, z = spot.z}
        local d = math.sqrt(distance2(own.x, own.z, spot.x, spot.z))
        if span == nil or d < span then
            span = d
        end
    end
    state.span = span
    state.commander_radius = nil
    if front.option.commander_radius > 0 then
        state.commander_radius = math.max(front.COMMANDER_MIN, front.option.commander_radius * span)
    end
    state.defend_radius = math.max(front.DEFEND_MIN, front.DEFEND_SHARE * span)
    return state
end

function front.state()
    return state
end

local function world_of(unit)
    if unit == nil then
        return nil
    end
    local position = unit.position
    if type(position) ~= "table" then
        return nil
    end
    return squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536, squads.raw_of(position.y)
end

local function raw_point(x, z, y_raw)
    return {x = fixed.raw(math.floor(x * 65536)), y = fixed.raw(y_raw or 0), z = fixed.raw(math.floor(z * 65536))}
end

-- A fighting unit: armed, it moves, and it is no builder or commander, by
-- the enemy picture's own rule (enemy.role_of) on either side.
function front.fighting(type_index)
    if type(type_index) ~= "number" or facts.info[type_index] == nil then
        return false
    end
    return FIGHTING[enemy.role_of(type_index)] == true
end

local function metal_of(type_index)
    return math.max(1, facts.info[type_index].cost_m)
end

-- A type's movement class name, or false for one that flies or names none
-- (it goes anywhere).
local function class_of(type_index)
    local cached = state.classes[type_index]
    if cached ~= nil then
        return cached
    end
    local record = units ~= nil and units[type_index] or nil
    local name = false
    if record ~= nil then
        local flies = record.canfly
        if not (flies ~= nil and flies ~= false and flies ~= 0) then
            local class = record.movementclass
            if type(class) == "string" and class ~= "" then
                name = class
            end
        end
    end
    state.classes[type_index] = name
    return name
end
front.class_of = class_of

-- Whether a unit of `class` at (fx, fz) has a route to (tx, tz) over the
-- map's terrain: true, false, or nil when this turn's routes are spent
-- (asked again on a later run). An error never blocks a place.
local function route_answer(class, fx, fz, tx, tz, tick)
    local cell = front.ROUTE_CELL
    local key = class .. ":" .. (math.floor(tx) // cell) .. ":" .. (math.floor(tz) // cell)
    local known = state.routes[key]
    if known ~= nil then
        return known
    end
    if state.route_tick ~= tick then
        state.route_tick = tick
        state.route_used = 0
    end
    if state.route_used >= front.ROUTES_PER_TURN then
        return nil
    end
    state.route_used = state.route_used + 1
    front.counts.routes = front.counts.routes + 1
    local map = game.map
    local ok, route = pcall(map.route, map, {x = math.floor(fx), z = math.floor(fz)},
        {x = math.floor(tx), z = math.floor(tz)}, class)
    local reached = true
    if ok then
        reached = route ~= nil
    end
    state.routes[key] = reached
    return reached
end

-- Places around a target also asked when the target's own cell has no
-- route (a start on a slope, a unit beside a cliff): a unit sent there
-- stops at the nearest place it reaches.
local AROUND = {{160, 0}, {-160, 0}, {0, 160}, {0, -160}}

-- Whether a unit of `class` at (fx, fz) can get to (tx, tz) or beside it:
-- true, false, or nil while a route is still to be asked; and the place it
-- gets to (the target, or the place beside it that has a route).
local function reaches(class, fx, fz, tx, tz, tick)
    if class == false or class == nil then
        return true, tx, tz
    end
    local answer = route_answer(class, fx, fz, tx, tz, tick)
    if answer ~= false then
        return answer, tx, tz
    end
    local unknown = false
    for _, offset in ipairs(AROUND) do
        local x = tx + offset[1]
        local z = tz + offset[2]
        if x >= 0 and z >= 0 and (state.width <= 0 or x < state.width) and (state.height <= 0 or z < state.height) then
            local near = route_answer(class, fx, fz, x, z, tick)
            if near == true then
                return true, x, z
            elseif near == nil then
                unknown = true
            end
        end
    end
    if unknown then
        return nil, tx, tz
    end
    return false, tx, tz
end
front.reaches = reaches

-- Whether a unit of `class` may stand at (x, z): its cell is open or slow.
local function enterable(class, x, z)
    local map = game.map
    local ok, value = pcall(map.passable, map, class, math.floor(x / 16), math.floor(z / 16))
    return ok and type(value) == "number" and value > 0
end
front.enterable = enterable

-- A squad's finished fighting units: their metal and count, the squad's
-- centre, and for each movement class its metal and one of its units'
-- places (a route starts where a unit stands); `class` is the class that
-- carries the most metal.
local function group_of(me, squad)
    local count = squads.count(me, squad)
    local group = {count = count, fighting = 0, metal = 0, placed = 0, x = 0, z = 0, class = false, classes = {}}
    local by_class = {}
    local sx, sz = 0, 0
    for index = 1, count do
        local unit = me:squad_member(squad, index)
        local x, z = world_of(unit)
        if x ~= nil then
            sx, sz = sx + x, sz + z
            group.placed = group.placed + 1
            local type_index = unit.type_index
            if econ.is_finished(unit) and front.fighting(type_index) then
                local metal = metal_of(type_index)
                group.fighting = group.fighting + 1
                group.metal = group.metal + metal
                local class = class_of(type_index)
                local key = class or ""
                local entry = by_class[key]
                if entry == nil then
                    entry = {key = key, class = class, metal = 0, x = x, z = z, open = false}
                    by_class[key] = entry
                    group.classes[#group.classes + 1] = entry
                end
                entry.metal = entry.metal + metal
                -- A route starts from a unit standing on ground its class
                -- can enter (not one inside a factory's yard).
                if not entry.open and class and enterable(class, x, z) then
                    entry.open = true
                    entry.x, entry.z = x, z
                end
            end
        end
    end
    if group.placed > 0 then
        group.x = sx / group.placed
        group.z = sz / group.placed
    end
    table.sort(group.classes, function(a, b)
        if a.metal ~= b.metal then
            return a.metal > b.metal
        end
        return a.key < b.key
    end)
    -- The class a route is asked for: the heaviest whose unit stands on
    -- ground it can enter (a route from a unit inside a factory's yard or
    -- on a ridge its class cannot cross is none), else the heaviest.
    local best = group.classes[1]
    for _, entry in ipairs(group.classes) do
        if entry.open then
            best = entry
            break
        end
    end
    if best ~= nil then
        group.class = best.class
        group.from_x = best.x
        group.from_z = best.z
    end
    return group
end
front.group_of = group_of

-- The group's fighting metal whose movement class reaches a place, the
-- classes that do (a class whose route is not asked yet counts as one that
-- does), and where the heaviest of them gets to.
local function reaching(group, x, z, tick)
    local metal, set = 0, {}
    local ax, az = nil, nil
    for _, entry in ipairs(group.classes) do
        local answer, px, pz = reaches(entry.class, entry.x, entry.z, x, z, tick)
        if answer ~= false then
            metal = metal + entry.metal
            set[entry.key] = true
            if ax == nil then
                ax, az = px, pz
            end
        end
    end
    return metal, set, ax or x, az or z
end
front.reaching = reaching

-- The enemy's fighting metal the seat remembers within `radius` of a point:
-- finished armed units that move, seen in the last FRESH ticks, and every
-- remembered finished static defence. Commanders are left out.
local function enemy_near(x, z, radius, tick)
    local metal = 0
    local reach = radius * radius
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 and distance2(entry.world_x, entry.world_z, x, z) <= reach then
            local type_index = entry.type
            if facts.info[type_index] ~= nil then
                local role = enemy.role_of(type_index)
                if role == "defence" or (FIGHTING[role] and tick - entry.tick <= front.FRESH) then
                    metal = metal + metal_of(type_index)
                end
            end
        end
    end
    return metal
end
front.enemy_near = enemy_near

-- The fighting metal of the enemy's units not yet seen: the enemy
-- network's projected units of each army role beyond those remembered, at
-- most `unseen_cap` times the remembered ones (UNSEEN_FLOOR for a role none
-- of which is remembered: the network, trained on players' games, projects
-- several times what a computer player fields late in a match), at the
-- remembered units' mean metal (the group's own mean for a role never seen).
-- With `unseen_cap` at 0 the ratios count only what is remembered.
front.UNSEEN_FLOOR = 3

local function unseen_metal(own_mean)
    local picture = plan_module().projection
    if picture == nil or picture.unseen == nil or front.UNSEEN_CAP <= 0 then
        return 0
    end
    local metal = 0
    for _, role in ipairs({"army", "air", "ship"}) do
        local extra = picture.unseen[role] or 0
        if extra > 0 then
            local seen = picture.seen ~= nil and picture.seen[enemy.ROLE_INDEX[role]] or 0
            extra = math.min(extra, front.UNSEEN_CAP * math.max(seen, front.UNSEEN_FLOOR))
            local mean = picture.mean_metal ~= nil and picture.mean_metal[role] or nil
            metal = metal + extra * (mean or own_mean or 0)
        end
    end
    return metal
end
front.unseen_metal = unseen_metal

-- The units not yet seen stand at the enemy's start: a point within NEAR
-- of an enemy start adds them.
local function at_base(x, z, own_mean)
    local reach = front.NEAR * front.NEAR
    for _, spot in ipairs(state.starts) do
        if distance2(spot.x, spot.z, x, z) <= reach then
            return unseen_metal(own_mean)
        end
    end
    return 0
end

front.at_base = at_base

-- The enemy's whole fighting metal: every remembered finished armed unit
-- that moves, and the units not yet seen.
local function enemy_total(own_mean)
    local metal = 0
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 then
            local type_index = entry.type
            if facts.info[type_index] ~= nil and FIGHTING[enemy.role_of(type_index)] then
                metal = metal + metal_of(type_index)
            end
        end
    end
    return metal + unseen_metal(own_mean)
end
front.enemy_total = enemy_total

-- The group's fighting metal and classes that reach a place; a group with
-- no fighting unit reaches everywhere (it has no class to ask about).
local function reach_of_group(group, x, z, tick)
    if #group.classes == 0 then
        return math.max(group.metal, 1), true, x, z
    end
    return reaching(group, x, z, tick)
end

-- The nearest enemy in sight of the group's centre (Classic's centre, in
-- 16.16 counts), not submerged under Classic's skip-submerged rule (but for
-- the navy), as Classic's; with the leads on, also not a flier and one some
-- of the group's classes reach. The handle, its place in world units, and
-- the reaching metal and classes (the whole group's with the leads off);
-- nil when none.
local function seen_target(seat, task, group, tick, cx, cz)
    local skip_submerged = false
    if type(seat.rules) == "table" and seat.rules.nearest_enemy == "skip-submerged" then
        skip_submerged = task.source ~= NAVY
    end
    local skip_fliers = leads_on()
    -- Classic's search asks for one enemy, or eight to pass over the
    -- submerged; the same count keeps the same answer.
    local limit = (skip_submerged or skip_fliers) and front.SEEN_TARGETS or 1
    local set, handles = brain.unit_set({
        who = "enemies",
        fields = {"air", "x", "z"},
        limit = limit,
        near = {x = fixed.raw(cx), y = 0, z = fixed.raw(cz)},
    })
    if set == nil or handles == nil then
        return nil
    end
    local sea = game.map ~= nil and (game.map.sea_level or 0) or 0
    for row = 1, #handles do
        local handle = handles[row]
        local air = set:get(row):raw() > 0
        local x = set:get(limit + row):raw() / 65536 * state.width
        local z = set:get(2 * limit + row):raw() / 65536 * state.height
        local submerged = false
        if skip_submerged and not air then
            local height = handle.y
            if height ~= nil then
                submerged = sight.number_of(height) < sea - SUBMERGED_DEPTH
            end
        end
        if not submerged and not skip_fliers then
            return handle, x, z, math.max(group.metal, 1), true
        end
        if not submerged and not air then
            local metal, classes = reach_of_group(group, x, z, tick)
            if metal > 0 then
                return handle, x, z, metal, classes
            end
            front.counts.unreachable = front.counts.unreachable + 1
        end
    end
    return nil
end

-- The freshest remembered enemy commander the group can strike, as a lead, or nil.
local function commander_lead(group, tick)
    if not front.COMMANDER_LEAD_ON then
        return nil
    end
    local best, best_id = nil, nil
    for id, entry in pairs(sight.memory) do
        local info = facts.info[entry.type or 0]
        if info ~= nil and info.is_commander and tick - (entry.tick or -math.huge) <= front.COMMANDER_FRESH
            and (best == nil or entry.tick > best.tick) then
            best, best_id = entry, id
        end
    end
    if best == nil then
        return nil
    end
    -- The lead has a key, as every other lead does, and a commander the group failed to close on is passed over
    -- for STUCK_TICKS (track). With none, round 30's leads (LEAD_LEG) handed track a nil key: after STUCK_RUNS runs
    -- short of the commander the front faulted ("table index is nil") and stayed off for the rest of the match, so
    -- no group went for the commander or all in again (Warden 1.2's first releases; found by trials in one mod).
    local key = "c" .. tostring(best_id)
    local until_tick = state.stuck[key]
    if until_tick ~= nil and tick < until_tick then
        return nil
    end
    local x, z = math.floor(best.world_x), math.floor(best.world_z)
    local metal, classes = reach_of_group(group, x, z, tick)
    if metal < front.COMMANDER_STRIKE * math.max(1, facts.info[best.type].cost_m) then
        return nil
    end
    front.counts.commander_leads = front.counts.commander_leads + 1
    return {x = x, z = z, key = key, metal = metal, classes = classes}
end

-- Classic's lead with the leads off (sight.nearest_lead): the nearest
-- remembered place (the newest of equals), else the nearest other start,
-- passing over one no unit of the group reaches while another is reachable;
-- when none is, Classic's own. The place in world units and its reaching
-- metal and classes, or nil when nothing is known.
local function classic_lead(group, cx, cz, tick)
    local x, z = cx / 65536, cz / 65536
    local places = {}
    for id, entry in pairs(sight.memory) do
        places[#places + 1] = {id = id, x = entry.world_x, z = entry.world_z, tick = entry.tick,
            d = distance2(entry.world_x, entry.world_z, x, z)}
    end
    table.sort(places, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        if a.tick ~= b.tick then
            return a.tick > b.tick
        end
        return a.id < b.id
    end)
    for at, place in ipairs(places) do
        if at > front.PLACES then
            break
        end
        local px, pz = math.floor(place.x), math.floor(place.z)
        local metal, classes = reach_of_group(group, px, pz, tick)
        if metal > 0 then
            return {x = px, z = pz, metal = metal, classes = classes}
        end
        front.counts.unreachable = front.counts.unreachable + 1
    end
    local starts = {}
    for index, spot in ipairs(state.starts) do
        starts[#starts + 1] = {index = index, x = spot.x, z = spot.z, d = distance2(spot.x, spot.z, x, z)}
    end
    table.sort(starts, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.index < b.index
    end)
    for _, spot in ipairs(starts) do
        local metal, classes = reach_of_group(group, spot.x, spot.z, tick)
        if metal > 0 then
            return {x = spot.x, z = spot.z, metal = metal, classes = classes}
        end
        front.counts.unreachable = front.counts.unreachable + 1
    end
    -- Nothing reachable: Classic's own lead, so the group goes as near as it
    -- can, as 0.4's did.
    local classic = places[1] or starts[1]
    if classic == nil then
        return nil
    end
    front.counts.nowhere = front.counts.nowhere + 1
    return {x = places[1] and math.floor(classic.x) or classic.x, z = places[1] and math.floor(classic.z) or classic.z,
        metal = math.max(group.metal, 1), classes = true}
end

local function stuck(key, tick)
    local until_tick = state.stuck[key]
    if until_tick == nil then
        return false
    end
    if tick >= until_tick then
        state.stuck[key] = nil
        return false
    end
    return true
end

-- Where a group with no enemy in sight heads, in world units, the place's
-- key, and the reaching metal and classes: the nearest enemy start it has
-- not stood at, else the nearest remembered place (not a flier's), each
-- one some of the group's classes reach and the group has not failed to
-- close on. Standing at a place forgets what was remembered around it, and
-- marks a start stood at; once every start has been stood at and nothing
-- is left to go to, the starts open again. Nil when nothing qualifies: the
-- group then stays home.
local function lead_for(group, tick)
    local forgot = sight.forget_near(group.x, group.z, front.VISIT, tick - front.GUARD_EVERY)
    front.counts.forgotten = front.counts.forgotten + forgot
    local visit = front.VISIT * front.VISIT
    for index, spot in ipairs(state.starts) do
        if distance2(spot.x, spot.z, group.x, group.z) <= visit then
            state.visited[index] = tick
        end
    end
    for pass = 1, 2 do
        local best = nil
        for index, spot in ipairs(state.starts) do
            local key = "s" .. index
            if state.visited[index] == nil and not stuck(key, tick) then
                local d = distance2(spot.x, spot.z, group.x, group.z)
                if best == nil or d < best.d then
                    local metal, classes, ax, az = reaching(group, spot.x, spot.z, tick)
                    if metal > 0 then
                        best = {x = spot.x, z = spot.z, key = key, d = d, metal = metal, classes = classes, ax = ax, az = az}
                    end
                end
            end
        end
        if best ~= nil then
            front.counts.starts = front.counts.starts + 1
            return best
        end
        -- The remembered places nearest first (ties by id), asked in turn
        -- until one qualifies, so a match's thousand remembered units cost
        -- one sort and a few routes, not a route each.
        local places = {}
        for id, entry in pairs(sight.memory) do
            local type_index = entry.type
            if facts.info[type_index] ~= nil and enemy.role_of(type_index) ~= "air" then
                places[#places + 1] = {id = id, entry = entry, d = distance2(entry.world_x, entry.world_z, group.x, group.z)}
            end
        end
        table.sort(places, function(a, b)
            if a.d ~= b.d then
                return a.d < b.d
            end
            return a.id < b.id
        end)
        for at, place in ipairs(places) do
            if at > front.PLACES then
                break
            end
            local key = "u" .. tostring(place.id)
            if not stuck(key, tick) then
                local entry = place.entry
                local metal, classes, ax, az = reaching(group, entry.world_x, entry.world_z, tick)
                if metal > 0 then
                    best = {x = entry.world_x, z = entry.world_z, key = key, d = place.d, id = place.id, metal = metal,
                        classes = classes, ax = ax, az = az}
                    break
                end
            end
        end
        if best ~= nil then
            front.counts.places = front.counts.places + 1
            return best
        end
        -- Every start stood at and nothing left to go to: the starts open
        -- again, once.
        local all = #state.starts > 0
        for index = 1, #state.starts do
            if state.visited[index] == nil then
                all = false
            end
        end
        if not all then
            return nil
        end
        state.visited = {}
    end
    return nil
end
front.lead_for = lead_for
front.classic_lead = classic_lead

-- While attacking toward a lead: a group that has not closed on it by
-- STUCK_CLOSER in STUCK_RUNS runs passes it over for STUCK_TICKS.
local function track(task, key, distance, tick)
    if task.lead_key ~= key then
        task.lead_key = key
        task.lead_best = distance
        task.lead_runs = 0
        return
    end
    if distance < task.lead_best - front.STUCK_CLOSER then
        task.lead_best = distance
        task.lead_runs = 0
        return
    end
    task.lead_runs = task.lead_runs + 1
    if task.lead_runs >= front.STUCK_RUNS then
        state.stuck[key] = tick + front.STUCK_TICKS
        front.counts.stuck = front.counts.stuck + 1
        task.lead_key = nil
    end
end

-- A long route is walked a leg at a time (with LEAD_LEG): the unit's own
-- path search heads straight for a far place and stops in a dead end (on
-- The Pass the tanks stood beside the pass for 80 game minutes, though the
-- terrain has a route along the map's edge). The group patrols to the first
-- turn of the map's route that lies LEAD_LEG world units or more along it
-- from where the heaviest class's unit stands, or to the place itself when
-- the route is shorter or this turn's routes are spent. The route is asked
-- again from each new ROUTE_FROM cell the unit reaches.
front.ROUTE_FROM = 256

local function waypoint(group, tx, tz, tick, leg_length)
    -- The route's length from where the group is (when asked), for the
    -- work's measure of closing on a place along the route.
    front.leg_left = nil
    front.leg_none = false
    local class = group.class
    if class == false or class == nil or group.from_x == nil then
        return tx, tz
    end
    local from = front.ROUTE_FROM
    local cell = front.ROUTE_CELL
    local leg = leg_length or front.LEAD_LEG
    local key = class .. ":" .. (math.floor(group.from_x) // from) .. ":" .. (math.floor(group.from_z) // from)
        .. ">" .. (math.floor(tx) // cell) .. ":" .. (math.floor(tz) // cell) .. ":" .. leg
    local legs = state.legs[key]
    if legs == nil then
        if state.route_tick ~= tick then
            state.route_tick = tick
            state.route_used = 0
        end
        -- The work's legs may ask one route beyond the turn's, so a leg is
        -- not starved by the checks of the same turn.
        if state.route_used >= front.ROUTES_PER_TURN + (leg_length ~= nil and 1 or 0) then
            return tx, tz
        end
        state.route_used = state.route_used + 1
        front.counts.routes = front.counts.routes + 1
        local map = game.map
        local ok, route = pcall(map.route, map, {x = math.floor(group.from_x), z = math.floor(group.from_z)},
            {x = math.floor(tx), z = math.floor(tz)}, class, {points = true})
        legs = false
        if ok and type(route) == "table" and type(route.length) == "number" then
            state.lengths[key] = route.length
        end
        if ok and route == nil then
            -- No route from where the group stands to the place for its
            -- class: the place is cut off, whatever an earlier look from
            -- somewhere else said (the answers are kept by destination).
            state.nolegs[key] = true
            state.routes[class .. ":" .. (math.floor(tx) // cell) .. ":" .. (math.floor(tz) // cell)] = false
        end
        if ok and type(route) == "table" and type(route.points) == "table" then
            local px, pz = group.from_x, group.from_z
            local along = 0
            for _, point in ipairs(route.points) do
                local x, z = point.x, point.z
                if type(x) == "number" and type(z) == "number" then
                    along = along + math.sqrt(distance2(x, z, px, pz))
                    px, pz = x, z
                    if along >= leg then
                        legs = {x = x, z = z}
                        break
                    end
                end
            end
        end
        state.legs[key] = legs
        if front.TRACE then
            local text = {}
            if ok and type(route) == "table" then
                text[1] = "length " .. tostring(route.length) .. " points " .. tostring(route.points and #route.points)
                for at, point in ipairs(route.points or {}) do
                    if at <= 12 then
                        text[#text + 1] = tostring(point.x) .. "," .. tostring(point.z)
                    end
                end
            else
                text[1] = "none " .. tostring(route)
            end
            print(string.format("front: leg %s from %.0f,%.0f to %.0f,%.0f: %s -> %s", class, group.from_x, group.from_z, tx, tz,
                table.concat(text, " "), legs and string.format("%.0f,%.0f", legs.x, legs.z) or "place"))
        end
    end
    front.leg_left = state.lengths[key]
    front.leg_none = state.nolegs[key] == true
    if legs == false then
        return tx, tz
    end
    return legs.x, legs.z
end
front.waypoint = waypoint

local function home_of(me)
    local home = squads.home(me)
    if home == nil then
        return nil
    end
    return squads.raw_of(home.x) / 65536, squads.raw_of(home.z) / 65536
end

local function trace_decision(tick, what, group, own, near, total, launched, attack)
    if not front.TRACE then
        return
    end
    local picture = plan_module().projection
    local parts = {}
    if picture ~= nil and picture.counts ~= nil then
        for _, role in ipairs({"army", "air", "ship", "defence"}) do
            local at = enemy.ROLE_INDEX[role]
            parts[#parts + 1] = string.format("%s %.1f/%d", role, picture.counts[at] or 0, picture.seen[at] or 0)
        end
    end
    print(string.format("front: tick %d %s centre %.0f,%.0f launched %s own %.0f/%.0f near %.0f total %.0f attack %s %s",
        tick, what, group.x, group.z, tostring(launched), own, group.metal, near, total, tostring(attack),
        table.concat(parts, " ")))
end

-- The launch and pull-back rule on numbers alone: `own` is the group's
-- fighting metal that reaches the target, `near` the enemy's there (with
-- `unseen_cap`, the units not yet seen added at its start), `total` the
-- enemy's whole, `lead` whether no enemy is in sight, `wave` whether the
-- group holds Classic's launch size, and `late` whether the match is past
-- LATE_MINUTE. With every option off it is Classic's rule: a launched
-- group keeps attacking, and one at home launches at the launch size.
-- `pull_back` brings a launched group home below that many times near, and
-- keeps one outweighed near its target from launching at the launch size.
-- Late, a group that leads (own at least the whole and near) launches at
-- any size. `LAUNCH_RATIO` launches before the launch size against a force
-- the group knows of: that many times near, and toward a lead that many
-- times the whole as well; with nothing known there it waits for the size.
function front.rule(own, near, total, launched, lead, wave, late)
    local o = front.option
    if launched then
        return o.pull_back <= 0 or own >= o.pull_back * near
    end
    if wave and (o.pull_back <= 0 or own >= o.pull_back * near) then
        return true
    end
    if late and own >= total and own >= near then
        return true
    end
    if front.LAUNCH_RATIO > 0 then
        if lead then
            return total > 0 and own >= front.LAUNCH_RATIO * total and own >= front.LAUNCH_RATIO * near
        end
        return near > 0 and own >= front.LAUNCH_RATIO * near
    end
    return false
end

-- The enemy's metal for the rule at a target place: what is remembered
-- there and, for a group at home, the units not yet seen when the place is
-- an enemy start; a launched group counts what is around itself too.
local function near_for(group, x, z, launched, mean, tick)
    if launched then
        return math.max(enemy_near(x, z, front.NEAR, tick), enemy_near(group.x, group.z, front.NEAR, tick))
    end
    return enemy_near(x, z, front.NEAR, tick) + at_base(x, z, mean)
end

-- R12's rules (defend.lua) for one group, when the option `defence` turns
-- them on: after a wave breaks the group strikes the enemy's economy (a
-- place it patrols to, why "punish"); while the first wave is due a group
-- at home holds there and fights only an enemy in sight near the base. Nil
-- leaves the group to the rules below, as it does a group already out.
local function defend_decide(group, enough, launched, target, tx, tz, who, tick)
    if defend.punishing(tick) then
        local place = defend.punish_target(group, function(x, z)
            return (reach_of_group(group, x, z, tick))
        end)
        if place ~= nil then
            return {enough, place, "punish", true}
        end
    end
    if not launched and defend.holding(tick) then
        if target ~= nil and defend.near_base(tx, tz) then
            return {true, target, "defend", who}
        end
        return {false}
    end
    return nil
end

-- R13's rules (finish.lua) for one group, when the option `finish` turns
-- them on: a group that is ahead (or, from the option's minute, any group)
-- goes for the enemy commander, with the units whose class reaches it.
-- Nil leaves the group to the rules below.
local function finish_decide(group, squad, enough, launched, mean, tick, in_sight)
    local tools = {
        classes = #group.classes,
        in_sight = in_sight,
        reaches = function(x, z)
            return reach_of_group(group, x, z, tick)
        end,
        near = function(x, z)
            return enemy_near(x, z, front.NEAR, tick)
        end,
        total = function()
            return enemy_total(mean)
        end,
    }
    return finish.decide(group, squad, enough, launched, tick, state.starts, tools)
end

-- The rule for one strike group with `count` members. Returns attack (true
-- or false); the target, a unit handle, a place {x, z} in world units, or
-- nil when the group reaches nothing it knows of (strike.lua sends it
-- home); why
-- ("defend", "seen", "lead", "punish", "finish", or nil); and who goes: the classes
-- that reach the target with the leads on, else true (the whole squad, as
-- Classic).
function front.decide(seat, task, count)
    local me = seat.me
    local tick = me.tick or 0
    local o = front.option
    local group = group_of(me, task.squad)
    local mean = group.fighting > 0 and group.metal / group.fighting or 0
    local launched = task.attacking ~= 0
    -- R43 round 10: a launched group stays out down to STAY_SHARE of its minimum, and from the finishing
    -- option's all-in minute to its last unit. Before, it came home as soon as it was back at its minimum:
    -- round 9's laptop games launched 17 to 71 times and came home every time but once, so the army never
    -- arrived (draws: 0 to 9% of our fighters forward at the end).
    local least = task.min_size or 0
    local massing = false
    do
        local placement = require("placement")
        massing = front.MASS_ON
            and ((placement.pressure_now or 0) >= front.MASS_PRESSURE or (finish.on() and finish.allin(tick)))
    end
    if launched then
        least = math.floor(least * front.STAY_SHARE)
        if finish.on() and finish.allin(tick) then
            least = 0
        end
    end
    local enough = count > least
    local spent = launched and (task.launch_count or 0) > 0 and count <= front.REGROUP_SHARE * task.launch_count
        and tick - (task.launch_tick or tick) >= front.REGROUP_AFTER
    if spent and massing and task.source ~= nil and squads.count(me, task.source) >= count then
        enough = false
        front.counts_regrouped = front.counts_regrouped + 1
    end
    local wave_size = task.launch or 0
    if not launched then
        local placement = require("placement")
        if massing then
            local army = placement.scan(me, tick).army or 0
            local mass = math.ceil(front.MASS_SHARE * army)
            if mass > wave_size then
                wave_size = mass
                front.counts_massed = front.counts_massed + 1
            end
        end
    end
    local wave = count >= wave_size
    local late = front.LATE_MINUTE > 0 and tick >= front.LATE_MINUTE * MINUTE
    local land = task.squad == LAND_STRIKE
    local rules = ratios_on()
    local leads = leads_on()
    local centre = squads.centroid(me, task.squad) or {x = 0, y = 0, z = 0}
    local cx, cz = squads.raw_of(centre.x), squads.raw_of(centre.z)
    local target, tx, tz, own, classes = seen_target(seat, task, group, tick, cx, cz)
    -- R43 round 10 (measurement): why a launched group's decision turned to no.
    local function why_not(reason)
        if launched then
            front.no_reasons[reason] = (front.no_reasons[reason] or 0) + 1
        end
    end
    if defend.on() then
        local verdict = defend_decide(group, enough, launched, target, tx, tz, leads and classes or true, tick)
        if verdict ~= nil then
            if not verdict[1] then why_not("defend") end
            return verdict[1], verdict[2], verdict[3], verdict[4]
        end
    end
    -- R43 round 15: a group at home goes for the finish only as a full wave (the massed one when it applies).
    if finish.on() and (launched or wave) then
        local ok, verdict = pcall(finish_decide, group, task.squad, enough, launched, mean, tick, target ~= nil)
        if not ok then
            finish.fault(verdict)
        elseif verdict ~= nil then
            if not verdict[1] then why_not("finish") end
            return verdict[1], verdict[2], verdict[3], verdict[4]
        end
    end
    if target ~= nil then
        local who = leads and classes or true
        if front.LAUNCH_RATIO > 0 then
            local home_x, home_z = home_of(me)
            if home_x ~= nil and distance2(tx, tz, home_x, home_z) <= state.defend_radius * state.defend_radius then
                if land then
                    trace_decision(tick, "defend", group, own, 0, 0, launched, true)
                end
                return true, target, "defend", who
            end
        end
        local attack = enough and (launched or wave)
        if rules then
            local near = near_for(group, tx, tz, launched, mean, tick)
            local total = (late or front.LAUNCH_RATIO > 0) and enemy_total(mean) or 0
            attack = enough and front.rule(own, near, total, launched, false, wave, late)
            if land then
                front.last = {own = own, near = near, total = total}
                trace_decision(tick, "seen", group, own, near, total, launched, attack)
            end
        end
        if not attack then why_not(enough and "seen_rule" or "small") end
        return attack, target, "seen", who
    end
    local lead = commander_lead(group, tick)
    if lead == nil and leads then
        lead = lead_for(group, tick)
    elseif lead == nil then
        lead = classic_lead(group, cx, cz, tick)
    end
    local attack = enough and (launched or wave)
    if rules then
        local total = enemy_total(mean)
        if lead == nil then
            attack = false
            if land then
                front.last = {own = 0, near = 0, total = total}
                trace_decision(tick, "no lead", group, 0, 0, total, launched, false)
            end
        else
            local near = near_for(group, lead.x, lead.z, launched, mean, tick)
            attack = enough and front.rule(lead.metal, near, total, launched, true, wave, late)
            if land then
                front.last = {own = lead.metal, near = near, total = total}
                trace_decision(tick, "lead " .. tostring(lead.key) .. string.format(" %.0f,%.0f", lead.x, lead.z), group,
                    lead.metal, near, total, launched, attack)
            end
        end
    end
    if lead == nil then
        -- Nowhere the group's units reach: strike.lua sends it home.
        why_not("no_lead")
        return attack, nil, nil, nil
    end
    if not leads then
        return attack, {x = lead.x, z = lead.z}, "lead", true
    end
    if attack then
        track(task, lead.key, math.sqrt(distance2(lead.x, lead.z, group.x, group.z)), tick)
        local wx, wz = waypoint(group, lead.ax or lead.x, lead.az or lead.z, tick)
        return true, {x = wx, z = wz}, "lead", lead.classes
    end
    why_not(enough and "lead_rule" or "small")
    return false, nil, nil, nil
end

-- Gives the squad its order: to attack the target (a handle) or to patrol
-- to the place (a lead, a punishing group's or a finishing group's target).
-- With `who` true the whole squad goes, as Classic's
-- squads.order gives it; otherwise each member whose movement class is in
-- `who` goes and the others move home. Members the army network ordered
-- lately are left to it (plan.claimed).
function front.order(me, squad, target, why, who)
    local place = nil
    if why == "lead" or why == "punish" or (why == "finish" and type(target) == "table") then
        place = front.point(target)
    end
    if who == true then
        if place ~= nil then
            squads.order(me, squad, "patrol", false, nil, place)
        else
            squads.order(me, squad, "attack", false, target, nil)
        end
        return
    end
    local plan = plan_module()
    local tick = me.tick or 0
    local home = squads.home(me)
    local home_point = home ~= nil and squads.fixed_point(home) or nil
    local count = squads.count(me, squad)
    local members = {}
    for index = 1, count do
        members[#members + 1] = me:squad_member(squad, index)
    end
    for _, unit in ipairs(members) do
        if unit ~= nil and (unit.type_index or 0) ~= 0 and not plan.claimed(unit, tick) then
            local key = class_of(unit.type_index) or ""
            if type(who) == "table" and who[key] then
                if place ~= nil then
                    unit:patrol(place, false)
                else
                    unit:attack(target)
                end
            elseif home_point ~= nil then
                unit:move(home_point, false)
            end
        end
    end
end

-- The two strike groups join: on a map whose starts meet by land for the
-- land army's heaviest movement class, every unit of the navy's squads
-- that needs no water and does not fly joins the land army. Returns how
-- many joined this call.
function front.join(seat, tick)
    if state.land == false or #state.starts == 0 or state.own == nil then
        return 0
    end
    local me = seat.me
    if state.land == nil then
        local group = group_of(me, LAND_STRIKE)
        if not group.class then
            group = group_of(me, LAND_ARMY)
        end
        if not group.class then
            return 0
        end
        local nearest, nearest_d = nil, nil
        for _, spot in ipairs(state.starts) do
            local d = distance2(spot.x, spot.z, state.own.x, state.own.z)
            if nearest_d == nil or d < nearest_d then
                nearest, nearest_d = spot, d
            end
        end
        local meets = reaches(group.class, group.from_x, group.from_z, nearest.x, nearest.z, tick)
        if meets == nil then
            return 0
        end
        state.land = meets
        if not meets then
            return 0
        end
    end
    local moved = 0
    for _, squad in ipairs({NAVY_STRIKE, NAVY}) do
        local joining = {}
        for index = 1, squads.count(me, squad) do
            local unit = me:squad_member(squad, index)
            local info = unit ~= nil and facts.info[unit.type_index or 0] or nil
            if info ~= nil and (info.values.min_water_depth or 0) <= 0 and (info.values.canfly or 0) == 0 then
                joining[#joining + 1] = unit
            end
        end
        for _, unit in ipairs(joining) do
            me:assign(unit, LAND_ARMY)
            moved = moved + 1
        end
    end
    front.counts.joined = front.counts.joined + moved
    return moved
end

-- The commander's rules ------------------------------------------------------

-- The longest reach of a type's firing weapons, in world units.
local function reach_of(info)
    local reach = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots[slot]
        if values ~= nil and (values[1] or 0) > 0 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
            reach = math.max(reach, values[1])
        end
    end
    return reach
end

-- The remembered enemy whose reach (plus COMMANDER_MARGIN) covers a point
-- deepest: a finished static defence, or a commander seen in the last
-- FRESH ticks, whose weapons reach at most THREAT_REACH. The entry and how
-- far inside its reach the point is, or nil.
local function threat_at(x, z, tick)
    local worst, worst_gap, worst_id = nil, nil, nil
    for id, entry in pairs(sight.memory) do
        local type_index = entry.type
        local info = facts.info[type_index]
        if info ~= nil then
            local role = enemy.role_of(type_index)
            local counts = (role == "defence" and (entry.build or 0) >= 0.999)
                or (role == "commander" and tick - entry.tick <= front.FRESH)
            local weapon_reach = counts and reach_of(info) or 0
            if counts and weapon_reach > 0 and weapon_reach <= front.THREAT_REACH then
                local reach = weapon_reach + front.COMMANDER_MARGIN
                local gap = reach - math.sqrt(distance2(x, z, entry.world_x, entry.world_z))
                if gap > 0 and (worst_gap == nil or gap > worst_gap or (gap == worst_gap and id < worst_id)) then
                    worst, worst_gap, worst_id = entry, gap, id
                end
            end
        end
    end
    return worst, worst_gap
end
front.threat_at = threat_at

local function is_commander(unit)
    local info = unit ~= nil and facts.info[unit.type_index or 0] or nil
    return info ~= nil and info.is_commander
end
front.is_commander = is_commander

-- Where a commander's build search is centred, in 16.16 counts: its own
-- place, pulled within the commander's radius of its start.
function front.commander_origin(builder_at)
    if state == nil or state.own == nil or state.commander_radius == nil then
        return builder_at
    end
    local x = builder_at.x / 65536
    local z = builder_at.z / 65536
    local d = math.sqrt(distance2(x, z, state.own.x, state.own.z))
    if d <= state.commander_radius then
        return builder_at
    end
    local scale = state.commander_radius / d
    return {
        x = math.floor((state.own.x + (x - state.own.x) * scale) * 65536),
        y = builder_at.y,
        z = math.floor((state.own.z + (z - state.own.z) * scale) * 65536),
    }
end

-- Whether a commander may build at a site (16.16 counts): within its
-- radius of the start (with the margin) and out of every remembered
-- threat's reach.
function front.commander_site_ok(site, tick)
    if state == nil or state.own == nil or state.commander_radius == nil then
        return true
    end
    local x = site.x / 65536
    local z = site.z / 65536
    local limit = state.commander_radius + front.COMMANDER_MARGIN
    if distance2(x, z, state.own.x, state.own.z) > limit * limit then
        front.counts.sites = front.counts.sites + 1
        return false
    end
    if threat_at(x, z, tick) ~= nil then
        front.counts.sites = front.counts.sites + 1
        return false
    end
    return true
end

local function clamp_to_map(x, z)
    local margin = 32
    if state.width > 2 * margin then
        x = math.max(margin, math.min(state.width - margin, x))
    end
    if state.height > 2 * margin then
        z = math.max(margin, math.min(state.height - margin, z))
    end
    return x, z
end

-- R43 round 23 (decision 95): a commander that backs away from a threat leans home, as tactics.lua's flee
-- does since round 9. Straight away from a threat on its home side, step after step, took one mod's
-- commander 38 steps and 4,500 world units out into the enemy's base, where it died. The way out is away
-- from the threat plus BACK_HOME_PULL times the way home; when that would walk into the threat, it goes
-- sideways, on home's side. 0 backs straight away (round 22's play).
front.BACK_HOME_PULL = 1

local function back_homeward(x, z, ux, uz)
    if front.BACK_HOME_PULL <= 0 or state.own == nil then
        return ux, uz
    end
    local hx, hz = state.own.x - x, state.own.z - z
    local hd = math.sqrt(hx * hx + hz * hz)
    if hd < 1 then
        return ux, uz
    end
    hx, hz = hx / hd, hz / hd
    local bx, bz = ux + front.BACK_HOME_PULL * hx, uz + front.BACK_HOME_PULL * hz
    local bd = math.sqrt(bx * bx + bz * bz)
    if bd < 1e-6 or (bx * ux + bz * uz) / bd < 0 then
        bx, bz = -uz, ux
        if bx * hx + bz * hz < 0 then
            bx, bz = uz, -ux
        end
        return bx, bz
    end
    return bx / bd, bz / bd
end

-- Where a commander at (x, z) backs away to from a threat, or returns to
-- when it stands idle beyond its radius: a place in world units, or nil.
function front.commander_move(x, z, idle, tick)
    if state == nil or state.commander_radius == nil then
        return nil
    end
    local threat, gap = threat_at(x, z, tick)
    if threat ~= nil then
        local dx = x - threat.world_x
        local dz = z - threat.world_z
        local d = math.sqrt(dx * dx + dz * dz)
        if d < 1 and state.own ~= nil then
            dx = state.own.x - x
            dz = state.own.z - z
            d = math.sqrt(dx * dx + dz * dz)
        end
        if d < 1 then
            return nil
        end
        local step = gap + front.COMMANDER_STEP
        local ux, uz = back_homeward(x, z, dx / d, dz / d)
        local tx, tz = clamp_to_map(x + ux * step, z + uz * step)
        if front.TRACE and front.counts.backed % 200 == 0 then
            print(string.format("front: commander at %.0f,%.0f backs from type %d at %.0f,%.0f reach %.0f gap %.0f to %.0f,%.0f",
                x, z, threat.type, threat.world_x, threat.world_z, reach_of(facts.info[threat.type]), gap, tx, tz))
        end
        return tx, tz, "back"
    end
    if idle and state.own ~= nil and state.commander_radius ~= nil then
        local d = math.sqrt(distance2(x, z, state.own.x, state.own.z))
        if d > state.commander_radius then
            local scale = 0.75 * state.commander_radius / d
            return state.own.x + (x - state.own.x) * scale, state.own.z + (z - state.own.z) * scale, "return"
        end
    end
    return nil
end

-- Every GUARD_EVERY ticks: each commander inside a remembered threat's
-- reach backs away, and one idle beyond its radius walks back inside it.
function front.guard(me, tick)
    if state == nil or state.commander_radius == nil or stagger.of(tick) % front.GUARD_EVERY ~= front.GUARD_PHASE then
        return
    end
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        if is_commander(unit) then
            local x, z, y_raw = world_of(unit)
            if x ~= nil then
                local present, _, idle = unit:head_order()
                local tx, tz, why = front.commander_move(x, z, present == nil or idle == true, tick)
                if tx ~= nil then
                    unit:move(raw_point(tx, tz, y_raw), false)
                    if why == "back" then
                        front.counts.backed = front.counts.backed + 1
                    else
                        front.counts.returned = front.counts.returned + 1
                    end
                end
            end
        end
    end
end

-- A place in world units as an order's point.
function front.point(place)
    return raw_point(place.x, place.z, 0)
end

-- The army at work (R24) -----------------------------------------------------
--
-- README.md, "The army at work". The option `work`, each value adding one:
--
--   classic  Classic's rules and the options above
--   go       a strike group at home that stands (half its fighting units or
--            more moved less than WORK.STAND_MOVE since the last run) also
--            launches when a draw from the network `work_go` comes up: the
--            chance a strong player's standing group of these numbers moves
--            out within the next WORK.STEP ticks
--   aim      a launched group with no enemy in sight (where Classic's would
--            follow a lead) heads where the network `work_aim` puts a
--            strong player's group that goes: one of up to WORK.ROWS places
--            (the nearest enemy starts, home, the seat's other group, a step
--            toward the enemy start, that step turned WORK.FLANK_TURN degrees
--            either way around the start, and cells of remembered enemies),
--            drawn from the softmax of its scores among those its units
--            reach; it keeps that place while it moves, and once it stands
--            the go draw sends it on to a new one
--   split    while its strike group is out, each new batch of the waiting
--            squad draws its place from the aim: one that opens a second
--            front beside the strike group (R15's measure) sends the squad
--            there as a group of its own; any other keeps Classic's rally
--
-- Every number is read from what the seat has seen (sight.memory, the
-- starts), its own units' numbers and the map's size; none names a unit, a
-- mod or a map. train/skills/work/work/features.py makes the same numbers
-- from the archive's recordings, and its tests check that the two agree.
-- Without the two networks (the committed package carries none) every value
-- plays as `classic`. A fault here turns the work off for the rest of the
-- match, printed once, and the rules above play on.

local WORK = {
    STEP = 300,
    GROUP = 3,
    STAND_MOVE = 64,
    NEAR = 640,
    GROUP_NEAR = 1280,
    FRESH = 900,
    SIDE_NEAR = 400,
    CELL = 640,
    LEG = 800,
    CELLS = 9,
    NEAREST_CELLS = 4,
    STARTS = 2,
    ROWS = 16,
    FORWARD = 0.2,
    FLANK_TURN = 50,
    FLANK_LEAST = 0.35,
    EDGE = 64,
    STOOD_CAP = 20,
    MINUTE = 1800,
}
front.WORK_SET = WORK
front.GO_NAMES = {
    "minute", "group_metal", "group_count", "group_speed", "group_reach", "group_hover", "group_ship",
    "group_share", "own_metal", "from_home", "to_enemy", "enemy_fight", "enemy_defence", "enemy_economy",
    "enemy_near", "nearest_enemy", "other_out", "other_out_metal", "odds", "span", "stood",
}
front.ROW_NAMES = {
    "is_start", "is_home", "is_join", "is_cell", "is_forward", "is_flank", "distance", "from_home", "to_enemy", "side",
    "fight_near", "defence_near", "economy_near", "soft_near", "odds", "age", "apart_out", "near_out", "other_out",
    "minute", "group_metal", "own_metal", "enemy_fight",
}
front.work_counts = {draws = 0, goes = 0, launches = 0, aims = 0, fronts = 0, joins = 0, gathered = 0}
front.work_disabled = false
local work_nets = {}
local WORK_SQUADS = {LAND_STRIKE, LAND_ARMY, NAVY_STRIKE, NAVY}

function front.work_value()
    if front.work_disabled then
        return "off"
    end
    return front.option.work or "classic"
end

-- The work level that plays: the option's (`go` needs `work_go`; `aim` and
-- `split` both, and a package without them raises, load_work_nets). Level 0
-- is the option at `classic`, a seat with no state, or after a fault.
function front.work_level()
    if front.work_disabled or not front.active() or state.own == nil or #state.starts == 0 then
        return 0
    end
    local level = front.WORK_LEVEL[front.option.work] or 0
    if level >= 1 and work_nets.go == nil then
        required.fail("network", "work_go")
    end
    if level >= 2 and work_nets.aim == nil then
        required.fail("network", "work_aim")
    end
    return level
end

-- The networks, looked up once a match (front.setup). The option's value
-- needs `work_go` from `go` up and `work_aim` from `aim` up; the seat is not
-- started without them (required.lua), and `work_level` raises for a value
-- whose network is not here, so the work is never quietly Classic's.
local function load_work_nets()
    work_nets = {}
    for key, id in pairs({go = "work_go", aim = "work_aim"}) do
        local ok, found = pcall(brain.network, id)
        if ok and found ~= nil then
            work_nets[key] = found
        end
    end
end
front.load_work_nets = load_work_nets

-- A test's stand-in networks: functions from the values to the chance, and
-- to the scores.
function front.work_nets_for_test(go, aim)
    work_nets = {go = go, aim = aim}
    front.work_disabled = false
end

function front.work_fault(problem)
    if not front.work_disabled then
        front.work_disabled = true
        print("front: work turned off: " .. tostring(problem))
    end
end

local function ln(value)
    return math.log(1 + math.max(0, value)) / 10
end

local function clamp(value, low, high)
    return math.max(low, math.min(high, value))
end

local function bearing(ox, oz, x, z)
    return math.deg(math.atan(z - oz, x - ox))
end

local function apart(a, b)
    local d = math.abs(a - b) % 360
    if d > 180 then
        d = 360 - d
    end
    return d
end

local function hypot(ax, az, bx, bz)
    return math.sqrt(distance2(ax, az, bx, bz))
end

-- An enemy's category, as features.py's `category`.
local CATEGORY = {commander = "commander", builder = "soft", army = "fight", air = "fight", ship = "fight",
    defence = "defence", economy = "economy", factory = "economy"}

-- A squad's finished fighting units that do not fly: id, place, metal,
-- speed, reach, whether it hovers or needs water.
local function work_members(me, squad)
    local out = {}
    for index = 1, squads.count(me, squad) do
        local unit = me:squad_member(squad, index)
        local x, z = world_of(unit)
        local info = unit ~= nil and facts.info[unit.type_index or 0] or nil
        if x ~= nil and info ~= nil and econ.is_finished(unit) and front.fighting(unit.type_index)
            and (info.values.canfly or 0) == 0 then
            out[#out + 1] = {
                id = unit.id, x = x, z = z, metal = metal_of(unit.type_index), speed = info.values.max_velocity or 0,
                reach = reach_of(info), hover = (info.values.canhover or 0) ~= 0,
                ship = (info.values.min_water_depth or 0) > 0, stood = 0,
            }
        end
    end
    return out
end
front.work_members = work_members

-- The decisions in a row each member stood (moved less than STAND_MOVE
-- since the task's last decision), this one included, as features.py
-- counts them; and how many stood now.
local function stood_update(task, members)
    local before = task.work_stood or {}
    local now = {}
    local stood = 0
    for _, m in ipairs(members) do
        local was = before[m.id]
        if was ~= nil and hypot(was.x, was.z, m.x, m.z) < WORK.STAND_MOVE then
            m.stood = was.runs + 1
        else
            m.stood = 0
        end
        if m.stood > 0 then
            stood = stood + 1
        end
        now[m.id] = {x = m.x, z = m.z, runs = m.stood}
    end
    task.work_stood = now
    return stood
end
front.work_stood_update = stood_update

-- A group from members: its centre, metal and count.
local function work_group(members)
    local group = {members = members, count = #members, metal = 0, x = 0, z = 0}
    for _, m in ipairs(members) do
        group.metal = group.metal + m.metal
        group.x = group.x + m.x
        group.z = group.z + m.z
    end
    if group.count > 0 then
        group.x = group.x / group.count
        group.z = group.z / group.count
    end
    return group
end
front.work_group = work_group

local function nearest_of(list, x, z)
    local best, best_d = nil, nil
    for _, spot in ipairs(list) do
        local d = distance2(spot.x, spot.z, x, z)
        if best == nil or d < best_d or (d == best_d and (spot.x < best.x or (spot.x == best.x and spot.z < best.z))) then
            best, best_d = spot, d
        end
    end
    return best
end

-- What the seat knows at a decision: its start, the enemy starts and the
-- nearest of them, the span between, its finished fighting units' metal,
-- the remembered enemies (finished, in id order, with their categories),
-- each category's metal, the map's size, and its other groups.
local function work_seat(me, tick, own_metal)
    local seat = {tick = tick, own = state.own, enemies = state.starts, width = state.width, height = state.height,
        memory = {}, totals = {fight = 0, defence = 0, economy = 0, soft = 0}, others = {}}
    seat.enemy = nearest_of(state.starts, state.own.x, state.own.z) or state.own
    local span = nil
    for _, spot in ipairs(state.starts) do
        local d = hypot(spot.x, spot.z, state.own.x, state.own.z)
        if span == nil or d < span then
            span = d
        end
    end
    seat.span = span ~= nil and math.max(1, span) or 1000
    if own_metal == nil then
        own_metal = 0
        local list = me:units()
        for index = 1, #list do
            local unit = list[index]
            local info = facts.info[unit.type_index or 0]
            if info ~= nil and econ.is_finished(unit) and front.fighting(unit.type_index) and (info.values.canfly or 0) == 0 then
                own_metal = own_metal + metal_of(unit.type_index)
            end
        end
    end
    seat.own_metal = own_metal
    for _, entry in ipairs(sight.sorted()) do
        local type_index = entry.type
        if (entry.build or 0) >= 0.999 and facts.info[type_index] ~= nil then
            local cat = CATEGORY[enemy.role_of(type_index)] or "other"
            local metal = metal_of(type_index)
            seat.memory[#seat.memory + 1] = {x = entry.world_x, z = entry.world_z, tick = entry.tick, metal = metal, cat = cat}
            if seat.totals[cat] ~= nil then
                seat.totals[cat] = seat.totals[cat] + metal
            end
        end
    end
    return seat
end
front.work_seat = work_seat

-- The seat's other groups beside `squad`: each other strike or waiting
-- squad with GROUP finished fighting units or more, its centre and metal,
-- and whether it is out (nearer an enemy start than its own).
local function work_others(me, seat, squad)
    for _, other in ipairs(WORK_SQUADS) do
        if other ~= squad then
            local members = work_members(me, other)
            if #members >= WORK.GROUP then
                local group = work_group(members)
                local home_d = distance2(group.x, group.z, state.own.x, state.own.z)
                local out = false
                for _, spot in ipairs(state.starts) do
                    if distance2(group.x, group.z, spot.x, spot.z) < home_d then
                        out = true
                    end
                end
                seat.others[#seat.others + 1] = {x = group.x, z = group.z, metal = group.metal, count = group.count,
                    out = out, squad = other}
            end
        end
    end
end
front.work_others = work_others

local function heaviest(list, only_out)
    local best = nil
    for _, o in ipairs(list) do
        if not only_out or o.out then
            if best == nil or o.metal > best.metal or (o.metal == best.metal and (o.x < best.x
                or (o.x == best.x and o.z < best.z))) then
                best = o
            end
        end
    end
    return best
end

-- Metal per category within `radius` of a place (a moving fighting unit
-- only while fresh), and the freshest tick there.
local function sums_near(seat, x, z, radius)
    local out = {fight = 0, defence = 0, economy = 0, soft = 0, freshest = nil}
    local reach = radius * radius
    for _, m in ipairs(seat.memory) do
        if distance2(m.x, m.z, x, z) <= reach then
            if m.cat == "fight" then
                if seat.tick - m.tick <= WORK.FRESH then
                    out.fight = out.fight + m.metal
                end
            elseif out[m.cat] ~= nil then
                out[m.cat] = out[m.cat] + m.metal
            end
            if out.freshest == nil or m.tick > out.freshest then
                out.freshest = m.tick
            end
        end
    end
    return out
end

-- The go decision's numbers, in GO_NAMES order (features.go_features).
function front.go_features(group, seat)
    local span = seat.span
    local count = group.count
    local speed, reach, hover, ship, stood = 0, 0, 0, 0, 0
    for _, m in ipairs(group.members) do
        speed = speed + m.speed
        reach = reach + m.reach
        hover = hover + (m.hover and 1 or 0)
        ship = ship + (m.ship and 1 or 0)
        stood = stood + math.min(m.stood, WORK.STOOD_CAP)
    end
    local near = sums_near(seat, group.x, group.z, WORK.GROUP_NEAR)
    local nearest = nil
    for _, m in ipairs(seat.memory) do
        local d = distance2(m.x, m.z, group.x, group.z)
        if nearest == nil or d < nearest then
            nearest = d
        end
    end
    nearest = nearest ~= nil and math.sqrt(nearest) / span or 2
    local out_metal = 0
    for _, o in ipairs(seat.others) do
        if o.out then
            out_metal = out_metal + o.metal
        end
    end
    local t = seat.totals
    return {
        clamp(seat.tick / WORK.MINUTE / 60, 0, 2),
        ln(group.metal),
        math.log(1 + count) / 5,
        clamp(speed / count / 3, 0, 2),
        clamp(reach / count / 1000, 0, 2),
        hover / count,
        ship / count,
        seat.own_metal > 0 and clamp(group.metal / seat.own_metal, 0, 1) or 1,
        ln(seat.own_metal),
        clamp(hypot(group.x, group.z, seat.own.x, seat.own.z) / span, 0, 2),
        clamp(hypot(group.x, group.z, seat.enemy.x, seat.enemy.z) / span, 0, 2),
        ln(t.fight),
        ln(t.defence),
        ln(t.economy),
        ln(near.fight + near.defence),
        clamp(nearest, 0, 2),
        out_metal > 0 and 1 or 0,
        ln(out_metal),
        clamp(math.log((group.metal + 1) / (t.fight + t.defence + 1)) / 5, -1, 1),
        clamp(span / 10000, 0, 2),
        stood / count / WORK.STOOD_CAP,
    }
end

local function inside(seat, x, z)
    if seat.width > 2 * WORK.EDGE then
        x = clamp(x, WORK.EDGE, seat.width - WORK.EDGE)
    end
    if seat.height > 2 * WORK.EDGE then
        z = clamp(z, WORK.EDGE, seat.height - WORK.EDGE)
    end
    return x, z
end

local function key_less(a, b)
    if a.cx ~= b.cx then
        return a.cx < b.cx
    end
    return a.cz < b.cz
end

-- The cells of remembered enemies a group may go to: the NEAREST_CELLS
-- nearest the group, then the heaviest, CELLS in all; a cell's place is the
-- mean of its remembered units' places.
local function work_cells(seat, group)
    local by_key, cells = {}, {}
    for _, m in ipairs(seat.memory) do
        local cx, cz = math.floor(m.x / WORK.CELL), math.floor(m.z / WORK.CELL)
        local key = cx .. ":" .. cz
        local cell = by_key[key]
        if cell == nil then
            cell = {cx = cx, cz = cz, sx = 0, sz = 0, n = 0, metal = 0}
            by_key[key] = cell
            cells[#cells + 1] = cell
        end
        cell.sx = cell.sx + m.x
        cell.sz = cell.sz + m.z
        cell.n = cell.n + 1
        cell.metal = cell.metal + m.metal
    end
    for _, cell in ipairs(cells) do
        cell.x = cell.sx / cell.n
        cell.z = cell.sz / cell.n
        cell.d = distance2(cell.x, cell.z, group.x, group.z)
    end
    table.sort(cells, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return key_less(a, b)
    end)
    local chosen, taken = {}, {}
    for at = 1, math.min(WORK.NEAREST_CELLS, #cells) do
        chosen[#chosen + 1] = cells[at]
        taken[cells[at]] = true
    end
    table.sort(cells, function(a, b)
        if a.metal ~= b.metal then
            return a.metal > b.metal
        end
        return key_less(a, b)
    end)
    for _, cell in ipairs(cells) do
        if #chosen >= WORK.CELLS then
            break
        end
        if not taken[cell] then
            chosen[#chosen + 1] = cell
            taken[cell] = true
        end
    end
    local rows = {}
    for _, cell in ipairs(chosen) do
        rows[#rows + 1] = {kind = "cell", x = cell.x, z = cell.z}
    end
    return rows
end

-- Every place a group may go to, in row order (features.places): enemy
-- starts (nearest the group first), home, the other group (with `join`),
-- the forward step, the two flanks, then the cells.
function front.work_places(group, seat, join)
    local rows = {}
    local starts = {}
    for _, spot in ipairs(seat.enemies) do
        starts[#starts + 1] = {x = spot.x, z = spot.z, d = distance2(spot.x, spot.z, group.x, group.z)}
    end
    table.sort(starts, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        if a.x ~= b.x then
            return a.x < b.x
        end
        return a.z < b.z
    end)
    for at = 1, math.min(WORK.STARTS, #starts) do
        rows[#rows + 1] = {kind = "start", x = starts[at].x, z = starts[at].z}
    end
    rows[#rows + 1] = {kind = "home", x = seat.own.x, z = seat.own.z}
    local other = join and heaviest(seat.others, false) or nil
    if other ~= nil then
        rows[#rows + 1] = {kind = "join", x = other.x, z = other.z, squad = other.squad}
    end
    local toward = starts[1]
    if toward ~= nil then
        local span = seat.span
        local gap = hypot(group.x, group.z, toward.x, toward.z)
        if gap > 1 then
            local step = math.min(WORK.FORWARD * span, gap)
            local fx, fz = inside(seat, group.x + (toward.x - group.x) * step / gap, group.z + (toward.z - group.z) * step / gap)
            rows[#rows + 1] = {kind = "forward", x = fx, z = fz}
        end
        local reach = math.max(WORK.FLANK_LEAST * span, gap - WORK.FORWARD * span)
        local base = math.atan(group.z - toward.z, group.x - toward.x)
        for _, turn in ipairs({WORK.FLANK_TURN, -WORK.FLANK_TURN}) do
            local angle = base + math.rad(turn)
            local fx, fz = inside(seat, toward.x + reach * math.cos(angle), toward.z + reach * math.sin(angle))
            rows[#rows + 1] = {kind = "flank", x = fx, z = fz}
        end
    end
    for _, row in ipairs(work_cells(seat, group)) do
        rows[#rows + 1] = row
    end
    while #rows > WORK.ROWS do
        rows[#rows] = nil
    end
    return rows
end

-- One place's numbers, in ROW_NAMES order (features.row_features).
function front.row_features(row, group, seat)
    local span = seat.span
    local enemy_start = seat.enemy
    local near = sums_near(seat, row.x, row.z, WORK.NEAR)
    local side = 0
    if hypot(row.x, row.z, enemy_start.x, enemy_start.z) >= WORK.SIDE_NEAR then
        side = apart(bearing(enemy_start.x, enemy_start.z, row.x, row.z),
            bearing(enemy_start.x, enemy_start.z, seat.own.x, seat.own.z)) / 180
    end
    local age = 1
    if near.freshest ~= nil then
        age = clamp((seat.tick - near.freshest) / WORK.MINUTE / 10, 0, 1)
    end
    local out = heaviest(seat.others, true)
    local apart_out, near_out = 0, 0
    if out ~= nil then
        local out_enemy = nearest_of(#seat.enemies > 0 and seat.enemies or {seat.own}, out.x, out.z)
        apart_out = apart(bearing(out_enemy.x, out_enemy.z, row.x, row.z), bearing(out_enemy.x, out_enemy.z, out.x, out.z)) / 180
        near_out = clamp(hypot(row.x, row.z, out.x, out.z) / span, 0, 3)
    end
    return {
        row.kind == "start" and 1 or 0,
        row.kind == "home" and 1 or 0,
        row.kind == "join" and 1 or 0,
        row.kind == "cell" and 1 or 0,
        row.kind == "forward" and 1 or 0,
        row.kind == "flank" and 1 or 0,
        clamp(hypot(row.x, row.z, group.x, group.z) / span, 0, 3),
        clamp(hypot(row.x, row.z, seat.own.x, seat.own.z) / span, 0, 3),
        clamp(hypot(row.x, row.z, enemy_start.x, enemy_start.z) / span, 0, 3),
        side,
        ln(near.fight),
        ln(near.defence),
        ln(near.economy),
        ln(near.soft),
        clamp(math.log((group.metal + 1) / (near.fight + near.defence + 1)) / 5, -1, 1),
        age,
        apart_out,
        near_out,
        out ~= nil and 1 or 0,
        clamp(seat.tick / WORK.MINUTE / 60, 0, 2),
        ln(group.metal),
        ln(seat.own_metal),
        ln(seat.totals.fight),
    }
end

-- The chance a standing group goes: the network `work_go` on its numbers.
local function go_chance(values)
    local net = work_nets.go
    if type(net) == "function" then
        return net(values)
    end
    local out = net:run({work = brain.tensor(values, {#values})})
    return out.go:get(1):raw() / 65536
end

-- Each place's score: the network `work_aim` on every row's numbers,
-- feature-major over ROWS slots (a 1x1 convolution scores each slot alone;
-- slots past the last place repeat the first).
local function aim_scores(rows, group, seat)
    local count = #front.ROW_NAMES
    local values = {}
    local first = nil
    for slot = 1, WORK.ROWS do
        local row = rows[slot]
        local numbers
        if row ~= nil then
            numbers = front.row_features(row, group, seat)
            if first == nil then
                first = numbers
            end
        else
            numbers = first
        end
        for feature = 1, count do
            values[(feature - 1) * WORK.ROWS + slot] = numbers[feature]
        end
    end
    local net = work_nets.aim
    if type(net) == "function" then
        return net(values, #rows)
    end
    local out = net:run({rows = brain.tensor(values, {count, WORK.ROWS, 1})})
    local scores = {}
    for slot = 1, #rows do
        scores[slot] = out.scores:get(slot):raw() / 65536
    end
    return scores
end
front.work_aim_scores = aim_scores

-- A draw from the brain's own stream: true with chance `p`.
local function draw(p)
    front.work_counts.draws = front.work_counts.draws + 1
    local hit = rng.below(1000000) < math.floor(clamp(p, 0, 1) * 1000000)
    if hit then
        front.work_counts.goes = front.work_counts.goes + 1
    end
    return hit
end
front.work_draw = draw


-- Where a group's units can stand near a place: the place itself when some
-- class of the group may enter its cell (a flier goes anywhere), else the
-- nearest open ground within STAND_NEAR of it that one may enter (a start
-- or a unit seen on a ridge); nil when there is none. A group whose classes
-- are not known (a test's stand-in) is let through.
WORK.STAND_NEAR = 400
WORK.STAND_STEP = 32
local RING = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}
local function standable(group, x, z)
    if #group.classes == 0 then
        return x, z
    end
    for _, entry in ipairs(group.classes) do
        if entry.class == false or entry.class == nil or front.enterable(entry.class, x, z) then
            return x, z
        end
    end
    for radius = WORK.STAND_STEP, WORK.STAND_NEAR, WORK.STAND_STEP do
        for _, step in ipairs(RING) do
            local px, pz = x + step[1] * radius, z + step[2] * radius
            if px >= 0 and pz >= 0 and (state.width <= 0 or px < state.width) and (state.height <= 0 or pz < state.height) then
                for _, entry in ipairs(group.classes) do
                    if front.enterable(entry.class, px, pz) then
                        return px, pz
                    end
                end
            end
        end
    end
    return nil
end
front.work_standable = standable

-- A place's key for passing it over (R03's `stuck` marks, one per
-- ROUTE_CELL).
local function work_key(place)
    return "w" .. (math.floor(place.x) // front.ROUTE_CELL) .. ":" .. (math.floor(place.z) // front.ROUTE_CELL)
end
front.work_key = work_key

-- A place a group's units reach (a route not yet asked counts as reached),
-- drawn from the softmax of the aim's scores, as a strong player's group
-- picks among its places (the brain's own stream; a drawn place no unit
-- reaches is left out and the draw taken again); `skip` leaves out kinds of
-- place. Nil when none is reached.
local function draw_place(rows, scores, reach_group, tick, skip)
    local left = {}
    for at = 1, #rows do
        if skip == nil or not skip[rows[at].kind] then
            left[#left + 1] = at
        end
    end
    while #left > 0 do
        local top = nil
        for _, at in ipairs(left) do
            if top == nil or scores[at] > top then
                top = scores[at]
            end
        end
        local weights, total = {}, 0
        for i, at in ipairs(left) do
            weights[i] = math.exp(scores[at] - top)
            total = total + weights[i]
        end
        local pick = #left
        local remaining = rng.below(1000000) / 1000000 * total
        for i = 1, #left do
            remaining = remaining - weights[i]
            if remaining < 0 then
                pick = i
                break
            end
        end
        local row = rows[left[pick]]
        local metal, ax, az = 1, nil, nil
        if stuck(work_key(row), tick) then
            metal = 0
        elseif reach_group ~= nil then
            local _
            metal, _, ax, az = reach_of_group(reach_group, row.x, row.z, tick)
            if metal > 0 then
                -- A unit can stand there (or at a place beside it): a
                -- place inside a ridge is where a unit's own path search
                -- stops at the nearest dead end.
                ax, az = standable(reach_group, ax or row.x, az or row.z)
                if ax == nil then
                    metal = 0
                end
            end
        end
        if metal > 0 then
            -- Where the group's units get to: the place, or the open
            -- ground beside it.
            row.ax, row.az = ax, az
            return row
        end
        front.counts.unreachable = front.counts.unreachable + 1
        table.remove(left, pick)
    end
    return nil
end
front.work_draw_place = draw_place


-- A place a squad heads for, as the next leg of the map's route to it for
-- the squad's heaviest movement class: the place itself when the route is
-- short, none is asked this turn or the class flies. A test sets
-- `front.work_reach` to a stand-in for the squad's group.
local function legged(me, squad, place, tick)
    -- From tactics `gather` up the tactical layer walks the map's route to a
    -- place itself, as one group (tactics.lua): it is given the place.
    local found, tactics = pcall(require, "tactics")
    if found and type(tactics) == "table" and tactics.takes ~= nil and tactics.takes(true) then
        return {x = math.floor(place.x), z = math.floor(place.z)}
    end
    local group
    if front.work_reach ~= nil then
        group = front.work_reach(me, squad)
    else
        group = group_of(me, squad)
    end
    if group == nil then
        return {x = math.floor(place.x), z = math.floor(place.z)}
    end
    local px, pz = place.ax, place.az
    if px == nil then
        px, pz = standable(group, place.x, place.z)
        if px == nil then
            return nil
        end
    end
    front.leg_left = nil
    front.leg_none = false
    local x, z = front.waypoint(group, px, pz, tick, WORK.LEG)
    if front.leg_none then
        -- No route from where the group stands: the place is passed over.
        state.stuck[work_key(place)] = tick + front.STUCK_TICKS
        front.counts.stuck = front.counts.stuck + 1
        return nil
    end
    if front.leg_left ~= nil then
        state.left[work_key(place)] = front.leg_left
    end
    return {x = math.floor(x), z = math.floor(z)}
end
front.work_legged = legged

-- The nearest enemy in sight within NEAR of a place that is not a flier,
-- as a handle, or nil.
local function seen_near(x, z)
    local set, handles = brain.unit_set({
        who = "enemies",
        fields = {"air", "x", "z"},
        limit = 4,
        near = {x = fixed.raw(math.floor(x * 65536)), y = 0, z = fixed.raw(math.floor(z * 65536))},
    })
    if set == nil or handles == nil then
        return nil
    end
    local limit = 4
    for row = 1, #handles do
        local air = set:get(row):raw() > 0
        local hx = set:get(limit + row):raw() / 65536 * state.width
        local hz = set:get(2 * limit + row):raw() / 65536 * state.height
        if not air and distance2(hx, hz, x, z) <= WORK.NEAR * WORK.NEAR then
            return handles[row]
        end
    end
    return nil
end

-- A place as the strike task's target: the nearest enemy in sight there
-- to attack, or the place to patrol to: the next turn of the map's route to
-- it that lies WORK.LEG world units or more along it (a unit's own path
-- search heads straight for a far place and stops in a dead end: on The
-- Pass the route to the enemy's start winds more than twice the straight
-- way, and an army ordered straight there stood at the first ridge for most
-- of the match).
local function as_target(me, squad, place, tick)
    local handle = seen_near(place.x, place.z)
    if handle ~= nil then
        return handle, "seen"
    end
    local leg = legged(me, squad, place, tick)
    if leg == nil then
        return nil, nil
    end
    return leg, "lead"
end

-- Which of a squad's units reach a place: front.group_of's classes (a test
-- sets `front.work_reach` to a stand-in).
front.work_reach = nil

-- Chooses where a group heads: a place drawn by the aim's scores that its
-- units reach, or nil.
local function aim_group(me, squad, group, seat, join, tick, skip)
    local rows = front.work_places(group, seat, join)
    local scores = aim_scores(rows, group, seat)
    front.work_counts.aims = front.work_counts.aims + 1
    local reach_group
    if front.work_reach ~= nil then
        reach_group = front.work_reach(me, squad)
    else
        reach_group = group_of(me, squad)
    end
    return draw_place(rows, scores, reach_group, tick, skip)
end

-- Whether a place a launched group heads for is passed over: the group
-- stands within VISIT of it (it has arrived and nothing is in sight there),
-- or has not closed on it by STUCK_CLOSER in STUCK_RUNS runs (R03's rule for
-- leads: a place behind a ridge, or one the units cannot get to). A place
-- passed over is left out of the draw for STUCK_TICKS.
local function work_passed(task, place, group, standing, tick)
    local key = work_key(place)
    local line = hypot(group.x, group.z, place.ax or place.x, place.az or place.z)
    -- Closing on a place is measured along the map's route when its length
    -- is known (a route that winds first leads away from the place), else
    -- in a straight line.
    local left = state.left[key]
    local measure = left ~= nil and "route" or "line"
    local d = left or line
    local passed = false
    if standing and line <= front.VISIT then
        passed = true
    elseif task.work_key ~= key or task.work_measure ~= measure then
        task.work_key = key
        task.work_measure = measure
        task.work_best = d
        task.work_runs = 0
    elseif d < task.work_best - front.STUCK_CLOSER then
        task.work_best = d
        task.work_runs = 0
    else
        task.work_runs = task.work_runs + 1
        passed = task.work_runs >= front.STUCK_RUNS
    end
    if passed then
        state.stuck[key] = tick + front.STUCK_TICKS
        front.counts.stuck = front.counts.stuck + 1
        task.work_key = nil
    end
    return passed
end
front.work_passed = work_passed

-- A strike group's rule with `work` (strike.lua, after front.decide): the
-- launch from home on the go draw, and with `aim` where a launched group
-- heads while no enemy is in sight. Returns attack, target, why and who,
-- unchanged unless the work decides. A defence (an enemy near home, or
-- R12's rules) is left alone, and so is a group with an enemy in sight:
-- it fights it, as Classic's does.
function front.work_strike(seat, task, count, attack, target, why, who)
    local level = front.work_level()
    if level < 1 or why == "defend" or why == "punish" then
        return attack, target, why, who
    end
    local ok, a, t, y, w = pcall(function()
        local me = seat.me
        local tick = me.tick or 0
        -- Classic's own answer, a lead walked by the route's legs.
        local function classic(go, aim, kind, goes)
            if go and kind == "lead" and type(aim) == "table" and aim.x ~= nil then
                aim = legged(me, task.squad, aim, tick) or aim
            end
            return go, aim, kind, goes
        end
        local members = work_members(me, task.squad)
        local stood = stood_update(task, members)
        if #members < WORK.GROUP then
            return classic(attack, target, why, who)
        end
        local standing = stood * 2 >= #members
        local launched = task.attacking ~= 0
        local enough = count > (task.min_size or 0)
        local seen = why == "seen"
        local group = work_group(members)
        if not launched then
            task.work_target = nil
            if attack or not enough or not standing then
                return classic(attack, target, why, who)
            end
            local view = work_seat(me, tick)
            work_others(me, view, task.squad)
            if not draw(go_chance(front.go_features(group, view))) then
                return classic(attack, target, why, who)
            end
            if level >= 2 and not seen then
                local place = aim_group(me, task.squad, group, view, true, tick, {home = true, join = true})
                if place == nil then
                    return classic(attack, target, why, who)
                end
                task.work_target = place
                local handle, kind = as_target(me, task.squad, place, tick)
                if handle == nil then
                    task.work_target = nil
                    return classic(attack, target, why, who)
                end
                front.work_counts.launches = front.work_counts.launches + 1
                return true, handle, kind, true
            end
            if target == nil then
                return classic(attack, target, why, who)
            end
            front.work_counts.launches = front.work_counts.launches + 1
            return classic(true, target, why, who)
        end
        if level < 2 or not attack then
            return classic(attack, target, why, who)
        end
        if seen then
            -- An enemy in sight: Classic's attack; the place is drawn again
            -- once none is.
            task.work_target = nil
            return classic(attack, target, why, who)
        end
        -- Launched, with `aim`, nothing in sight: keep the place while the
        -- group moves; once it stands (or has none), the go draw sends it on
        -- to a new one. A group with no place yet does not draw home.
        local place = task.work_target
        if place ~= nil and work_passed(task, place, group, standing, tick) then
            place = nil
            task.work_target = nil
        end
        if place == nil or standing then
            local view = work_seat(me, tick)
            work_others(me, view, task.squad)
            if place == nil or draw(go_chance(front.go_features(group, view))) then
                local skip = place == nil and {join = true, home = true} or {join = true}
                local chosen = aim_group(me, task.squad, group, view, true, tick, skip)
                if chosen ~= nil then
                    if chosen.kind == "home" then
                        task.work_target = nil
                        return false, nil, nil, nil
                    end
                    place = chosen
                    task.work_target = chosen
                end
            end
        end
        if place == nil then
            return classic(attack, target, why, who)
        end
        local handle, kind = as_target(me, task.squad, place, tick)
        if handle == nil then
            -- No route to it from here: Classic's answer this run, and the
            -- place is drawn again.
            task.work_target = nil
            return classic(attack, target, why, who)
        end
        return true, handle, kind, true
    end)
    if not ok then
        front.work_fault(a)
        return attack, target, why, who
    end
    return a, t, y, w
end

-- A strike group at home takes the whole waiting squad (strike.lua, with
-- `work`). Classic's recruit takes the waiting units within 20,000 (a
-- squared distance, about 140 world units) of the group's centre for each
-- member it holds, and the waiting squad rallies to that centre. A group
-- of two survivors that stands where the rest cannot get within that of
-- it never grows: on The Pass a group of 2 stood 100,000 ticks beside 40
-- waiting units that had rallied to it and stopped 600 world units short
-- of it, and the seat launched nothing again. At home the army is one
-- group, so every waiting unit joins it wherever it stands.
function front.work_gather(me, task)
    -- A fix, not a learned choice: it needs no network, so it acts at every
    -- value but `classic` (0.12's play), whether or not the networks loaded.
    if front.work_disabled or not front.active() or front.option.work == "classic"
        or task.attacking ~= 0 then
        return
    end
    local ok, problem = pcall(function()
        local waiting = squads.count(me, task.source)
        local joining = {}
        for index = 1, waiting do
            local unit = me:squad_member(task.source, index)
            if unit ~= nil then
                joining[#joining + 1] = unit
            end
        end
        for _, unit in ipairs(joining) do
            me:assign(unit, task.squad)
        end
        front.work_counts.gathered = front.work_counts.gathered + #joining
    end)
    if not ok then
        front.work_fault(problem)
    end
end

-- Whether a place opens a second front beside a group that is out: seen
-- from the enemy start nearest that group, the two lie FRONT_ANGLE degrees
-- or more apart and both FRONT_NEAR or more from it (R15's and R16's
-- measure of two fronts).
WORK.FRONT_ANGLE = 45
WORK.FRONT_NEAR = 400
local function second_front(seat, place, out)
    local es = nearest_of(seat.enemies, out.x, out.z)
    if es == nil or hypot(es.x, es.z, place.x, place.z) < WORK.FRONT_NEAR
        or hypot(es.x, es.z, out.x, out.z) < WORK.FRONT_NEAR then
        return false
    end
    return apart(bearing(es.x, es.z, place.x, place.z), bearing(es.x, es.z, out.x, out.z)) >= WORK.FRONT_ANGLE
end
front.work_second_front = second_front

-- The waiting squad with `split` (rally.lua): true when it plays here and
-- Classic's rally is skipped. While the strike group (the task's source)
-- is out, each new batch of GROUP fighting units or more in the waiting
-- squad draws where it goes from the aim, as a strong player's next group
-- does: a place that opens a second front beside the strike group (R15's
-- measure) makes the squad a group of its own there; any other place,
-- the strike group itself included, keeps Classic's rally to it. On its own
-- front the squad attacks the nearest enemy in sight, else heads for its
-- place, and standing with nothing in sight takes the go draw to be sent
-- on (to the strike group, Classic's rally again; or home).
function front.work_rally(seat, task)
    if front.work_level() < 3 then
        return false
    end
    local ok, done = pcall(function()
        local me = seat.me
        local tick = me.tick or 0
        local strike_task = seat.tasks ~= nil and seat.tasks[task.source] or nil
        if strike_task == nil or strike_task.attacking == 0 then
            task.work_front = nil
            task.work_decided = nil
            task.work_stood = nil
            task.work_last = nil
            return false
        end
        local due = task.work_last == nil or tick - task.work_last >= WORK.STEP
        local place = task.work_front
        local function go_front()
            local handle = squads.nearest_enemy(seat, task, squads.centroid(me, task.squad) or {x = 0, z = 0})
            if handle ~= nil and type(handle) ~= "table" then
                front.order(me, task.squad, handle, "seen", true)
            else
                local target, kind = as_target(me, task.squad, task.work_front, tick)
                if target == nil then
                    task.work_front = nil
                    return false
                end
                front.order(me, task.squad, target, kind, true)
            end
            return true
        end
        if not due then
            return place ~= nil and go_front() or false
        end
        task.work_last = tick
        local members = work_members(me, task.squad)
        local stood = stood_update(task, members)
        if #members == 0 then
            task.work_front = nil
            return false
        end
        local decided = task.work_decided or {}
        task.work_decided = decided
        local group = work_group(members)
        if place ~= nil then
            local standing = #members >= WORK.GROUP and stood * 2 >= #members
            local handle = squads.nearest_enemy(seat, task, squads.centroid(me, task.squad) or {x = 0, z = 0})
            local in_sight = handle ~= nil and type(handle) ~= "table"
            if work_passed(task, place, group, standing and not in_sight, tick) then
                -- Arrived with nothing in sight, or it cannot close on its
                -- front: Classic's rally to the strike group again.
                task.work_front = nil
                return false
            end
            if standing and not in_sight then
                local view = work_seat(me, tick)
                work_others(me, view, task.squad)
                if draw(go_chance(front.go_features(group, view))) then
                    local chosen = aim_group(me, task.squad, group, view, true, tick, nil)
                    if chosen ~= nil and chosen.kind == "join" then
                        front.work_counts.joins = front.work_counts.joins + 1
                        task.work_front = nil
                        return false
                    elseif chosen ~= nil and chosen.kind == "home" then
                        task.work_front = nil
                        squads.order(me, task.squad, "move", false, nil, front.point(state.own))
                        return true
                    elseif chosen ~= nil then
                        task.work_front = chosen
                    end
                end
            end
            return go_front()
        end
        local fresh = 0
        for _, m in ipairs(members) do
            if not decided[m.id] then
                fresh = fresh + 1
            end
        end
        if fresh < WORK.GROUP then
            return false
        end
        for _, m in ipairs(members) do
            decided[m.id] = true
        end
        local view = work_seat(me, tick)
        work_others(me, view, task.squad)
        local out = nil
        for _, o in ipairs(view.others) do
            if o.squad == task.source then
                out = o
            end
        end
        local chosen = aim_group(me, task.squad, group, view, true, tick, {home = true})
        if chosen == nil or chosen.kind == "join" or out == nil or not front.work_second_front(view, chosen, out) then
            front.work_counts.joins = front.work_counts.joins + 1
            return false
        end
        front.work_counts.fronts = front.work_counts.fronts + 1
        task.work_front = chosen
        return go_front()
    end)
    if not ok then
        front.work_fault(done)
        return false
    end
    return done
end

-- One status-line part.
front.pull_reasons = {}
front.no_reasons = {}

-- The launched groups' turns to no, by the branch that turned them, for the status lines.
function front.no_text()
    local parts = {}
    for _, key in ipairs({"defend", "finish", "small", "seen_rule", "lead_rule", "no_lead"}) do
        parts[#parts + 1] = key .. " " .. tostring(front.no_reasons[key] or 0)
    end
    return table.concat(parts, " ")
end

function front.status()
    local c = front.counts
    local w = front.work_counts
    return string.format(
        "front %s launches %d pullbacks %d defends %d joined %d leads %d/%d forgot %d stuck %d routes %d"
            .. " unreachable %d/%d commander %d/%d/%d metal %d/%d/%d work %s draws %d/%d launches %d aims %d"
            .. " fronts %d joins %d gathered %d commander leads %d pull value %d no_target %d rule %d work %d massed %d"
            .. " regrouped %d",
        front.active() and "on" or "off",
        c.launches, c.pullbacks, c.defends, c.joined, c.starts, c.places, c.forgotten, c.stuck, c.routes, c.unreachable,
        c.nowhere,
        c.backed, c.returned, c.sites,
        math.floor(front.last.own), math.floor(front.last.near), math.floor(front.last.total),
        front.work_value(), w.draws, w.goes, w.launches, w.aims, w.fronts, w.joins, w.gathered, c.commander_leads,
        front.pull_reasons.value or 0, front.pull_reasons.no_target or 0, front.pull_reasons.rule or 0,
        front.pull_reasons.work or 0, front.counts_massed, front.counts_regrouped) .. " no " .. front.no_text()
end

return front
