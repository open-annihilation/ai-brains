-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The tactical layer (R11, README.md "Win every engagement"): how the
-- strike groups and their rally squads fight once front.lua and Classic's
-- tasks have chosen where, and how the commander stays alive. One package
-- option, `tactics`, whose values each keep the rules of the one before
-- and add one, as `opening` does. The commander comes first, because every
-- one of the original AI's wins against brain 0.9 ended with 0.9's
-- commander dead (R10, decision 57), so `commander` is that rule alone:
--
--   classic    no rule: Classic's orders (front.lua's)
--   commander  the commander holds its ground instead of chasing what it
--              sees, keeps out of every remembered enemy's reach, pulls back
--              from a fight that is turning (armed enemies coming on that
--              outweigh the seat's own fighting units around it), and fires
--              its close-range weapon only on a group that would otherwise
--              kill it (the default)
--   home       the commander stays inside the home strong players keep
--              (commander.lua, R32): it builds only inside it, walks back
--              when idle outside it, and retreats behind the seat's
--              defences when an enemy comes nearer than strong players let
--              one
--   gather     a launched group meets before it moves and then advances as
--              one along the map's route, a waypoint at a time, so it never
--              trickles into contact; the rally squad waits at home until
--              it is a wave of its own, then marches to the group as one
--   focus      every unit in range attacks the enemy in sight that dies
--              soonest per metal of its own fire, given the fire already on
--              it, every BEAT ticks
--   repair     a unit below the health share `repair_share` goes back to a
--              builder, which repairs it, and returns to its squad
--   cover      when the enemy's fighting metal near the target outweighs
--              the group, it fights inside the seat's own defences instead
--              of in the open
--
-- Every rule reads what the seat sees now (brain.unit_set's enemies, which
-- holds only the units in sight), what it remembers having seen
-- (sight.lua), its own units and the map's routes. No rule reads a unit
-- the seat has not seen, and none names a unit, a mod or a map: a unit is
-- its type's numbers (facts.info), its fire against another type the fight
-- lab's rule (matchup.dps_against, from `weapons`).
--
-- A fault in a rule turns the layer off for the rest of the match (printed
-- once, `tactics: turned off: ...`), and front.lua's and Classic's orders
-- play on.

local commander = require("commander")
local stagger = require("stagger")
local econ = require("econ")
local enemy = require("enemy")
local facts = require("facts")
local front = require("front")
local matchup = require("matchup")
local sight = require("sight")
local squads = require("squads")
local transport = require("transport")

local tactics = {}

tactics.VALUES = {"classic", "commander", "home", "gather", "focus", "repair", "cover"}
local RANK = {}
for at, name in ipairs(tactics.VALUES) do
    RANK[name] = at - 1
end
tactics.RANK = RANK
-- The commander rule by default since R11's AWS run (decision 68): it lost
-- no more than 0.9's code on any mod against hard or classic and lost 13%
-- fewer matches against hard. The other rules stay options.
tactics.DEFAULT = "home"
tactics.REPAIR_DEFAULT = 0.4

-- R43 round 8 (decision 91): focus fire from `home` up (it was `focus`), a unit that turns its body to aim
-- keeps its target rather than turn longer than SWITCH_SECONDS to another, an enemy commander is worth
-- COMMANDER_WORTH times its metal, and a unit that outranges a closing enemy by KITE_RATIO and is at least
-- KITE_SPEED as fast steps back to KITE_HOLD of its reach.
tactics.FOCUS_FROM = RANK.home
tactics.SWITCH_SECONDS = 0.75
tactics.COMMANDER_WORTH = 8
tactics.KITE_RATIO = 1.25
tactics.KITE_SPEED = 0.9
tactics.KITE_HOLD = 0.9
-- R43 round 20: off at the levels that leave kiting out (levels.lua).
tactics.KITE_ON = true

tactics.value = tactics.DEFAULT
tactics.rank = RANK[tactics.DEFAULT]
tactics.repair_share = tactics.REPAIR_DEFAULT
tactics.disabled = false

-- The beat: each group is looked at every BEAT ticks, on its own phase.
tactics.BEAT = 15
local GROUPS = {2, 3, 6, 7}
local PHASE = {[2] = 3, [3] = 6, [6] = 9, [7] = 12}
-- The enemies in sight nearest a group that a beat looks at.
tactics.ENEMIES = 24
-- An enemy is in contact within this much of the longer reach of a unit
-- and the enemy (world units), when the unit's fire can hurt it.
tactics.CONTACT_MARGIN = 160
-- Focus fire: a unit fires at an enemy within its reach and this much.
tactics.FOCUS_MARGIN = 32
-- An enemy the fire already on it kills within this many seconds is left to
-- it while another is in range.
tactics.OVERKILL_SECONDS = 0.75
-- The worth of an enemy that cannot fire (unarmed, or not finished), as a
-- share of its metal: armed enemies come first.
tactics.UNARMED_WORTH = 0.05
-- Gather: a group holds together within GATHER_BASE + GATHER_PER * sqrt(n)
-- world units of its centre; it is gathered when COHESION of its metal is
-- inside; it meets for at most MEET_LIMIT ticks, then advances anyway.
tactics.GATHER_BASE = 160
tactics.GATHER_PER = 32
tactics.COHESION = 0.7
tactics.MEET_LIMIT = 600
-- The waypoint lies STEP world units along the route ahead of the group's
-- centre; each unit keeps its place in the group, within SPREAD of the
-- gather radius. An order to a point within REORDER of the last one is not
-- given again for REORDER_TICKS.
tactics.STEP = 384
tactics.SPREAD = 0.6
tactics.REORDER = 64
tactics.REORDER_TICKS = 90
-- Within this of the target (or the group's reach and the contact margin)
-- the group has arrived and takes Classic's order.
tactics.ARRIVE = 256
-- Orders the layer gives the groups in one turn, at most: a unit's order
-- reaches the match at once, so a group of hundreds ordered in one turn
-- would stretch the turn toward the 250 milliseconds it may take on a busy
-- computer. The units farthest from their places are ordered first; the
-- rest keep their last order until a later beat. The commander's orders
-- are not counted.
tactics.ORDERS_PER_TURN = 48
-- Routes: asked once per target cell of ROUTE_CELL world units, again when
-- the group strays STRAY world units from the route; ROUTES_PER_TURN a turn.
tactics.ROUTE_CELL = 256
tactics.STRAY = 1024
tactics.ROUTES_PER_TURN = 1
-- Cover: entered when the enemy's metal near the target is over COVER_ENTER
-- times the group's, left at COVER_LEAVE times. The group fights within its
-- cover's reach (a defence's longest reach and COVER_MARGIN, COVER_REACH
-- with no defence), standing BEHIND world units behind the defence.
tactics.COVER_ENTER = 1
tactics.COVER_LEAVE = 0.8
tactics.COVER_MARGIN = 128
tactics.COVER_REACH = 400
tactics.BEHIND = 96
tactics.DEFENCES_EVERY = 300
-- Repair: looked at every REPAIR_EVERY ticks; a unit back at RETURN_SHARE
-- of its health, held HOLD_LIMIT ticks, or not mended for STALL_TICKS,
-- returns. A builder within REPAIR_RANGE is chosen, a busy one counting
-- BUSY_PENALTY world units farther, and one already mending another unit
-- as much again; the unit stops REPAIR_NEAR from it.
tactics.REPAIR_EVERY = 30
tactics.REPAIR_PHASE = 23
tactics.RETURN_SHARE = 0.9
tactics.HOLD_LIMIT = 3600
tactics.STALL_TICKS = 1500
tactics.REPAIR_RANGE = 4000
tactics.BUSY_PENALTY = 1500
tactics.REPAIR_NEAR = 96
-- The commander: looked at every COMMANDER_EVERY ticks. It is in danger
-- when the enemies in sight would kill it within DANGER_SECONDS (a group of
-- ten light units on a commander of 3,000 hit points). A fight is turning
-- when the armed enemies in sight whose reach comes within APPROACH of it
-- outweigh, in metal, TURNING times the seat's own finished fighting units
-- within GUARD of it; it then moves FLEE world units away from them. A
-- mobile enemy counts as a remembered threat for FRESH_MOBILE ticks after
-- it was seen. Its close-range weapon is fired at most once in DGUN_GAP
-- ticks, and a shot counts the enemies within SPLASH of its target.
tactics.COMMANDER_EVERY = 15
tactics.COMMANDER_PHASE = 13
tactics.DANGER_SECONDS = 10
tactics.APPROACH = 400
tactics.GUARD = 640
tactics.TURNING = 1
tactics.FRESH_MOBILE = 300
tactics.DGUN_GAP = 30
tactics.SPLASH = 96
tactics.FLEE = 384

tactics.counts = {
    beats = 0, meets = 0, advances = 0, arrivals = 0, contacts = 0, focus = 0, covers = 0, repairs = 0,
    returned = 0, mended = 0, dguns = 0, backs = 0, flees = 0, sites = 0, routes = 0, deferred = 0,
    kept = 0, kited = 0,
}

local state = nil

local function plan_module()
    return require("plan")
end

local function distance2(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

-- The seat's options (`me.options`, plan.setup): `tactics` one of VALUES,
-- `repair_share` a number from 0 to 1 (0 turns repair off).
function tactics.configure(options)
    local given = type(options) == "table" and options or {}
    local value = given.tactics
    if type(value) ~= "string" or RANK[value] == nil then
        value = tactics.DEFAULT
    end
    tactics.value = value
    tactics.rank = RANK[value]
    local share = given.repair_share
    if type(share) ~= "number" then
        share = tactics.REPAIR_DEFAULT
    end
    tactics.repair_share = math.max(0, math.min(1, share))
    tactics.disabled = false
end

-- Whether the rule `name` is on (its value or a later one is chosen).
function tactics.on(name)
    return tactics.rank >= RANK[name]
end

-- At a network level, with a rule on, front.lua on and no fault.
function tactics.active()
    return state ~= nil and tactics.rank > 0 and not tactics.disabled and front.active()
end

-- R43 round 31 (death blasts): a unit sent for an enemy commander whose death blast the commander keeps out of
-- (blast_call) is held too, until the tick kept for it in `strikers`.
local function held_check(unit)
    if state == nil or tactics.disabled then
        return false
    end
    if state.held[unit.id] ~= nil then
        return true
    end
    local until_tick = state.strikers[unit.id]
    return until_tick ~= nil and state.now < until_tick
end

-- A fault turns the layer off for the rest of the match and is printed
-- once; the units it held for repair are Classic's again.
function tactics.fault(problem)
    if not tactics.disabled then
        tactics.disabled = true
        plan_module().held = nil
        squads.move_of = nil
        print("tactics: turned off: " .. tostring(problem))
    end
end

-- On the first turn the seat owns a unit (plan.first), after front.setup.
function tactics.setup(game_facts)
    local map = game_facts ~= nil and game_facts.map or nil
    state = {
        width = map ~= nil and (map.world_width or 0) or 0,
        height = map ~= nil and (map.world_height or 0) or 0,
        groups = {},
        held = {},
        assigned = {},
        orders = {},
        routes = {},
        route_tick = -1,
        route_used = 0,
        defences = nil,
        defences_tick = -1,
        dgun_tick = {},
        home_order = {},
        -- R43 round 31 (death blasts): the units sent for an enemy commander, by id: the tick they are held until; and
        -- the tick of the layer's last turn.
        strikers = {},
        now = 0,
    }
    tactics.disabled = false
    if tactics.rank >= RANK.home then
        commander.setup()
    end
    -- R43 round 31 (death blasts): and with the commander rule, for the units sent for an enemy commander.
    if (tactics.rank >= RANK.repair and tactics.repair_share > 0)
        or (tactics.BLAST_ON and tactics.rank >= RANK.commander) then
        plan_module().held = held_check
    end
    -- The commander holds its ground: Classic's squad sort gives it the
    -- move stance `hold`, so it fires at what comes in reach but never
    -- walks off after what it sees (squads.lua).
    if tactics.rank >= RANK.commander then
        squads.move_of = function(type_index, move)
            local info = facts.info[type_index]
            if info ~= nil and info.is_commander and not tactics.disabled then
                return "hold"
            end
            return move
        end
    end
end

function tactics.state()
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
    return squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536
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

-- Type `a`'s fire against type `b`: damage a second and the reach of the
-- weapons that do it, kept for the match as two numbers a pair (no table
-- a pair: a brain's Lua memory is capped, and a seat at the unit limit
-- comes near it).
local fire_dps = {}
local fire_reach = {}

local function fire(a, b)
    local key = a * 65536 + b
    local dps = fire_dps[key]
    if dps == nil then
        local reach = 0
        dps = 0
        if facts.info[a] ~= nil and facts.info[b] ~= nil and units ~= nil and units[a] ~= nil then
            dps, reach = matchup.dps_against(a, b)
        end
        dps = dps or 0
        fire_dps[key] = dps
        fire_reach[key] = reach or 0
    end
    return dps, fire_reach[key]
end
tactics.fire = fire

-- A type's longest reach against anything, from its weapons' numbers.
local function reach_of(type_index)
    local info = facts.info[type_index]
    local reach = 0
    if info ~= nil then
        for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
            local values = info.slots[slot]
            if values ~= nil and (values[1] or 0) > 0 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
                reach = math.max(reach, values[1])
            end
        end
    end
    return reach
end

-- The group's finished fighting units: each with its handle, type, place,
-- metal and longest reach, and whether it is free for an order (not one
-- the army network ordered lately, nor one held for repair).
local function soldiers_of(me, squad, tick)
    local list = {}
    local plan = plan_module()
    local count = squads.count(me, squad)
    for index = 1, count do
        local unit = me:squad_member(squad, index)
        if unit ~= nil then
            local type_index = unit.type_index
            if type_index ~= nil and econ.is_finished(unit) and front.fighting(type_index) then
                local x, z = world_of(unit)
                if x ~= nil then
                    list[#list + 1] = {
                        unit = unit, id = unit.id, type = type_index, x = x, z = z,
                        metal = math.max(1, facts.info[type_index].cost_m), reach = reach_of(type_index),
                        free = not plan.claimed(unit, tick),
                    }
                end
            end
        end
    end
    return list
end

-- The units' centre, their metal, the farthest of them from the centre and
-- the longest reach among them.
function tactics.centre_of(soldiers)
    local sx, sz, metal, reach = 0, 0, 0, 0
    for _, s in ipairs(soldiers) do
        sx, sz = sx + s.x, sz + s.z
        metal = metal + s.metal
        reach = math.max(reach, s.reach or 0)
    end
    local n = #soldiers
    if n == 0 then
        return nil
    end
    local cx, cz = sx / n, sz / n
    local far = 0
    for _, s in ipairs(soldiers) do
        far = math.max(far, distance2(s.x, s.z, cx, cz))
    end
    return cx, cz, metal, math.sqrt(far), reach
end

-- The enemies in sight nearest a point (world units), at most `limit`:
-- each with its handle, type, place, health in hit points (its type's
-- whole health when the type hides damage), whether it is finished, and
-- its worth: the metal of its fire (its cost when it is armed and
-- finished, UNARMED_WORTH of its cost otherwise).
local ENEMY_FIELDS = {"x", "z", "health", "build", "type"}

local function enemies_near(x, z, limit)
    local set, handles = brain.unit_set({
        who = "enemies",
        fields = ENEMY_FIELDS,
        limit = limit,
        near = {x = fixed.raw(math.floor(x * 65536)), y = 0, z = fixed.raw(math.floor(z * 65536))},
    })
    local list = {}
    if set == nil or handles == nil then
        return list
    end
    for row = 1, #handles do
        local type_index = set:get(4 * limit + row):floor()
        local info = facts.info[type_index]
        if info ~= nil then
            local share = set:get(2 * limit + row):raw() / 65536
            if share <= 0 then
                share = 1
            end
            local built = set:get(3 * limit + row):raw() / 65536 >= 0.999
            local cost = math.max(1, info.cost_m)
            local armed = built and reach_of(type_index) > 0
            local worth = armed and cost or tactics.UNARMED_WORTH * cost
            if info.is_commander then
                worth = math.max(1, cost) * tactics.COMMANDER_WORTH
            end
            list[#list + 1] = {
                handle = handles[row],
                id = handles[row].id,
                type = type_index,
                x = set:get(row):raw() / 65536 * state.width,
                z = set:get(limit + row):raw() / 65536 * state.height,
                health = share * math.max(1, info.values.max_damage or 1),
                built = built,
                metal = cost,
                worth = worth,
            }
        end
    end
    return list
end

-- The enemies in contact with the group: those some unit can hurt within
-- the longer of its reach and the enemy's reach back, and CONTACT_MARGIN.
-- An enemy past the group's farthest unit and the longest reach is passed
-- over at once. `fire_of` is `fire` (a stand-in in the tests).
function tactics.contact(soldiers, enemies, fire_of, cx, cz, far, reach)
    local out = {}
    local margin = tactics.CONTACT_MARGIN
    for _, e in ipairs(enemies) do
        local outer = far + math.max(reach, reach_of(e.type)) + margin
        if distance2(e.x, e.z, cx, cz) <= outer * outer then
            for _, s in ipairs(soldiers) do
                local dps, own_reach = fire_of(s.type, e.type)
                if dps > 0 then
                    local back, back_reach = fire_of(e.type, s.type)
                    local r = math.max(own_reach, back > 0 and back_reach or 0) + margin
                    if distance2(s.x, s.z, e.x, e.z) <= r * r then
                        out[#out + 1] = e
                        break
                    end
                end
            end
        end
    end
    return out
end

-- Focus fire on numbers alone: each unit, in order, takes the enemy within
-- its reach (and FOCUS_MARGIN) that dies soonest per metal of its fire,
-- the time to kill counting the fire the units before it already put on
-- that enemy; an enemy that fire already kills within OVERKILL_SECONDS is
-- taken only when no other is in range. Returns the picks ({soldier,
-- enemy index}) and each enemy's fire.
function tactics.assign(soldiers, enemies, fire_of, keep_of)
    local incoming = {}
    for at = 1, #enemies do
        incoming[at] = 0
    end
    local picks = {}
    local margin = tactics.FOCUS_MARGIN
    for _, s in ipairs(soldiers) do
        local best, best_done, best_score, best_dps = nil, false, nil, 0
        for at, e in ipairs(enemies) do
            local dps, reach = fire_of(s.type, e.type)
            if dps > 0 then
                local r = reach + margin
                if distance2(s.x, s.z, e.x, e.z) <= r * r then
                    local done = incoming[at] > 0 and e.health <= incoming[at] * tactics.OVERKILL_SECONDS
                    local score = e.health / (incoming[at] + dps) / e.worth
                    if best == nil or (best_done and not done) or (best_done == done and score < best_score) then
                        best, best_done, best_score, best_dps = at, done, score, dps
                    end
                end
            end
        end
        if best ~= nil and keep_of ~= nil then
            -- R43 round 8: a unit that would turn too long to reach the best keeps its target in range.
            local kept = keep_of(s, best)
            if kept ~= nil and kept ~= best then
                best, best_dps = kept, (fire_of(s.type, enemies[kept].type))
            end
        end
        if best ~= nil then
            incoming[best] = incoming[best] + best_dps
            picks[#picks + 1] = {soldier = s, enemy = best}
        end
    end
    return picks, incoming
end

-- Whether a group is gathered: the share of its metal within `radius` of
-- the centre.
function tactics.cohesion(soldiers, cx, cz, radius)
    local inside, total = 0, 0
    local reach = radius * radius
    for _, s in ipairs(soldiers) do
        total = total + s.metal
        if distance2(s.x, s.z, cx, cz) <= reach then
            inside = inside + s.metal
        end
    end
    if total <= 0 then
        return 1
    end
    return inside / total
end

function tactics.gather_radius(count)
    return tactics.GATHER_BASE + tactics.GATHER_PER * math.sqrt(count)
end

-- The waypoint `step` world units along a route ahead of (cx, cz): from the
-- point of the route nearest the centre (its projection on the nearest
-- leg, the earlier of equals), on along the legs; the route's end when it
-- is shorter. A route is flat, x1, z1, x2, z2 and so on. With no route,
-- straight toward (tx, tz).
function tactics.march_point(points, cx, cz, tx, tz, step)
    if type(points) ~= "table" or #points < 4 then
        local d = math.sqrt(distance2(cx, cz, tx, tz))
        if d <= step or d <= 0 then
            return tx, tz
        end
        return cx + (tx - cx) / d * step, cz + (tz - cz) / d * step
    end
    local count = #points // 2
    local leg_at, px, pz, nearest = 1, points[1], points[2], nil
    for at = 1, count - 1 do
        local ax, az = points[2 * at - 1], points[2 * at]
        local bx, bz = points[2 * at + 1], points[2 * at + 2]
        local lx, lz = bx - ax, bz - az
        local length2 = lx * lx + lz * lz
        local share = 0
        if length2 > 0 then
            share = math.max(0, math.min(1, ((cx - ax) * lx + (cz - az) * lz) / length2))
        end
        local qx, qz = ax + lx * share, az + lz * share
        local d = distance2(qx, qz, cx, cz)
        if nearest == nil or d < nearest then
            leg_at, px, pz, nearest = at, qx, qz, d
        end
    end
    local left = step
    for at = leg_at + 1, count do
        local qx, qz = points[2 * at - 1], points[2 * at]
        local leg = math.sqrt(distance2(px, pz, qx, qz))
        if leg >= left and leg > 0 then
            return px + (qx - px) / leg * left, pz + (qz - pz) / leg * left
        end
        left = left - leg
        px, pz = qx, qz
    end
    return px, pz
end

-- A unit's place in the group, held within `limit` of the centre.
local function offset(s, cx, cz, limit)
    local dx, dz = s.x - cx, s.z - cz
    local d = math.sqrt(dx * dx + dz * dz)
    if d > limit and d > 0 then
        dx, dz = dx / d * limit, dz / d * limit
    end
    return dx, dz
end

-- Whether this turn may give one more order (ORDERS_PER_TURN), counting it.
local function spend(tick)
    if state.order_tick ~= tick then
        state.order_tick = tick
        state.order_count = 0
    end
    if state.order_count >= tactics.ORDERS_PER_TURN then
        tactics.counts.deferred = tactics.counts.deferred + 1
        return false
    end
    state.order_count = state.order_count + 1
    return true
end
tactics.spend = spend

-- The last order the layer gave a unit, kept in one table a unit, written
-- over in place.
local function remember(id, kind, x, z, target, tick)
    local last = state.orders[id]
    if last == nil then
        last = {}
        state.orders[id] = last
    end
    last.kind, last.x, last.z, last.target, last.tick = kind, x, z, target, tick
end

-- An order the unit was not just given: a move to a point not within
-- REORDER of its last, or an attack on another enemy, or a patrol to
-- another place; and only while the turn has orders left.
local function give_move(s, x, z, tick)
    local last = state.orders[s.id]
    if last ~= nil and last.kind == "move" and tick - last.tick < tactics.REORDER_TICKS
        and distance2(last.x, last.z, x, z) <= tactics.REORDER * tactics.REORDER then
        return false
    end
    if not spend(tick) then
        return false
    end
    x, z = clamp_to_map(x, z)
    s.unit:move(front.point({x = x, z = z}), false)
    remember(s.id, "move", x, z, nil, tick)
    return true
end

local function give_attack(s, target, tick)
    local last = state.orders[s.id]
    if last ~= nil and last.kind == "attack" and last.target == target.id then
        return false
    end
    if not spend(tick) then
        return false
    end
    s.unit:attack(target.handle)
    remember(s.id, "attack", nil, nil, target.id, tick)
    return true
end

local function give_patrol(s, x, z, tick)
    local last = state.orders[s.id]
    if last ~= nil and last.kind == "patrol" and distance2(last.x, last.z, x, z) <= tactics.REORDER * tactics.REORDER then
        return false
    end
    if not spend(tick) then
        return false
    end
    s.unit:patrol(front.point({x = x, z = z}), false)
    remember(s.id, "patrol", x, z, nil, tick)
    return true
end

-- Moves each free unit to (x, z) plus its place in the group held within
-- `limit` of the centre, the units farthest from their places first.
local function move_group(soldiers, x, z, cx, cz, limit, tick)
    local moves = {}
    for _, s in ipairs(soldiers) do
        if s.free then
            local ox, oz = offset(s, cx, cz, limit)
            local tx, tz = x + ox, z + oz
            moves[#moves + 1] = {s = s, x = tx, z = tz, d = distance2(s.x, s.z, tx, tz)}
        end
    end
    table.sort(moves, function(a, b)
        if a.d ~= b.d then
            return a.d > b.d
        end
        return a.s.id < b.s.id
    end)
    for _, move in ipairs(moves) do
        give_move(move.s, move.x, move.z, tick)
    end
end

-- The group's state: its mode ("attack" for a launched strike group,
-- "convoy" for a rally squad marching to it, "wait" for one gathering at
-- home, nil otherwise), its target and whether it covers.
local function group_state(squad)
    local group = state.groups[squad]
    if group == nil then
        group = {squad = squad}
        state.groups[squad] = group
    end
    return group
end

-- The map's route for the group toward a place, a turn's routes allowing:
-- its points, or false when there is none, or nil while not asked.
local function route_for(group, soldiers, tx, tz, cx, cz, tick)
    local class, from = nil, nil
    local metal = {}
    for _, s in ipairs(soldiers) do
        local name = front.class_of(s.type)
        if name then
            metal[name] = (metal[name] or 0) + s.metal
            if class == nil or metal[name] > metal[class] or (metal[name] == metal[class] and name < class) then
                class = name
            end
        end
    end
    if class == nil then
        return false
    end
    local cell = tactics.ROUTE_CELL
    local key = group.squad .. ":" .. class .. ":" .. (math.floor(tx) // cell) .. ":" .. (math.floor(tz) // cell)
    local known = state.routes[key]
    if known ~= nil then
        if known == false then
            return false
        end
        local near = nil
        for at = 1, #known - 1, 2 do
            local d = distance2(known[at], known[at + 1], cx, cz)
            if near == nil or d < near then
                near = d
            end
        end
        if near ~= nil and near <= tactics.STRAY * tactics.STRAY then
            return known
        end
    end
    if state.route_tick ~= tick then
        state.route_tick = tick
        state.route_used = 0
    end
    if state.route_used >= tactics.ROUTES_PER_TURN then
        return known or nil
    end
    -- From one of the class's units standing on ground it can enter, the
    -- nearest to the centre.
    for _, s in ipairs(soldiers) do
        if front.class_of(s.type) == class and front.enterable(class, s.x, s.z) then
            if from == nil or distance2(s.x, s.z, cx, cz) < distance2(from.x, from.z, cx, cz) then
                from = s
            end
        end
    end
    if from == nil then
        return false
    end
    state.route_used = state.route_used + 1
    tactics.counts.routes = tactics.counts.routes + 1
    local map = game.map
    local ok, route = pcall(map.route, map, {x = math.floor(from.x), z = math.floor(from.z)},
        {x = math.floor(tx), z = math.floor(tz)}, class, {points = true})
    -- Kept flat (x1, z1, x2, z2, ...): one table a route.
    local points = false
    if ok and type(route) == "table" and type(route.points) == "table" then
        points = {}
        for _, point in ipairs(route.points) do
            if type(point.x) == "number" and type(point.z) == "number" then
                points[#points + 1] = point.x
                points[#points + 1] = point.z
            end
        end
        if #points < 4 then
            points = false
        end
    end
    state.routes[key] = points
    return points
end

-- Where the group's target is now: a handle in sight is read again; one
-- out of sight keeps its last place.
local function target_place(group)
    local handle = group.handle
    if handle ~= nil then
        local x, z = world_of(handle)
        if x ~= nil then
            group.place = {x = x, z = z}
        end
    end
    return group.place
end

-- Gather: no enemy in contact. The group meets when it is strung out, and
-- otherwise advances as one; at the target it takes Classic's order.
local function march(group, soldiers, cx, cz, reach, tick)
    local place = target_place(group)
    if place == nil then
        return
    end
    local d = math.sqrt(distance2(cx, cz, place.x, place.z))
    if d <= math.max(tactics.ARRIVE, reach + tactics.CONTACT_MARGIN) then
        if not group.arrived then
            group.arrived = true
            tactics.counts.arrivals = tactics.counts.arrivals + 1
        end
        -- Each beat until every free unit has it (a turn's orders run out).
        local visible = group.handle ~= nil and group.handle.alive ~= false and world_of(group.handle) ~= nil
        for _, s in ipairs(soldiers) do
            if s.free then
                if visible then
                    give_attack(s, {id = group.handle.id, handle = group.handle}, tick)
                else
                    give_patrol(s, place.x, place.z, tick)
                end
            end
        end
        return
    end
    group.arrived = false
    local radius = tactics.gather_radius(#soldiers)
    if tactics.cohesion(soldiers, cx, cz, radius) < tactics.COHESION then
        group.meet_since = group.meet_since or tick
        if tick - group.meet_since < tactics.MEET_LIMIT then
            -- The meeting point is where the unit nearest the centre stands,
            -- ground the group can reach.
            local mx, mz, best = cx, cz, nil
            for _, s in ipairs(soldiers) do
                local dd = distance2(s.x, s.z, cx, cz)
                if best == nil or dd < best then
                    mx, mz, best = s.x, s.z, dd
                end
            end
            move_group(soldiers, mx, mz, cx, cz, radius * tactics.SPREAD * 0.5, tick)
            tactics.counts.meets = tactics.counts.meets + 1
            return
        end
    else
        group.meet_since = nil
    end
    local points = route_for(group, soldiers, place.x, place.z, cx, cz, tick)
    local wx, wz = tactics.march_point(points or nil, cx, cz, place.x, place.z, tactics.STEP)
    move_group(soldiers, wx, wz, cx, cz, radius * tactics.SPREAD, tick)
    tactics.counts.advances = tactics.counts.advances + 1
end

-- In contact. With focus fire, each free unit in range takes its pick; a
-- free unit out of range closes on the enemy with the most fire on it
-- (one it can hurt, else the nearest it can) when `chase`, and is left
-- alone otherwise. Without it (gather alone), the free units attack the
-- contact enemy nearest the group's centre, as Classic attacks its nearest,
-- and again once it is gone.
-- The turn a unit needs to face (x, z), in seconds, or 0 when it aims without turning.
local function turn_seconds(s, enemy)
    local fixed_aim, rate = facts.aim_turn(s.type)
    if not fixed_aim or rate <= 0 or enemy.handle == nil then
        return 0
    end
    local heading = s.unit.heading
    local ok, toward = pcall(brain.direction, s.unit, enemy.handle)
    if not ok or heading == nil or toward == nil then
        return 0
    end
    local turn = math.abs(((toward - heading + 32768) % 65536) - 32768)
    return turn / (rate * 30)
end

-- keep_of for tactics.assign: the enemy a unit fires on now, while it is in range, when turning to the best
-- would take longer than SWITCH_SECONDS.
local function keeper(contact)
    local index_of = {}
    for at, e in ipairs(contact) do
        index_of[e.id] = at
    end
    return function(s, best)
        local last = state.orders[s.id]
        if last == nil or last.kind ~= "attack" or last.target == contact[best].id then
            return nil
        end
        local current = index_of[last.target]
        if current == nil then
            return nil
        end
        local e = contact[current]
        local dps, reach = fire(s.type, e.type)
        local r = reach + tactics.FOCUS_MARGIN
        if dps <= 0 or distance2(s.x, s.z, e.x, e.z) > r * r then
            return nil
        end
        if turn_seconds(s, contact[best]) > tactics.SWITCH_SECONDS then
            tactics.counts.kept = (tactics.counts.kept or 0) + 1
            return current
        end
        return nil
    end
end

-- R43 round 8: a unit that outranges a closing enemy and is as fast steps back to hold its range.
local function kite(s, e, tick)
    if not tactics.KITE_ON then
        return false
    end
    local own = reach_of(s.type)
    local theirs = reach_of(e.type)
    if own <= 0 or theirs <= 0 or own < theirs * tactics.KITE_RATIO then
        return false
    end
    local mine, other = facts.info[s.type], facts.info[e.type]
    if mine == nil or other == nil or not other.mobile then
        return false
    end
    if (mine.values.max_velocity or 0) < tactics.KITE_SPEED * (other.values.max_velocity or 0) then
        return false
    end
    local near = theirs + tactics.CONTACT_MARGIN
    local d2 = distance2(s.x, s.z, e.x, e.z)
    if d2 > near * near then
        return false
    end
    local d = math.sqrt(d2)
    if d <= 0 then
        return false
    end
    local hold = own * tactics.KITE_HOLD
    local x = e.x + (s.x - e.x) / d * hold
    local z = e.z + (s.z - e.z) / d * hold
    if give_move(s, x, z, tick) then
        tactics.counts.kited = (tactics.counts.kited or 0) + 1
        return true
    end
    return false
end

local function engage(group, soldiers, contact, chase, tick)
    tactics.counts.contacts = tactics.counts.contacts + 1
    if tactics.rank < tactics.FOCUS_FROM then
        local target = nil
        for _, e in ipairs(contact) do
            for _, s in ipairs(soldiers) do
                if fire(s.type, e.type) > 0 then
                    target = e
                    break
                end
            end
            if target ~= nil then
                break
            end
        end
        if target ~= nil then
            for _, s in ipairs(soldiers) do
                if s.free and fire(s.type, target.type) > 0 then
                    give_attack(s, target, tick)
                end
            end
        end
        return
    end
    local free = {}
    for _, s in ipairs(soldiers) do
        if s.free then
            free[#free + 1] = s
        end
    end
    local picks, incoming = tactics.assign(free, contact, fire, keeper(contact))
    local picked = {}
    for _, pick in ipairs(picks) do
        picked[pick.soldier.id] = true
        if not kite(pick.soldier, contact[pick.enemy], tick) and give_attack(pick.soldier, contact[pick.enemy], tick) then
            tactics.counts.focus = tactics.counts.focus + 1
        end
    end
    if not chase then
        return
    end
    local primary, most = nil, 0
    for at, e in ipairs(contact) do
        if incoming[at] > most then
            primary, most = e, incoming[at]
        end
    end
    for _, s in ipairs(free) do
        if not picked[s.id] then
            local target = nil
            if primary ~= nil and fire(s.type, primary.type) > 0 then
                target = primary
            else
                local best = nil
                for _, e in ipairs(contact) do
                    if fire(s.type, e.type) > 0 then
                        local d = distance2(s.x, s.z, e.x, e.z)
                        if best == nil or d < best then
                            target, best = e, d
                        end
                    end
                end
            end
            if target ~= nil then
                give_attack(s, target, tick)
            end
        end
    end
end

-- The seat's finished armed static defences, read every DEFENCES_EVERY
-- ticks: place and longest reach.
local function defences_of(me, tick)
    if state.defences ~= nil and tick - state.defences_tick < tactics.DEFENCES_EVERY then
        return state.defences
    end
    local list = {}
    local own = me:units()
    for index = 1, #own do
        local unit = own[index]
        local type_index = unit.type_index
        if type_index ~= nil and facts.info[type_index] ~= nil and enemy.role_of(type_index) == "defence"
            and econ.is_finished(unit) then
            local x, z = world_of(unit)
            local reach = reach_of(type_index)
            if x ~= nil and reach > 0 then
                list[#list + 1] = {x = x, z = z, reach = reach}
            end
        end
    end
    state.defences = list
    state.defences_tick = tick
    return list
end

-- Whether the group covers: entered when the enemy's metal near the target
-- (or around the group) is over COVER_ENTER times its own, left once it is
-- at most COVER_LEAVE times.
function tactics.cover_state(covering, own, threat)
    if covering then
        return threat > own * tactics.COVER_LEAVE
    end
    return threat > own * tactics.COVER_ENTER
end

-- The cover: of the seat's defences, the one nearest the threat (the
-- target), with the group standing BEHIND world units back toward `home`;
-- with none, home itself. The place and the reach it fights within.
function tactics.cover_point(defences, tx, tz, home_x, home_z)
    local best, best_d = nil, nil
    for _, defence in ipairs(defences) do
        local d = distance2(defence.x, defence.z, tx, tz)
        if best_d == nil or d < best_d then
            best, best_d = defence, d
        end
    end
    if best == nil then
        if home_x == nil then
            return nil
        end
        return home_x, home_z, tactics.COVER_REACH
    end
    local x, z = best.x, best.z
    if home_x ~= nil then
        local d = math.sqrt(distance2(x, z, home_x, home_z))
        if d > 0 then
            local back = math.min(tactics.BEHIND, d)
            x, z = x + (home_x - x) / d * back, z + (home_z - z) / d * back
        end
    end
    return x, z, best.reach + tactics.COVER_MARGIN
end

local function home_place(me)
    local home = squads.home(me)
    if home == nil then
        return nil
    end
    return squads.raw_of(home.x) / 65536, squads.raw_of(home.z) / 65536
end

-- Cover: the group fights the enemies in contact within its cover's reach,
-- and otherwise stands at its cover.
local function cover(me, group, soldiers, contact, cx, cz, tick)
    local place = group.place or {x = cx, z = cz}
    local hx, hz = home_place(me)
    local kx, kz, reach = tactics.cover_point(defences_of(me, tick), place.x, place.z, hx, hz)
    if kx == nil then
        return false
    end
    local inside = {}
    local limit = reach * reach
    for _, e in ipairs(contact) do
        if distance2(e.x, e.z, kx, kz) <= limit then
            inside[#inside + 1] = e
        end
    end
    if #inside > 0 then
        engage(group, soldiers, inside, true, tick)
        return true
    end
    move_group(soldiers, kx, kz, cx, cz, tactics.gather_radius(#soldiers) * tactics.SPREAD, tick)
    return true
end

-- One group's beat.
local function beat(me, squad, tick)
    local group = group_state(squad)
    group.due = false
    local soldiers = soldiers_of(me, squad, tick)
    if #soldiers == 0 then
        return
    end
    tactics.counts.beats = tactics.counts.beats + 1
    local cx, cz, metal, far, reach = tactics.centre_of(soldiers)
    local moving = group.mode == "attack" or group.mode == "convoy"
    local contact = {}
    if moving or tactics.rank >= tactics.FOCUS_FROM then
        contact = tactics.contact(soldiers, enemies_near(cx, cz, tactics.ENEMIES), fire, cx, cz, far, reach)
    end
    if tactics.rank >= RANK.cover and group.mode == "attack" then
        local place = target_place(group) or {x = cx, z = cz}
        local threat = math.max(front.enemy_near(place.x, place.z, front.NEAR, tick),
            front.enemy_near(cx, cz, front.NEAR, tick))
        local covering = tactics.cover_state(group.covering == true, metal, threat)
        if covering and not group.covering then
            tactics.counts.covers = tactics.counts.covers + 1
        end
        group.covering = covering
        if covering and cover(me, group, soldiers, contact, cx, cz, tick) then
            return
        end
    end
    if #contact > 0 then
        if tactics.rank >= tactics.FOCUS_FROM or moving then
            engage(group, soldiers, contact, moving, tick)
        end
        return
    end
    if moving then
        march(group, soldiers, cx, cz, reach, tick)
    end
end

-- Whether a strike group's orders are the tactical layer's: from `gather`
-- up, with the whole squad going (`who` true; with front.lua's leads on,
-- the classes that reach go and front.order gives their orders).
function tactics.takes(who)
    return tactics.active() and tactics.rank >= RANK.gather and who == true
end

-- A launched strike group's target (strike.lua): a handle, or a place {x,
-- z} in world units. Returns false when the layer does not take it (and
-- forgets any target it held), and the caller gives Classic's order. A new
-- target starts a new march.
function tactics.engage(task, target, why, who)
    -- A strike group the layer does not beat (R38's beachhead, squad 9) keeps
    -- front.lua's order.
    if PHASE[task.squad] == nil or not tactics.takes(who) then
        tactics.home(task)
        return false
    end
    local ok, problem = pcall(function()
        local group = group_state(task.squad)
        local handle, place, id = nil, nil, nil
        if type(target) == "table" then
            place = {x = target.x, z = target.z}
            id = "p" .. math.floor(target.x) // tactics.ROUTE_CELL .. ":" .. math.floor(target.z) // tactics.ROUTE_CELL
        else
            handle = target
            id = target.id
            local x, z = world_of(target)
            if x ~= nil then
                place = {x = x, z = z}
            end
        end
        if group.mode ~= "attack" or group.target ~= id then
            group.arrived = false
            group.meet_since = nil
        end
        group.mode = "attack"
        group.target = id
        group.handle = handle
        group.place = place or group.place
        group.why = why
        group.due = true
    end)
    if not ok then
        tactics.fault(problem)
        return false
    end
    return true
end

-- A strike group going home (strike.lua gives the order).
function tactics.home(task)
    if state == nil then
        return
    end
    local group = state.groups[task.squad]
    if group ~= nil then
        group.mode = nil
        group.covering = false
        group.arrived = false
        group.meet_since = nil
    end
end

-- A rally squad (rally.lua). While its strike group is launched it waits
-- at home until it holds a wave (the strike group's launch size), then
-- marches to the group as one. Returns true when it gave the squad its
-- orders; false leaves Classic's.
function tactics.rally(seat, task)
    if not tactics.active() or tactics.rank < RANK.gather then
        return false
    end
    local ok, done = pcall(function()
        local me = seat.me
        local group = group_state(task.squad)
        local strike = seat.tasks[task.source]
        if strike == nil or strike.attacking == 0 then
            group.mode = nil
            return false
        end
        if squads.count(me, task.squad) >= (strike.launch or 0) then
            local centre = squads.centroid(me, strike.squad)
            if centre == nil then
                group.mode = nil
                return false
            end
            local place = {x = squads.raw_of(centre.x) / 65536, z = squads.raw_of(centre.z) / 65536}
            if group.mode ~= "convoy" then
                group.arrived = false
                group.meet_since = nil
            end
            group.mode = "convoy"
            group.place = place
            group.handle = nil
            group.due = true
            return true
        end
        group.mode = "wait"
        local home = squads.home(me)
        if home == nil then
            return false
        end
        squads.order(me, task.squad, "move", false, nil, squads.fixed_point(home))
        return true
    end)
    if not ok then
        tactics.fault(done)
        return false
    end
    return done
end

-- Repair ---------------------------------------------------------------------

-- Whether a unit needs repair: under the share of its health.
function tactics.needs_repair(health, most, share)
    if share <= 0 or type(health) ~= "number" or type(most) ~= "number" or most <= 0 then
        return false
    end
    return health / most < share
end

-- The builder for a unit at (x, z): the nearest within REPAIR_RANGE, a busy
-- one counting BUSY_PENALTY farther and one already mending another unit
-- (`taken`) as much again (ties to the earlier one). Each builder {x, z,
-- idle, taken}; returns its index or nil.
function tactics.repair_builder(builders, x, z)
    local best, best_d = nil, nil
    local range = tactics.REPAIR_RANGE * tactics.REPAIR_RANGE
    for at, builder in ipairs(builders) do
        local d2 = distance2(builder.x, builder.z, x, z)
        if d2 <= range then
            local d = math.sqrt(d2) + (builder.idle and 0 or tactics.BUSY_PENALTY)
                + (builder.taken and tactics.BUSY_PENALTY or 0)
            if best_d == nil or d < best_d then
                best, best_d = at, d
            end
        end
    end
    return best
end

-- What a builder may leave at once to mend a unit: nothing, standing,
-- moving or patrolling (Classic's idle builders patrol home). Building,
-- helping and mending are finished first.
local FREE_ORDERS = {
    Move_Ground = true, QMove = true, Patrol = true, QPatrol = true, RepairPatrol = true, Stop = true,
    Standing_MoveOrder = true,
}

-- The seat's builders that mend: finished units that build and work, that
-- move or have nothing on their menu (not a plant), and not a commander.
local function builders_of(me)
    local list = {}
    local own = me:units()
    for index = 1, #own do
        local unit = own[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and info.is_builder and not info.is_commander and (info.values.worker_time or 0) > 0
            and (info.mobile or #info.menu == 0) and econ.is_finished(unit) then
            local x, z = world_of(unit)
            if x ~= nil then
                local present, _, idle = unit:head_order()
                list[#list + 1] = {unit = unit, id = unit.id, x = x, z = z,
                    idle = present == nil or idle == true or FREE_ORDERS[present] == true,
                    taken = state.assigned[unit.id] ~= nil}
            end
        end
    end
    return list
end

local function health_share(unit)
    local health = unit.health
    local most = unit.max_health
    if health == nil or most == nil then
        return nil
    end
    health, most = facts.number_of(health), facts.number_of(most)
    if most <= 0 then
        return nil
    end
    return health / most, health, most
end

-- A held unit returns. One of a strike group rejoins through the group's
-- rally squad, which marches to the group as one with the next wave
-- (tactics.rally; every value from `repair` up keeps `gather`), rather
-- than walking back alone; one of a rally squad is that squad's again.
local RALLY_OF = {[2] = 3, [6] = 7}

local function release(me, id, hold, mended)
    state.held[id] = nil
    if hold.builder ~= nil and state.assigned[hold.builder] == id then
        state.assigned[hold.builder] = nil
    end
    if mended then
        tactics.counts.mended = tactics.counts.mended + 1
    end
    tactics.counts.returned = tactics.counts.returned + 1
    local unit = hold.unit
    if unit == nil or unit.alive == false then
        return
    end
    local rally = RALLY_OF[unit.squad or hold.squad]
    if rally ~= nil then
        me:assign(unit, rally)
    end
end

-- The unit goes to its builder. A builder not mending another unit is told
-- to mend it: at once when it is idle, standing, moving or patrolling, and
-- after its present work when it is building or helping (once).
local function send(hold, builder)
    local ux, uz = world_of(hold.unit)
    if ux == nil then
        return
    end
    local d = math.sqrt(distance2(ux, uz, builder.x, builder.z))
    if d > 2 * tactics.REPAIR_NEAR then
        local x = builder.x + (ux - builder.x) / d * tactics.REPAIR_NEAR
        local z = builder.z + (uz - builder.z) / d * tactics.REPAIR_NEAR
        if hold.to == nil or distance2(hold.to.x, hold.to.z, x, z) > tactics.REORDER * tactics.REORDER then
            x, z = clamp_to_map(x, z)
            hold.unit:move(front.point({x = x, z = z}), false)
            hold.to = {x = x, z = z}
        end
    end
    local busy = state.assigned[builder.id]
    if busy == nil or busy == hold.id then
        if builder.idle then
            builder.unit:repair(hold.unit, false)
            builder.idle = false
        elseif hold.queued ~= builder.id then
            builder.unit:repair(hold.unit, true)
        end
        hold.queued = builder.id
        state.assigned[builder.id] = hold.id
        builder.taken = true
    end
end

local function repair_turn(me, tick)
    local share = tactics.repair_share
    local builders = nil
    local by_id = {}
    local function all_builders()
        if builders == nil then
            builders = builders_of(me)
            for at, builder in ipairs(builders) do
                by_id[builder.id] = at
            end
        end
        return builders
    end
    -- The units held: mended, given up on, or sent on.
    local ids = {}
    for id in pairs(state.held) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local hold = state.held[id]
        local now = hold.unit.alive ~= false and health_share(hold.unit) or nil
        if now == nil then
            state.held[id] = nil
            if hold.builder ~= nil and state.assigned[hold.builder] == id then
                state.assigned[hold.builder] = nil
            end
        elseif now >= tactics.RETURN_SHARE then
            release(me, id, hold, true)
        else
            if now > hold.best + 0.01 then
                hold.best, hold.best_tick = now, tick
            end
            if tick - hold.since > tactics.HOLD_LIMIT or tick - hold.best_tick > tactics.STALL_TICKS then
                release(me, id, hold, false)
            else
                local list = all_builders()
                local at = hold.builder ~= nil and by_id[hold.builder] or nil
                if at == nil then
                    local ux, uz = world_of(hold.unit)
                    at = ux ~= nil and tactics.repair_builder(list, ux, uz) or nil
                end
                if at == nil then
                    release(me, id, hold, false)
                else
                    hold.builder = list[at].id
                    send(hold, list[at])
                end
            end
        end
    end
    -- New units under the share.
    for _, squad in ipairs(GROUPS) do
        local count = squads.count(me, squad)
        for index = 1, count do
            local unit = me:squad_member(squad, index)
            if unit ~= nil and state.held[unit.id] == nil and unit.type_index ~= nil
                and front.fighting(unit.type_index) and econ.is_finished(unit) then
                local now, health, most = health_share(unit)
                if now ~= nil and tactics.needs_repair(health, most, share) then
                    local list = all_builders()
                    local ux, uz = world_of(unit)
                    local at = ux ~= nil and tactics.repair_builder(list, ux, uz) or nil
                    if at ~= nil then
                        local hold = {unit = unit, id = unit.id, squad = squad, since = tick, best = now, best_tick = tick,
                            builder = list[at].id}
                        state.held[unit.id] = hold
                        tactics.counts.repairs = tactics.counts.repairs + 1
                        send(hold, list[at])
                    end
                end
            end
        end
    end
end

-- The commander -----------------------------------------------------------

-- The remembered enemies whose fire can reach a commander of `type_index`:
-- finished static defences, and armed units that move seen in the last
-- FRESH_MOBILE ticks, whose reach against it is at most front.THREAT_REACH
-- (there is no keeping out of a long-range cannon's reach). Each {x, z,
-- reach, dps}, in id order.
function tactics.threats(type_index, tick, fire_of)
    local list = {}
    for _, entry in ipairs(sight.sorted()) do
        local kind = entry.type
        local info = facts.info[kind]
        if info ~= nil and (entry.build or 0) >= 0.999 then
            local role = enemy.role_of(kind)
            local counts = role == "defence" or (info.mobile and tick - entry.tick <= tactics.FRESH_MOBILE)
            if counts then
                local dps, reach = fire_of(kind, type_index)
                if dps > 0 and reach > 0 and reach <= front.THREAT_REACH then
                    list[#list + 1] = {x = entry.world_x, z = entry.world_z, reach = reach, dps = dps}
                end
            end
        end
    end
    return list
end

-- What the commander does, on numbers alone. `cmd` is {type, x, z,
-- health}; `enemies` those in sight near it; `threats` the remembered ones
-- (tactics.threats); `dgun` the reach of its close-range weapon (0 for
-- none); `own_metal` the seat's finished fighting units' metal within GUARD
-- of it. In danger (the enemies in sight whose reach covers it would kill
-- it within DANGER_SECONDS) it fires that weapon at the enemy in its reach
-- whose fire, with the fire of those within SPLASH of it, is greatest
-- ("dgun", enemy). In danger with none in reach, or when the fight is
-- turning (the armed enemies whose reach comes within APPROACH of it
-- outweigh TURNING times `own_metal`), it moves FLEE away from them ("flee",
-- x, z). Otherwise, inside a remembered threat's reach (and
-- front.COMMANDER_MARGIN) it backs out of the deepest ("back", x, z). Nil
-- when it does nothing.
-- R43 round 9: a commander that flees or backs away leans home. Straight away from the threat took it, one
-- step after another, to the enemy's side when the enemy came from its own (round 9's laptop: 517 flees to
-- 1.08 of the way and death). With `home` ({x, z}) the way out is away from the threat plus HOME_PULL times the
-- way home; when that would walk into the threat, it goes sideways, on home's side.
tactics.HOME_PULL = 1

local function homeward(cx, cz, ux, uz, home)
    if home == nil or home.x == nil or home.z == nil then
        return ux, uz
    end
    local hx, hz = home.x - cx, home.z - cz
    local hd = math.sqrt(hx * hx + hz * hz)
    if hd < 1 then
        return ux, uz
    end
    hx, hz = hx / hd, hz / hd
    local bx, bz = ux + tactics.HOME_PULL * hx, uz + tactics.HOME_PULL * hz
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

function tactics.commander_plan(cmd, enemies, threats, dgun, fire_of, own_metal, home)
    local incoming, coming, wx, wz, weight = 0, 0, 0, 0, 0
    for _, e in ipairs(enemies) do
        if e.built then
            local dps, reach = fire_of(e.type, cmd.type)
            if dps > 0 then
                local d2 = distance2(e.x, e.z, cmd.x, cmd.z)
                local r = reach + tactics.FOCUS_MARGIN
                if d2 <= r * r then
                    incoming = incoming + dps
                end
                local outer = reach + tactics.APPROACH
                if d2 <= outer * outer then
                    coming = coming + (e.metal or 0)
                    wx, wz, weight = wx + e.x * dps, wz + e.z * dps, weight + dps
                end
            end
        end
    end
    local danger = incoming > 0 and cmd.health / incoming < tactics.DANGER_SECONDS
    if danger and dgun > 0 then
        local best, best_fire = nil, 0
        for _, e in ipairs(enemies) do
            if e.built and distance2(e.x, e.z, cmd.x, cmd.z) <= dgun * dgun then
                local total = 0
                for _, other in ipairs(enemies) do
                    if other.built and distance2(other.x, other.z, e.x, e.z) <= tactics.SPLASH * tactics.SPLASH then
                        total = total + fire_of(other.type, cmd.type)
                    end
                end
                if total > best_fire then
                    best, best_fire = e, total
                end
            end
        end
        if best ~= nil then
            return "dgun", best
        end
    end
    if weight > 0 and (danger or coming > tactics.TURNING * (own_metal or 0)) then
        local ax, az = wx / weight, wz / weight
        local d = math.sqrt(distance2(cmd.x, cmd.z, ax, az))
        if d > 0 then
            local ux, uz = homeward(cmd.x, cmd.z, (cmd.x - ax) / d, (cmd.z - az) / d, home)
            return "flee", cmd.x + ux * tactics.FLEE, cmd.z + uz * tactics.FLEE
        end
    end
    local worst, worst_gap = nil, nil
    for _, threat in ipairs(threats) do
        local gap = threat.reach + front.COMMANDER_MARGIN - math.sqrt(distance2(cmd.x, cmd.z, threat.x, threat.z))
        if gap > 0 and (worst_gap == nil or gap > worst_gap) then
            worst, worst_gap = threat, gap
        end
    end
    if worst == nil then
        return nil
    end
    local dx, dz = cmd.x - worst.x, cmd.z - worst.z
    local d = math.sqrt(dx * dx + dz * dz)
    if d < 1 then
        return nil
    end
    local step = worst_gap + front.COMMANDER_STEP
    local ux, uz = homeward(cmd.x, cmd.z, dx / d, dz / d, home)
    return "back", cmd.x + ux * step, cmd.z + uz * step
end

-- The seat's own finished fighting units' metal within GUARD of a point.
local OWN_FIELDS = {"x", "z", "type", "build"}
local OWN_LIMIT = 48

local function own_metal_near(x, z)
    local set, handles = brain.unit_set({
        who = "own",
        fields = OWN_FIELDS,
        limit = OWN_LIMIT,
        near = {x = fixed.raw(math.floor(x * 65536)), y = 0, z = fixed.raw(math.floor(z * 65536))},
    })
    if set == nil or handles == nil then
        return 0
    end
    local metal = 0
    local reach = tactics.GUARD * tactics.GUARD
    for row = 1, #handles do
        local ux = set:get(row):raw() / 65536 * state.width
        local uz = set:get(OWN_LIMIT + row):raw() / 65536 * state.height
        local type_index = set:get(2 * OWN_LIMIT + row):floor()
        local built = set:get(3 * OWN_LIMIT + row):raw() / 65536 >= 0.999
        if built and distance2(ux, uz, x, z) <= reach and front.fighting(type_index) then
            metal = metal + math.max(1, facts.info[type_index].cost_m)
        end
    end
    return metal
end

-- The enemies in sight that can hurt a commander of `type_index`: each {x,
-- z, reach}, from the nearby list.
local function armed_threats(nearby, type_index)
    local list = {}
    for _, e in ipairs(nearby) do
        if e.built then
            local dps, reach = fire(e.type, type_index)
            if dps > 0 and reach > 0 then
                list[#list + 1] = {x = e.x, z = e.z, reach = reach}
            end
        end
    end
    return list
end

-- The `home` value's walk (commander.lua): an order to the same place is
-- given again only after HOME_REORDER_TICKS, or when the place moved.
tactics.HOME_REORDER_TICKS = 90
tactics.HOME_REORDER = 64

local function walk_home(unit, tx, tz, tick)
    local last = state.home_order[unit.id]
    if last ~= nil and tick - last.tick < tactics.HOME_REORDER_TICKS
        and distance2(last.x, last.z, tx, tz) < tactics.HOME_REORDER * tactics.HOME_REORDER then
        return
    end
    state.home_order[unit.id] = {tick = tick, x = tx, z = tz}
    local mx, mz = clamp_to_map(tx, tz)
    unit:move(front.point({x = mx, z = mz}), false)
end

-- The seat's finished plants: immobile builders with a menu (commander.lua's
-- opening ends once it has one).
local function plants_of(list)
    local count = 0
    for index = 1, #list do
        local unit = list[index]
        local info = unit.type_index ~= nil and facts.info[unit.type_index] or nil
        if facts.is_plant(info) and #info.menu > 0 and econ.is_finished(unit) then
            count = count + 1
        end
    end
    return count
end

-- The radar contacts the seat sees, each {x, z} in world units (R43 round 18, commander.lua's safe rule).
local function radar_contacts(me)
    local contacts = me.radar
    local out = {}
    if type(contacts) ~= "table" then
        return out
    end
    for at = 1, #contacts do
        local contact = contacts[at]
        if contact.x ~= nil and contact.z ~= nil then
            out[#out + 1] = {x = sight.number_of(contact.x), z = sight.number_of(contact.z)}
        end
    end
    return out
end

-- R43 round 29 (decision 101): the commander duel. From DUEL_FROM to DUEL_UNTIL ticks, a commander that wins a
-- stand-up fight (favoured: it kills in at most DUEL_EDGE of the time it would take to die, counting the weapons
-- that reach its duel distance) with the commander of the enemy at the nearest other start (its side's commander
-- in the mod's side table) stops building and walks to that start. In sight of an enemy commander it is favoured
-- against, it closes to its duel distance and fires; one it is not favoured against, armed enemies within
-- DUEL_GUARD of it whose metal is DUEL_DANGER or more, its own health under DUEL_HEALTH of full, or the window's
-- end send it home to build for the rest of the game. In one mod a
-- commander's death ends the game and the computer player's army is a few units until minute three: a laptop trial
-- won three of four games as the side whose commander's gun kills the other's in one shot. DUEL_UNTIL 0 turns it
-- off (round 28's play).
tactics.DUEL_FROM = 900
tactics.DUEL_UNTIL = 14400
-- R43 round 29: only where the commander can walk to that start within DUEL_ARRIVE ticks (the straight way at
-- DUEL_PACE world units a tick for each unit of its speed: one mod's commanders made about 0.48 on the ground
-- the arena's maps gave them), and for that walk and DUEL_FIGHT ticks more. In the arena the commander reached
-- the enemy at minute six or later on most maps, behind the computer player's first defences.
tactics.DUEL_ARRIVE = 8100
tactics.DUEL_PACE = 0.45
tactics.DUEL_FIGHT = 3600
tactics.DUEL_GUARD = 640
tactics.DUEL_DANGER = 400
tactics.DUEL_HEALTH = 0.6
-- In sight of the commander it can kill, it fires from DUEL_CLOSE of its weapon's reach (a shot at the edge
-- struck a building on the way) and fights on down to DUEL_HEALTH_ENGAGED.
tactics.DUEL_CLOSE = 0.8
tactics.DUEL_HEALTH_ENGAGED = 0.35
tactics.DUEL_EDGE = 0.5
tactics.counts.duel = {walks = 0, chases = 0, shots = 0, aborts = 0, why = "-"}
local duel = {over = false, foe = nil}

-- R43 round 31 (death blasts): defined here, ahead of the death-blast rules that end a duel too.
local function duel_end(why)
    duel.over = true
    tactics.counts.duel.aborts = tactics.counts.duel.aborts + 1
    tactics.counts.duel.why = why
end

-- R43 round 31 (death blasts) (the maintainer: "make units evade in situations where killing a unit would kill us (i.e.
-- the mutual death from a commander on commander shot). Retreat and send other units to hit their commander").
-- In one mod a commander's death blast does 10,000 to 20,000 to a commander near it and a commander's death ends
-- the game: 13 of 344 test games there were draws with both commanders dead on one tick, 12 of them
-- the duel's commander firing its close-range weapon point-blank. The commander keeps out of the death blast of
-- each enemy in sight whose death would kill it now: the reach facts.blast_reach gives for its health, plus its
-- own box (BLAST_BODY world units for each footprint cell) and BLAST_MARGIN (about a turn's walk of both). It
-- keeps out of an enemy commander's always (a commander hides its damage, so it may die to any shot), out of
-- another enemy's when that one is at or under BLAST_SHARE of its health, and it never fires its close-range
-- weapon at an enemy whose blast would kill it. It backs out away from the enemy, pulled toward home as a flight
-- is (homeward), to at least BLAST_STEP past that reach and at least BLAST_FLEE world units at a time, with
-- walk_home's order (a far point kept for a few turns: a new order every turn left a laptop trial's commander
-- standing at a cliff's edge while the enemy commander walked up to it). In the duel it fires only from outside
-- the blast, with its close-range weapon when its duel distance passes the blast by BLAST_BAND, else with its
-- other weapons when their reach does (a thinner band, and the enemy commander's step toward it takes it
-- inside), and otherwise it stands off BLAST_STEP past the blast's edge. While it keeps out of an enemy
-- commander's blast it calls the nearest BLAST_SEND armed units of the strike groups within BLAST_NEAR of that
-- commander to attack it; Classic's tasks leave them alone for BLAST_HOLD ticks after the last call. A duel
-- whose commander can shoot from outside the blast with no weapon at full health, and has fewer than
-- BLAST_CALL_MIN armed units of the strike groups to call, ends ("blast") and the commander builds at home: in
-- laptop trials of the baseline's drawn games a commander standing off at minute two had no army to call, and
-- the faster enemy commander chased it down and died beside it all the same. BLAST_ON false turns it all off
-- (round 30's play).
tactics.BLAST_ON = true
tactics.BLAST_BODY = 8
tactics.BLAST_MARGIN = 32
tactics.BLAST_STEP = 32
tactics.BLAST_FLEE = 256
tactics.BLAST_BAND = 64
tactics.BLAST_SHARE = 0.35
tactics.BLAST_SEND = 24
tactics.BLAST_NEAR = 3000
tactics.BLAST_HOLD = 450
tactics.BLAST_CALL_MIN = 6
tactics.counts.blast = {dodges = 0, standoffs = 0, shots = 0, held = 0, calls = 0, sent = 0}

-- R43 round 31 (death blasts): how far from an enemy of type `enemy_type` a unit of type `own_type` with `health` hit
-- points keeps its centre so that the enemy's death blast does not kill it; 0 when the blast cannot.
local function blast_keep(own_type, health, enemy_type)
    if not tactics.BLAST_ON or type(health) ~= "number" then
        return 0
    end
    local reach = facts.blast_reach(enemy_type, own_type, health)
    if reach <= 0 then
        return 0
    end
    local values = facts.info[own_type].values
    local body = math.max(values.footprint_x or 0, values.footprint_z or 0) * tactics.BLAST_BODY
    return reach + body + tactics.BLAST_MARGIN
end

-- R43 round 31 (death blasts): the point `distance` world units from (tx, tz) on the way to (x, z), on the map.
local function blast_point(x, z, tx, tz, distance)
    local dx, dz = x - tx, z - tz
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1 then
        dx, dz, length = 1, 0, 1
    end
    return clamp_to_map(tx + dx / length * distance, tz + dz / length * distance)
end

-- R43 round 31 (death blasts): the enemy among `nearby` whose death blast the commander `cmd` ({type, x, z, health}) is
-- inside: an enemy commander, or another finished enemy at or under BLAST_SHARE of its health; the nearest by the
-- depth it is inside, and the distance to keep from it. Nil when there is none.
local function blast_threat(cmd, nearby)
    local best, best_keep, best_depth = nil, 0, 0
    for _, e in ipairs(nearby) do
        local info = facts.info[e.type]
        local dying = info.is_commander
            or (e.built and e.health <= tactics.BLAST_SHARE * math.max(1, info.values.max_damage or 1))
        if dying then
            local keep = blast_keep(cmd.type, cmd.health, e.type)
            local depth = keep - math.sqrt(distance2(e.x, e.z, cmd.x, cmd.z))
            if keep > 0 and depth > best_depth then
                best, best_keep, best_depth = e, keep, depth
            end
        end
    end
    return best, best_keep
end

-- R43 round 31 (death blasts): how many armed units of the strike groups free for an order can hurt a type.
local function blast_callable(me, target_type, tick)
    local count = 0
    for _, squad in ipairs(GROUPS) do
        for _, s in ipairs(soldiers_of(me, squad, tick)) do
            if s.free and fire(s.type, target_type) > 0 then
                count = count + 1
            end
        end
    end
    return count
end

-- R43 round 31 (death blasts): whether the commander `unit` at full health can shoot a commander of `foe_type` from
-- outside its death blast (by BLAST_BAND) with its close-range weapon's duel distance `reach` or its other
-- weapons, or the blast cannot kill it.
local function blast_shootable(unit, foe_type, reach)
    local most = unit.max_health ~= nil and facts.number_of(unit.max_health) or nil
    local keep = blast_keep(unit.type_index, most, foe_type)
    if keep <= 0 then
        return true
    end
    local _, other = fire(unit.type_index, foe_type)
    return (matchup.manual_reach(unit.type_index) > 0 and reach >= keep + tactics.BLAST_BAND)
        or other >= keep + tactics.BLAST_BAND
end

-- R43 round 31 (death blasts): the nearest BLAST_SEND armed units of the strike groups within BLAST_NEAR of the enemy
-- commander `target` (enemies_near's) attack it, held from Classic's tasks for BLAST_HOLD ticks. Returns how many
-- it called.
local function blast_call(me, target, tick)
    for id, until_tick in pairs(state.strikers) do
        if until_tick <= tick then
            state.strikers[id] = nil
        end
    end
    local near = tactics.BLAST_NEAR * tactics.BLAST_NEAR
    local picks = {}
    for _, squad in ipairs(GROUPS) do
        for _, s in ipairs(soldiers_of(me, squad, tick)) do
            if (s.free or state.strikers[s.id] ~= nil) and fire(s.type, target.type) > 0 then
                local d2 = distance2(s.x, s.z, target.x, target.z)
                if d2 <= near then
                    picks[#picks + 1] = {s = s, d = d2}
                end
            end
        end
    end
    table.sort(picks, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.s.id < b.s.id
    end)
    tactics.counts.blast.calls = tactics.counts.blast.calls + 1
    local called = math.min(#picks, tactics.BLAST_SEND)
    for at = 1, called do
        local s = picks[at].s
        state.strikers[s.id] = tick + tactics.BLAST_HOLD
        if give_attack(s, target, tick) then
            tactics.counts.blast.sent = tactics.counts.blast.sent + 1
        end
    end
    return called
end

-- R43 round 31 (death blasts): where the commander at (x, z) backs out to from the enemy `e` it keeps `keep` from: away
-- from it, pulled toward home (homeward), BLAST_STEP past `keep` and at least BLAST_FLEE world units off.
local function blast_out(me, x, z, e, keep)
    local dx, dz = x - e.x, z - e.z
    local d = math.sqrt(dx * dx + dz * dz)
    if d < 1 then
        dx, dz, d = 1, 0, 1
    end
    local home_x, home_z = home_place(me)
    local ux, uz = homeward(x, z, dx / d, dz / d, home_x ~= nil and {x = home_x, z = home_z} or nil)
    local step = math.max(tactics.BLAST_FLEE, keep + tactics.BLAST_STEP - d)
    return clamp_to_map(x + ux * step, z + uz * step)
end

-- R43 round 31 (death blasts): the commander `unit` at (x, z) backs out from the enemy `e` it keeps `keep` from, and calls
-- the army on it when it is a commander.
local function blast_dodge(me, tick, unit, x, z, e, keep)
    local tx, tz = blast_out(me, x, z, e, keep)
    walk_home(unit, tx, tz, tick)
    tactics.counts.blast.dodges = tactics.counts.blast.dodges + 1
    if facts.info[e.type].is_commander then
        blast_call(me, e, tick)
    end
end

-- R43 round 31 (death blasts): the duel's turn in sight of an enemy commander `target` whose death blast would kill the
-- commander within `keep` of it. It fires from outside the blast: with its close-range weapon when its duel
-- distance `reach` passes `keep` by BLAST_BAND, else with its other weapons when their reach against the target
-- does; outside that band it walks to the band's middle. With no weapon that reaches past the blast it stands
-- off BLAST_STEP past `keep` and calls the army on the target. Inside `keep` it backs out (blast_out).
local function duel_blast(me, tick, unit, x, z, target, keep, reach)
    local d = math.sqrt(distance2(target.x, target.z, x, z))
    local manual = matchup.manual_reach(unit.type_index) > 0 and reach >= keep + tactics.BLAST_BAND
    local _, other = fire(unit.type_index, target.type)
    local band = other >= keep + tactics.BLAST_BAND
    local shoot = 0
    if manual then
        shoot = reach
    elseif band then
        shoot = other
    end
    if shoot > 0 and d >= keep and d <= shoot then
        local last = state.dgun_tick[unit.id]
        if manual and (last == nil or tick - last >= tactics.DGUN_GAP) then
            unit:dgun(target.handle, false)
            state.dgun_tick[unit.id] = tick
            tactics.counts.duel.shots = tactics.counts.duel.shots + 1
            tactics.counts.blast.shots = tactics.counts.blast.shots + 1
        elseif band then
            unit:attack(target.handle)
            tactics.counts.blast.shots = tactics.counts.blast.shots + 1
        end
        return true
    end
    if shoot <= 0 then
        if blast_call(me, target, tick) < tactics.BLAST_CALL_MIN then
            duel_end("blast")
            return false
        end
        tactics.counts.blast.standoffs = tactics.counts.blast.standoffs + 1
    end
    local stand = shoot > 0 and (keep + shoot) / 2 or keep + tactics.BLAST_STEP
    if d < keep then
        tactics.counts.blast.dodges = tactics.counts.blast.dodges + 1
        local tx, tz = blast_out(me, x, z, target, keep)
        walk_home(unit, tx, tz, tick)
    elseif d > stand then
        local tx, tz = blast_point(x, z, target.x, target.z, stand)
        walk_home(unit, tx, tz, tick)
        if shoot > 0 then
            tactics.counts.duel.chases = tactics.counts.duel.chases + 1
        end
    else
        walk_home(unit, x, z, tick)
    end
    return true
end

-- The enemy at the nearest other start: its start {x, z} and its side's commander type (the mod's side table
-- names it; me:players gives each player's side and start), read once; nil where either is unknown.
local function duel_foe(me, x, z)
    if duel.foe ~= nil then
        return duel.foe or nil
    end
    duel.foe = false
    local sides = game ~= nil and game.mod ~= nil and game.mod.sides or nil
    if type(sides) ~= "table" or type(me.players) ~= "function" then
        return nil
    end
    local best, best_d2 = nil, math.huge
    for _, row in ipairs(me:players() or {}) do
        if type(row) == "table" and row.allied == false and row.alive ~= false and row.start_x ~= nil then
            local sx, sz = facts.number_of(row.start_x), facts.number_of(row.start_z)
            local d2 = distance2(sx, sz, x, z)
            if d2 < best_d2 then
                best, best_d2 = {side = row.side, start_x = sx, start_z = sz}, d2
            end
        end
    end
    local side = best ~= nil and sides[facts.number_of(best.side or -1) + 1] or nil
    local name = type(side) == "table" and side.commander or nil
    if type(name) ~= "string" then
        return nil
    end
    for index = 1, facts.count do
        local unitname = units[index] ~= nil and units[index].unitname or nil
        if type(unitname) == "string" and unitname:lower() == name:lower() then
            duel.foe = {x = best.start_x, z = best.start_z, type = index}
            return duel.foe
        end
    end
    return nil
end

-- The distance type `a` duels from: DUEL_CLOSE of its manual-fire weapon's reach, or of its longest reach.
local function duel_distance(a)
    local reach = matchup.manual_reach(a)
    if reach <= 0 then
        reach = reach_of(a)
    end
    return reach * tactics.DUEL_CLOSE
end

-- Whether type `a` wins a stand-up fight with type `b` from its duel distance: the time it takes to kill `b`
-- (b's hit points over a's damage a second from the weapons that reach that far) is at most DUEL_EDGE of the
-- time `b` takes to kill it the same way (round 29e asked for one volley that kills outright: a commander
-- against its own side's, where each kills the other in one shot, went 0 won, 1 drawn, 4 lost).
local function favoured(a, b)
    local ours, theirs = facts.info[a], facts.info[b]
    if ours == nil or theirs == nil then
        return false
    end
    local distance = duel_distance(a)
    local hit, taken = matchup.duel_dps(a, b, distance), matchup.duel_dps(b, a, distance)
    if hit <= 0 then
        return false
    end
    if taken <= 0 then
        return true
    end
    local kill = math.max(1, theirs.values.max_damage or 1) / hit
    local die = math.max(1, ours.values.max_damage or 1) / taken
    return kill <= tactics.DUEL_EDGE * die
end

function tactics.dueling(tick)
    return tactics.DUEL_UNTIL > 0 and not duel.over and (tick or 0) >= tactics.DUEL_FROM
end

-- One duel turn for a commander at (x, z); false when the duel is over.
local function duel_turn(me, tick, unit, x, z)
    if tick >= tactics.DUEL_UNTIL or (duel.ends ~= nil and tick >= duel.ends) then
        duel_end("time")
        return false
    end
    local foe = duel_foe(me, x, z)
    if foe == nil then
        duel_end("foe")
        return false
    end
    if not favoured(unit.type_index, foe.type) then
        duel_end("weapon")
        return false
    end
    if duel.ends == nil then
        local speed = math.max(0, facts.info[unit.type_index].values.max_velocity or 0) * tactics.DUEL_PACE
        local walk = speed > 0 and math.sqrt(distance2(foe.x, foe.z, x, z)) / speed or math.huge
        if walk > tactics.DUEL_ARRIVE then
            duel_end("far")
            return false
        end
        duel.ends = tick + walk + tactics.DUEL_FIGHT
    end
    -- R43 round 31 (death blasts): no walk to a commander it cannot shoot from outside its death blast, with no army to
    -- call on it.
    if not blast_shootable(unit, foe.type, duel_distance(unit.type_index))
        and blast_callable(me, foe.type, tick) < tactics.BLAST_CALL_MIN then
        duel_end("blast")
        return false
    end
    local share, health = health_share(unit)
    local nearby = enemies_near(x, z, 16)
    local target, danger = nil, 0
    for _, e in ipairs(nearby) do
        local info = facts.info[e.type]
        if info.is_commander then
            target = target or e
        elseif e.built and reach_of(e.type) > 0 and distance2(e.x, e.z, x, z) <= tactics.DUEL_GUARD * tactics.DUEL_GUARD then
            danger = danger + (e.metal or 0)
        end
    end
    if danger >= tactics.DUEL_DANGER then
        duel_end("danger")
        return false
    end
    local engaged = target ~= nil and favoured(unit.type_index, target.type)
    if share ~= nil and share < (engaged and tactics.DUEL_HEALTH_ENGAGED or tactics.DUEL_HEALTH) then
        duel_end("health")
        return false
    end
    if target ~= nil then
        if not engaged then
            duel_end("match")
            return false
        end
        local reach = duel_distance(unit.type_index)
        -- R43 round 31 (death blasts): never from inside the target's death blast when it would kill the commander.
        local keep = blast_keep(unit.type_index, health, target.type)
        if keep > 0 then
            return duel_blast(me, tick, unit, x, z, target, keep, reach)
        end
        if reach > 0 and distance2(target.x, target.z, x, z) <= reach * reach then
            local last = state.dgun_tick[unit.id]
            if matchup.manual_reach(unit.type_index) > 0 and (last == nil or tick - last >= tactics.DGUN_GAP) then
                unit:dgun(target.handle, false)
                state.dgun_tick[unit.id] = tick
                tactics.counts.duel.shots = tactics.counts.duel.shots + 1
            else
                unit:attack(target.handle)
            end
        else
            unit:move(front.point({x = target.x, z = target.z}), false)
            tactics.counts.duel.chases = tactics.counts.duel.chases + 1
        end
        return true
    end
    -- R43 round 31 (death blasts): and out of a dying enemy's blast on the way.
    if health ~= nil then
        local blast, keep = blast_threat({type = unit.type_index, x = x, z = z, health = health}, nearby)
        if blast ~= nil then
            blast_dodge(me, tick, unit, x, z, blast, keep)
            return true
        end
    end
    walk_home(unit, foe.x, foe.z, tick)
    tactics.counts.duel.walks = tactics.counts.duel.walks + 1
    return true
end

local function commander_turn(me, tick)
    local list = me:units()
    if tactics.dueling(tick) then
        local dueled = false
        for index = 1, #list do
            local unit = list[index]
            if front.is_commander(unit) then
                local x, z = world_of(unit)
                if x ~= nil and duel_turn(me, tick, unit, x, z) then
                    dueled = true
                end
            end
        end
        if dueled then
            return
        end
    end
    if tactics.rank >= RANK.home then
        commander.set_plants(plants_of(list))
    end
    for index = 1, #list do
        local unit = list[index]
        if front.is_commander(unit) then
            local x, z = world_of(unit)
            local _, health = health_share(unit)
            if x ~= nil and health ~= nil then
                local cmd = {type = unit.type_index, x = x, z = z, health = health}
                local nearby = enemies_near(x, z, 16)
                local threats = tactics.threats(cmd.type, tick, fire)
                local home_x, home_z = home_place(me)
                local action, a, b = tactics.commander_plan(cmd, nearby, threats, matchup.manual_reach(cmd.type), fire,
                    #nearby > 0 and own_metal_near(x, z) or 0, home_x ~= nil and {x = home_x, z = home_z} or nil)
                -- R43 round 31 (death blasts): out of a dying enemy's death blast first, and the close-range weapon never
                -- at an enemy whose blast would kill the commander where it stands.
                local blast, keep = blast_threat(cmd, nearby)
                if blast == nil and action == "dgun" then
                    local reach = blast_keep(cmd.type, health, a.type)
                    if reach > 0 and distance2(a.x, a.z, x, z) < reach * reach then
                        blast, keep = a, reach
                        tactics.counts.blast.held = tactics.counts.blast.held + 1
                    end
                end
                local home_action, hx, hz
                if tactics.rank >= RANK.home and action ~= "dgun" then
                    local present, _, idle = unit:head_order()
                    home_action, hx, hz = commander.turn({
                        x = x, z = z,
                        idle = present == nil or idle == true or FREE_ORDERS[present] == true,
                        threats = armed_threats(nearby, cmd.type),
                        defences = defences_of(me, tick),
                        contacts = radar_contacts(me),
                    }, tick)
                end
                if blast ~= nil then
                    blast_dodge(me, tick, unit, x, z, blast, keep)
                elseif action == "dgun" then
                    local last = state.dgun_tick[unit.id]
                    if last == nil or tick - last >= tactics.DGUN_GAP then
                        unit:dgun(a.handle, false)
                        state.dgun_tick[unit.id] = tick
                        tactics.counts.dguns = tactics.counts.dguns + 1
                    end
                elseif home_action ~= nil then
                    walk_home(unit, hx, hz, tick)
                elseif action == "flee" or action == "back" then
                    local tx, tz = clamp_to_map(a, b)
                    unit:move(front.point({x = tx, z = tz}), false)
                    if action == "flee" then
                        tactics.counts.flees = tactics.counts.flees + 1
                    else
                        tactics.counts.backs = tactics.counts.backs + 1
                    end
                else
                    -- R38: the enemy's air carriers seen and no anti-air by the
                    -- commander: it stands by the seat's nearest (transport.lua).
                    local cover = transport.shelter(x, z, tick)
                    if cover ~= nil then
                        unit:move(front.point({x = cover.x, z = cover.z}), false)
                    end
                end
            end
        end
    end
end

-- Whether a pick (a type index) extracts metal.
local function is_extractor(pick)
    local info = pick ~= nil and facts.info[pick] or nil
    return info ~= nil and info.extractor == true
end

-- Whether the commander may build at a site (16.16 counts): out of every
-- remembered threat's reach (with front.COMMANDER_MARGIN), with `commander`
-- on; construction.lua draws again on a refusal.
function tactics.commander_site_ok(unit, site, tick, pick)
    if not tactics.active() or tactics.rank < RANK.commander then
        return true
    end
    local ok, kept = pcall(function()
        local x, z = site.x / 65536, site.z / 65536
        for _, threat in ipairs(tactics.threats(unit.type_index, tick, fire)) do
            local reach = threat.reach + front.COMMANDER_MARGIN
            if distance2(x, z, threat.x, threat.z) < reach * reach then
                tactics.counts.sites = tactics.counts.sites + 1
                return false
            end
        end
        -- `home`: and inside the home's build limit (commander.lua).
        if tactics.rank >= RANK.home and not commander.site_ok(site, tick, is_extractor(pick)) then
            return false
        end
        -- R43 round 9: and the walk there stays home (commander.walk_ok).
        if tactics.rank >= RANK.home and not commander.walk_ok(unit, site, tick, is_extractor(pick)) then
            return false
        end
        return true
    end)
    if not ok then
        tactics.fault(kept)
        return true
    end
    return kept
end

-- Where a commander's site search is centred (16.16 counts), with `home`
-- on: its own place, pulled inside the home's typical radius.
function tactics.commander_origin(unit, builder_at, tick, pick)
    if not tactics.active() or tactics.rank < RANK.home then
        return builder_at
    end
    local ok, origin = pcall(commander.origin, builder_at, tick, is_extractor(pick))
    if not ok then
        tactics.fault(origin)
        return builder_at
    end
    return origin
end

-- The turn ------------------------------------------------------------------

local function turn(me, tick)
    local phase = stagger.of(tick) % tactics.BEAT
    for _, squad in ipairs(GROUPS) do
        local group = state.groups[squad]
        if phase == PHASE[squad] or (group ~= nil and group.due) then
            beat(me, squad, tick)
        end
    end
    if tactics.rank >= RANK.repair and tactics.repair_share > 0 and stagger.of(tick) % tactics.REPAIR_EVERY == tactics.REPAIR_PHASE then
        repair_turn(me, tick)
    end
    if tactics.rank >= RANK.commander and stagger.of(tick) % tactics.COMMANDER_EVERY == tactics.COMMANDER_PHASE then
        commander_turn(me, tick)
    end
end

-- Every turn of a live seat at a network level (plan.tick).
function tactics.tick(me, tick)
    if not tactics.active() then
        return
    end
    -- R43 round 31 (death blasts): the tick the held units' ticks are read against (held_check).
    state.now = tick
    local ok, problem = pcall(turn, me, tick)
    if not ok then
        tactics.fault(problem)
    end
end

-- One status-line part.
function tactics.status()
    local c = tactics.counts
    local held = 0
    if state ~= nil then
        for _ in pairs(state.held) do
            held = held + 1
        end
    end
    local text = string.format(
        "tactics %s %s beats %d meets %d advances %d arrivals %d routes %d contacts %d focus %d covers %d"
            .. " repairs %d/%d/%d held %d dguns %d flees %d backs %d sites %d deferred %d kept %d kited %d",
        tactics.value, tactics.active() and "on" or "off",
        c.beats, c.meets, c.advances, c.arrivals, c.routes, c.contacts, c.focus, c.covers,
        c.repairs, c.mended, c.returned, held, c.dguns, c.flees, c.backs, c.sites, c.deferred, c.kept or 0,
        c.kited or 0
    )
    if tactics.rank >= RANK.home then
        text = text .. " " .. commander.status()
    end
    local d = tactics.counts.duel
    text = text .. string.format(" duel walks %d chases %d shots %d ended %s", d.walks, d.chases, d.shots, d.why)
    -- R43 round 31 (death blasts).
    local b = tactics.counts.blast
    text = text .. string.format(" blast dodges %d standoffs %d shots %d held %d calls %d sent %d",
        b.dodges, b.standoffs, b.shots, b.held, b.calls, b.sent)
    return text
end

return tactics
