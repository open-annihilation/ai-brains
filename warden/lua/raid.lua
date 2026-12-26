-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 31 (early raid): an early ground raid on the computer players' boosted economy buildings.
--
-- One mod's computer players build copies of key buildings that only they can: extractors at four times the
-- rate that also make metal of their own, and power plants that also make about 6 metal a second. Against that
-- mod's medium and hard players they earn 22 to 43 metal a second by minute 3 to 5, three times the seat's, and
-- that snowballs. Rounds 27 and 28 sent aircraft at them (reach.lua); the strikes never fired (the seat never
-- saw the computer player's base), then died to that mod's ground guns, which hit aircraft. This module sends a
-- small group of fast, cheap armed ground units instead, at a network level:
--
--   the types   once the menus are read: the computer players' own types (facts.computer_only: on some
--               computer-player list, on no players' menu), the buildings yielding at least YIELD_MULT
--               times the best on any players' menu (reach.yield_ratio), and the raiders: armed units on a
--               players' menu that move on the ground (no aircraft, no ship), hit the ground and reach the
--               enemy start by their family's route, cost at most CHEAP_SHARE of the median metal of such
--               units, fire at least DPS_SHARE of their median fire per metal, and move at least FAST_SHARE
--               as fast as the fastest of them on the builder's own menu. A mod with no computer-only or
--               high-yield building plays as before: nothing here runs.
--   the draw    from LIFT_FROM to LIFT_UNTIL ticks, while the group is at home, it and the raiders being built
--               are fewer than SIZE, fewer than WAVES groups have been spent and the raiders' metal is under
--               SHARE_FLOOR plus SHARE of the metal the seat has made, a raider gains LIFT in a plant's draw
--   the group   raiders started while the draw wants them, and raiders of the land army while it forms, join
--               it; Classic's tasks, the army network and the tactical layer leave them alone (plan.claimed).
--               It gathers at home and goes from GO_FROM ticks with SIZE raiders, or with MIN once none is
--               being built and the first has waited WAIT; a raider finished while it is out is Classic's
--   targets     remembered enemy buildings of a computer-only type or of high yield (those that yield before a
--               plant or store); then extractors; then mobile builders (no commander); each tier nearest first,
--               where the armed enemy remembered near it is weaker than FIGHT_RATIO of the group (a strength is
--               the fire of the units times their hit points, Lanchester's square law; a static defence counts
--               out to STATIC_REACH at most), which every movement class of the group reaches, and not near a
--               place it fled within AVOID_TICKS. A target in sight is attacked, another is moved to. With
--               none, the nearest enemy start, then the nearest metal spot in the enemy's half, not looked at
--               within LOOK_EVERY ticks; with nothing left to look at, the group goes back to Classic's tasks.
--               A place farther than FLANK_FROM is approached from the side, by a waypoint off the straight
--               line on the side with the weaker remembered enemy
--   retreat     an armed enemy force near the group stronger than FIGHT_RATIO of it sends it RETREAT_STEP away
--               from that force (home where it cannot stand) for BACK_TICKS, and while the force is near;
--               targets near where it was are passed over for AVOID_TICKS
--
-- Rules read the types' numbers, the menus, the map and what the seat has seen; none names a unit or a mod.
-- A fault turns the module off for the rest of the match (printed once) and its units go back to Classic's
-- tasks.

local facts = require("facts")
local stagger = require("stagger")
local sight = require("sight")
local squads = require("squads")

local raid = {}

-- 0 turns a number rule off; ON false turns the module off (the baseline's play).
raid.ON = true
-- The raiders: at most CHEAP_SHARE of the median metal of the armed ground units on the players' menus, at
-- least DPS_SHARE of their median fire per metal, and at least FAST_SHARE of the speed of the fastest armed
-- ground unit on the plant's own menu.
raid.CHEAP_SHARE = 0.6
raid.DPS_SHARE = 0.25
raid.FAST_SHARE = 0.75
-- A building yielding at least YIELD_MULT times the best on a players' menu is a first target, as round 27's
-- economy strike counts one (reach.ECON_STRIKE_MULT).
raid.YIELD_MULT = 2
-- The draw: a raider's lift while the group wants one, from LIFT_FROM (minute 2.5, so that the group stands by
-- minute 3 to 4) to LIFT_UNTIL (minute 10).
raid.LIFT = math.log(12)
raid.LIFT_FROM = 4500
raid.LIFT_UNTIL = 18000
-- The group: SIZE raiders, going from GO_FROM (minute 3) with SIZE, or with MIN once the first has waited WAIT
-- ticks; at most WAVES groups spent (a group is spent when its last raider dies or it goes back to Classic).
raid.SIZE = 4
raid.MIN = 2
raid.GO_FROM = 5400
raid.WAIT = 900
raid.WAVES = 3
-- The raiders' metal stays under SHARE_FLOOR plus SHARE of the metal the seat has made, so the home economy and
-- defence are not starved (in the baseline the computer players' early raids gutted the seat's base).
raid.SHARE = 0.1
raid.SHARE_FLOOR = 300
-- The group is looked at on this tick of every EVERY, after sight.lua has looked (brain.lua, tick % 30 == 7).
raid.EVERY = 30
raid.PHASE = 19
-- A fight: the armed enemy within THREAT_NEAR world units of the group (or within its own reach plus
-- DANGER_MARGIN), and near a target within the larger of DANGER_LEAST and its reach plus DANGER_MARGIN, is
-- weighed against FIGHT_RATIO of the group's strength. A mobile enemy counts for FRESH ticks after it was last
-- seen, a static one while it is remembered; a target counts while seen within SEEN ticks.
raid.FIGHT_RATIO = 0.75
raid.THREAT_NEAR = 640
raid.DANGER_LEAST = 384
raid.DANGER_MARGIN = 128
raid.FRESH = 450
raid.SEEN = 9000
-- A static defence counts at most STATIC_REACH world units out, whatever its weapon's reach: in a laptop trial
-- the computer player's two long-range turrets (1,000 and 1,200 world units) covered every building of its base,
-- and the group never struck. 0 counts the whole reach.
raid.STATIC_REACH = 600
-- A retreat: RETREAT_STEP world units away from the stronger force (home where the group cannot stand there)
-- for BACK_TICKS, and while the force is near; targets within AVOID_RADIUS of where the group was are passed
-- over for AVOID_TICKS. Away rather than home: in a laptop trial the computer player's first army came up the
-- middle toward the seat's base, and a group sent home walked ahead of it and was caught again.
raid.RETREAT_STEP = 768
raid.BACK_TICKS = 600
raid.AVOID_RADIUS = 640
raid.AVOID_TICKS = 2700
-- A place farther than FLANK_FROM world units is approached from the side: by a waypoint FLANK_SHARE of the
-- distance off the middle of the straight line, on the side with the weaker remembered armed enemy, passed once
-- the group comes within FLANK_REACH of it. In the same trial every group sent straight at the enemy start met
-- the computer player's army in the middle of the map.
raid.FLANK_FROM = 1600
raid.FLANK_SHARE = 0.35
raid.FLANK_REACH = 384
-- The waypoints and retreats stay MAP_MARGIN world units inside the map.
local MAP_MARGIN = 64
-- Looking: a start or metal spot counts as looked at once in sight or within LOOK_REACH of the group, and is
-- looked at again after LOOK_EVERY ticks. One metal spot is kept in each square of SPOT_APART world units.
raid.LOOK_EVERY = 5400
raid.LOOK_REACH = 384
raid.SPOT_APART = 320
-- The same order is given to a raider again after REORDER ticks.
raid.REORDER = 300
-- The land army squad, where the sort puts a new armed ground unit (squads.lua).
local LAND_ARMY = 3

-- Development: print every target and retreat (off in the package).
raid.TRACE = false

local function fresh_counts()
    return {
        joined = 0, recruited = 0, launches = 0, retreats = 0, targets_top = 0, targets_extractor = 0,
        targets_builder = 0, looks = 0, flanks = 0, kills_top = 0, kills_extractor = 0, kills_builder = 0, kills_other = 0,
        killed_metal = 0, lost = 0, lifted = 0, released = 0, spent = 0, seen_top = 0,
    }
end
raid.counts = fresh_counts()

raid.active = false
raid.disabled = false

-- The type classes, read once the menus are (classify): nil until then.
local kinds = nil
local state = nil

local function plan_module()
    return require("plan")
end

local function front_module()
    return require("front")
end

local function reach_module()
    return require("reach")
end

local function distance2(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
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

-- Reads the level (plan.setup): `network` is whether the level draws from the network.
function raid.setup(network)
    raid.active = network == true and raid.ON
    raid.disabled = false
    raid.counts = fresh_counts()
    kinds = nil
    state = nil
    plan_module().raiding = nil
end

function raid.on()
    return raid.active and not raid.disabled and state ~= nil
end

function raid.fault(problem)
    if not raid.disabled then
        raid.disabled = true
        print("raid: turned off: " .. tostring(problem))
    end
end

-- The metal spots in the enemy's half (nearer an enemy start than the seat's), one in each square of SPOT_APART
-- world units. On a map where metal is everywhere the list is long: at most SPOTS_READ of them are read, evenly
-- spaced through it, so the first turn stays inside its allowance.
local SPOTS_READ = 4096

local function enemy_spots(own, others)
    local map = game.map
    local out = {}
    if own == nil or #others == 0 or map == nil or type(map.metal_spots) ~= "function" then
        return out
    end
    local ok, spots = pcall(map.metal_spots, map)
    if not ok or type(spots) ~= "table" then
        return out
    end
    local taken = {}
    local stride = math.max(1, math.ceil(#spots / SPOTS_READ))
    for at = 1, #spots, stride do
        local spot = spots[at]
        if type(spot) == "table" and type(spot.cx) == "number" and type(spot.cz) == "number" then
            local x, z = spot.cx * 16 + 8, spot.cz * 16 + 8
            local key = math.floor(x / raid.SPOT_APART) * 65536 + math.floor(z / raid.SPOT_APART)
            if not taken[key] then
                local own_d2 = distance2(x, z, own.x, own.z)
                local enemy_d2 = math.huge
                for _, start in ipairs(others) do
                    enemy_d2 = math.min(enemy_d2, distance2(x, z, start.x, start.z))
                end
                if enemy_d2 < own_d2 then
                    taken[key] = true
                    out[#out + 1] = {x = x, z = z, looked = -math.huge}
                end
            end
        end
    end
    return out
end

-- On the first turn the seat owns a unit (plan.first), after sight.setup and front.setup.
function raid.begin(me)
    if not raid.active then
        state = nil
        return
    end
    local own, others = sight.starts()
    local starts = {}
    for _, spot in ipairs(others or {}) do
        starts[#starts + 1] = {x = spot.x, z = spot.z, looked = -math.huge}
    end
    state = {
        me = me,
        mode = "forming",
        -- The raiders by id (their handles), finished and claimed; and the raiders being built for the group.
        owned = {},
        pending = {},
        first_join = nil,
        back_until = 0,
        waves = 0,
        launched = false,
        metal = 0,
        avoid = {},
        orders = {},
        starts = starts,
        spots = enemy_spots(own, others or {}),
        target = nil,
        look = nil,
        flank = nil,
        back_x = nil,
        back_z = nil,
        seen_top = {},
    }
    plan_module().raiding = raid.owns
end

-- ---------------------------------------------------------------- the types

local function median(list)
    if #list == 0 then
        return 0
    end
    table.sort(list)
    local middle = (#list + 1) // 2
    if #list % 2 == 1 then
        return list[middle]
    end
    return (list[middle] + list[middle + 1]) / 2
end

-- An armed unit on the ground that hits the ground: it moves, does not fly and needs no water, and it is no
-- builder or commander.
local function ground_fighter(type_index)
    local info = facts.info[type_index]
    if info == nil or not info.mobile or info.dps <= 0 or info.is_builder or info.is_commander then
        return false
    end
    local values = info.values
    if (values.canfly or 0) ~= 0 or (values.min_water_depth or 0) > 0 then
        return false
    end
    return reach_module().weapons_of(type_index).ground
end

-- A building that yields at least YIELD_MULT times the best on a players' menu.
local function high_yield(type_index)
    return raid.YIELD_MULT > 0 and reach_module().yield_ratio(type_index) >= raid.YIELD_MULT
end

-- The classes, once: the first targets, the ground fighters on the players' menus with their medians, and
-- whether the mod has anything to raid (a computer-only or high-yield building).
local function classify()
    if kinds ~= nil then
        return kinds
    end
    if not facts.menus_ready then
        return nil
    end
    local found = {top = {}, top_yields = {}, top_count = 0, top_yield = 0, wanted = false, cheap = 0, fire = 0}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and not info.mobile then
            local listed = facts.computer_only[index] == true
            local yields = high_yield(index)
            if listed or yields then
                found.top[index] = true
                found.top_count = found.top_count + 1
                if yields then
                    found.top_yield = found.top_yield + 1
                end
                -- Something worth raiding: a computer-only building that yields, or any high-yield one. These
                -- come first among the first targets; a computer-only plant or store after them.
                if yields or info.extractor or info.generator or info.maker then
                    found.top_yields[index] = true
                    found.wanted = true
                end
            end
        end
    end
    local seen, costs, fires = {}, {}, {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and info.is_builder then
            for _, option in ipairs(info.menu or {}) do
                if not seen[option] and ground_fighter(option) then
                    seen[option] = true
                    local option_info = facts.info[option]
                    local cost = math.max(1, option_info.cost_m)
                    costs[#costs + 1] = cost
                    fires[#fires + 1] = option_info.dps / cost
                end
            end
        end
    end
    found.cheap = raid.CHEAP_SHARE * median(costs)
    found.fire = raid.DPS_SHARE * median(fires)
    found.ground = seen
    kinds = found
    print(string.format("raid: %d computer-only types, %d first targets (%d of high yield), %d armed ground types on the "
        .. "players' menus, raiders cost at most %.0f metal and fire %.3f a metal; %s", facts.computer_only_count,
        found.top_count, found.top_yield, #costs, found.cheap, found.fire, found.wanted and "on" or "nothing to raid"))
    return found
end

-- Whether the mod has something to raid (classify), once the menus are read.
local function wanted()
    local found = classify()
    return found ~= nil and found.wanted
end

-- The fastest armed ground unit on a builder's players' menu (kept per builder type).
local fastest_cache = {}

local function fastest_on(builder_type)
    local cached = fastest_cache[builder_type]
    if cached ~= nil then
        return cached
    end
    local best = 0
    local info = facts.info[builder_type]
    for _, option in ipairs(info ~= nil and info.menu or {}) do
        if ground_fighter(option) then
            best = math.max(best, facts.info[option].values.max_velocity or 0)
        end
    end
    fastest_cache[builder_type] = best
    return best
end

-- A raider on this builder's menu: fast for the menu, cheap and armed enough for the mod, and its family
-- reaches the enemy start.
local function raider(option, builder_type)
    local found = classify()
    if found == nil or not found.ground[option] then
        return false
    end
    local info = facts.info[option]
    local cost = math.max(1, info.cost_m)
    if cost > found.cheap or info.dps / cost < found.fire then
        return false
    end
    local fastest = fastest_on(builder_type)
    if fastest <= 0 or (info.values.max_velocity or 0) < raid.FAST_SHARE * fastest then
        return false
    end
    local rows = require("rows")
    local family = rows.option_family(option)
    return family ~= "none" and family ~= "air" and family ~= "ship" and rows.option_reaches(option) == 1
end

-- A raider on any players' menu (for the land army's units, whose builder is not known).
local raider_any_cache = {}

local function raider_any(type_index)
    local cached = raider_any_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local found = false
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and facts.is_plant(info) and info.menu_set[type_index] and raider(type_index, index) then
            found = true
            break
        end
    end
    -- The route answer comes after the first turns: a negative answer is kept only once it is known.
    if found or require("rows").route_answer ~= nil then
        raider_any_cache[type_index] = found
    end
    return found
end

-- ---------------------------------------------------------------- the group

function raid.owns(unit)
    return state ~= nil and unit ~= nil and state.owned[unit.id] ~= nil
end

local function owned_count()
    local count = 0
    for _ in pairs(state.owned) do
        count = count + 1
    end
    return count
end

local function pending_count()
    local count = 0
    for _ in pairs(state.pending) do
        count = count + 1
    end
    return count
end

-- The metal the raiders may take now.
local function allowance(me)
    return raid.SHARE_FLOOR + raid.SHARE * facts.number_of(me.metal_produced)
end

-- Whether the draw wants a raider now.
local function wants(me, tick)
    if not raid.on() or raid.LIFT <= 0 or not wanted() then
        return false
    end
    if tick < raid.LIFT_FROM or tick >= raid.LIFT_UNTIL or state.waves >= raid.WAVES or state.mode ~= "forming" then
        return false
    end
    return owned_count() + pending_count() < raid.SIZE and state.metal < allowance(me)
end

-- The draw (choice.lua): a raider gains LIFT while the group wants one.
function raid.steer(decision, scores, me)
    if decision == nil or scores == nil or not raid.on() then
        return scores
    end
    local ok, out = pcall(function()
        local tick = me.tick or 0
        if not wants(me, tick) then
            return scores
        end
        local builder_type = decision.builder_type
        local info = facts.info[builder_type or 0]
        if not facts.is_plant(info) then
            return scores
        end
        local lifted = nil
        for at = 1, #scores do
            if scores[at] > -math.huge and raider(decision.options[at], builder_type) then
                lifted = lifted or {table.unpack(scores)}
                lifted[at] = scores[at] + raid.LIFT
            end
        end
        if lifted == nil then
            return scores
        end
        raid.counts.lifted = raid.counts.lifted + 1
        return lifted
    end)
    if not ok then
        raid.fault(out)
        return scores
    end
    return out
end

-- A unit of the seat started (brain.lua): a raider a plant starts while the group wants one is the group's.
function raid.created(unit, builder)
    if not raid.on() or unit == nil or builder == nil then
        return
    end
    local ok, problem = pcall(function()
        local me = state.me
        local tick = me.tick or 0
        if not wants(me, tick) then
            return
        end
        local type_index = unit.type_index
        local builder_type = builder.type_index
        if type_index == nil or builder_type == nil or not facts.is_plant(facts.info[builder_type]) then
            return
        end
        if raider(type_index, builder_type) then
            state.pending[unit.id] = true
            state.metal = state.metal + math.max(1, facts.info[type_index].cost_m)
            raid.counts.spent = state.metal
        end
    end)
    if not ok then
        raid.fault(problem)
    end
end

local function join(unit, tick)
    state.owned[unit.id] = unit
    state.first_join = state.first_join or tick
end

-- A unit of the seat finished (brain.lua): a raider started for the group joins it while it is at home, and is
-- left to Classic's tasks while the group is out.
function raid.finished(unit)
    if state == nil or unit == nil then
        return
    end
    local ok, problem = pcall(function()
        if not state.pending[unit.id] then
            return
        end
        state.pending[unit.id] = nil
        if raid.on() and state.mode == "forming" then
            join(unit, state.me.tick or 0)
            raid.counts.joined = raid.counts.joined + 1
        end
    end)
    if not ok then
        raid.fault(problem)
    end
end

-- The tier of an enemy type as a target: 1 a building of a computer-only type or of high yield, 2 an
-- extractor, 3 a mobile builder that is no commander; nil for anything else.
local function tier_of(type_index)
    local info = facts.info[type_index]
    local found = classify()
    if info == nil or found == nil then
        return nil
    end
    if not info.mobile then
        if found.top[type_index] then
            return 1
        end
        if info.extractor then
            return 2
        end
        return nil
    end
    if info.is_builder and not info.is_commander then
        return 3
    end
    return nil
end

local TIER_NAMES = {"top", "extractor", "builder"}

-- A unit died (brain.lua, before sight.lua forgets it): one of the group, or an enemy one of the group killed.
local function destroyed(unit, killer)
    local id = unit.id
    state.pending[id] = nil
    if state.owned[id] ~= nil then
        state.owned[id] = nil
        state.orders[id] = nil
        raid.counts.lost = raid.counts.lost + 1
        return
    end
    if killer == nil or state.owned[killer.id] == nil then
        return
    end
    local entry = sight.memory[id]
    local type_index = entry ~= nil and entry.type or unit.type_index
    local info = facts.info[type_index or 0]
    if info == nil then
        return
    end
    local tier = tier_of(type_index)
    local key = "kills_" .. (tier ~= nil and TIER_NAMES[tier] or "other")
    raid.counts[key] = raid.counts[key] + 1
    raid.counts.killed_metal = raid.counts.killed_metal + math.max(0, info.cost_m)
    if raid.TRACE then
        print(string.format("raid: killed type %d (tier %s) at tick %d", type_index, tostring(tier), state.me.tick or -1))
    end
end

function raid.destroyed(unit, killer)
    if state == nil or unit == nil then
        return
    end
    local ok, problem = pcall(destroyed, unit, killer)
    if not ok then
        raid.fault(problem)
    end
end

-- The group's finished raiders: each with its handle, place, fire and hit points; and its centre, fire, hit
-- points and movement classes. A raider the tactical layer holds for repair is counted but not ordered.
local function group_now(me, tick)
    local plan = plan_module()
    local group = {members = {}, fire = 0, health = 0, x = 0, z = 0, classes = {}, count = 0}
    local gone = {}
    for id, unit in pairs(state.owned) do
        local x, z = nil, nil
        if unit.alive ~= false then
            x, z = world_of(unit)
        end
        local info = x ~= nil and facts.info[unit.type_index or 0] or nil
        if info == nil then
            gone[#gone + 1] = id
        else
            local health = facts.number_of(unit.health)
            if health <= 0 then
                health = math.max(1, info.values.max_damage or 1)
            end
            group.count = group.count + 1
            group.fire = group.fire + info.dps
            group.health = group.health + health
            group.x = group.x + x
            group.z = group.z + z
            local held = plan.held ~= nil and plan.held(unit)
            if not held then
                group.members[#group.members + 1] = {unit = unit, id = id, x = x, z = z}
            end
            local class = front_module().class_of(unit.type_index)
            if class then
                group.classes[class] = true
            end
        end
    end
    for _, id in ipairs(gone) do
        state.owned[id] = nil
        state.orders[id] = nil
    end
    if group.count > 0 then
        group.x = group.x / group.count
        group.z = group.z / group.count
    end
    group.strength = group.fire * group.health
    return group
end

-- The reach a threat counts at: a static defence's at most STATIC_REACH (an artillery turret's long reach hits
-- a fast raid seldom).
local function threat_reach(info, reach)
    if not info.mobile and raid.STATIC_REACH > 0 then
        return math.min(reach, raid.STATIC_REACH)
    end
    return reach
end

-- The armed enemy the seat remembers that can hurt a ground unit: mobile ones seen within FRESH ticks, static
-- ones while remembered; each with its place, fire, hit points and reach.
local function threats_now(tick)
    local list = {}
    local reach = reach_module()
    for _, entry in pairs(sight.memory) do
        local info = facts.info[entry.type or 0]
        if info ~= nil and info.dps > 0 and (entry.build or 1) >= 0.99
            and (not info.mobile or tick - (entry.tick or 0) <= raid.FRESH) and not reach.anti_air_only(entry.type) then
            local share = entry.health or 1
            if share <= 0 or share > 1 then
                share = 1
            end
            list[#list + 1] = {
                type = entry.type, x = entry.world_x, z = entry.world_z, fire = info.dps,
                health = share * math.max(1, info.values.max_damage or 1),
                reach = threat_reach(info, reach.weapons_of(entry.type).range or 0),
            }
        end
    end
    return list
end

-- The strength of the remembered armed enemy around a place: within the larger of `least` and each one's
-- reach plus DANGER_MARGIN.
local function strength_near(threats, x, z, least)
    local fire, health = 0, 0
    for _, threat in ipairs(threats) do
        local radius = math.max(least, threat.reach + raid.DANGER_MARGIN)
        if distance2(threat.x, threat.z, x, z) <= radius * radius then
            fire = fire + threat.fire
            health = health + threat.health
        end
    end
    return fire * health
end

local function avoided(x, z, tick)
    local radius2 = raid.AVOID_RADIUS * raid.AVOID_RADIUS
    for _, spot in ipairs(state.avoid) do
        if tick < spot.until_tick and distance2(spot.x, spot.z, x, z) <= radius2 then
            return true
        end
    end
    return false
end

-- Whether every movement class of the group gets to a place: true, false, or nil while a route is still to be
-- asked (front.lua's answers, kept for the match).
local function reachable(group, x, z, tick)
    local front = front_module()
    if not front.active() then
        return true
    end
    for class in pairs(group.classes) do
        local answer = front.reaches(class, group.x, group.z, x, z, tick)
        if answer ~= true then
            return answer
        end
    end
    return true
end

-- The best target: the lowest tier, nearest first, that the group can take and reach.
local function target_of(group, threats, tick)
    local list = {}
    for _, entry in pairs(sight.memory) do
        if tick - (entry.tick or 0) <= raid.SEEN then
            local tier = tier_of(entry.type or 0)
            if tier ~= nil then
                -- Within the first tier, the buildings that yield before a computer-only plant or store.
                local rank = (tier == 1 and not kinds.top_yields[entry.type]) and 1 or 0
                list[#list + 1] = {entry = entry, tier = tier, rank = rank,
                    d2 = distance2(entry.world_x, entry.world_z, group.x, group.z)}
                if tier == 1 and not state.seen_top[entry.handle and entry.handle.id or 0] then
                    state.seen_top[entry.handle and entry.handle.id or 0] = true
                    raid.counts.seen_top = raid.counts.seen_top + 1
                end
            end
        end
    end
    table.sort(list, function(a, b)
        if a.tier ~= b.tier then
            return a.tier < b.tier
        end
        if a.rank ~= b.rank then
            return a.rank < b.rank
        end
        if a.d2 ~= b.d2 then
            return a.d2 < b.d2
        end
        return (a.entry.tick or 0) > (b.entry.tick or 0)
    end)
    local limit = raid.FIGHT_RATIO * group.strength
    for _, item in ipairs(list) do
        local entry = item.entry
        if not avoided(entry.world_x, entry.world_z, tick)
            and strength_near(threats, entry.world_x, entry.world_z, raid.DANGER_LEAST) <= limit
            and reachable(group, entry.world_x, entry.world_z, tick) == true then
            return item
        end
    end
    if raid.TRACE and #list > 0 and tick % 300 < raid.EVERY then
        local first = list[1].entry
        print(string.format("raid: %d targets remembered at tick %d, none to take (nearest tier %d type %d at %.0f,%.0f:"
            .. " avoided %s danger %.0f limit %.0f reach %s)", #list, tick, list[1].tier, first.type, first.world_x,
            first.world_z, tostring(avoided(first.world_x, first.world_z, tick)),
            strength_near(threats, first.world_x, first.world_z, raid.DANGER_LEAST), limit,
            tostring(reachable(group, first.world_x, first.world_z, tick))))
        for _, threat in ipairs(threats) do
            local radius = math.max(raid.DANGER_LEAST, threat.reach + raid.DANGER_MARGIN)
            if distance2(threat.x, threat.z, first.world_x, first.world_z) <= radius * radius then
                print(string.format("raid:   threat type %d at %.0f,%.0f fire %.0f hit points %.0f reach %.0f", threat.type,
                    threat.x, threat.z, threat.fire, threat.health, threat.reach))
            end
        end
    end
    return nil
end

-- A raider's order, unless it has had the same one within REORDER ticks.
local function order(member, command, target, x, z, tick)
    local key
    if command == "attack" then
        key = "attack:" .. tostring(target.id)
    else
        key = string.format("move:%d:%d", math.floor(x / 64), math.floor(z / 64))
    end
    local last = state.orders[member.id]
    if last ~= nil and last.key == key and tick - last.tick < raid.REORDER then
        return
    end
    state.orders[member.id] = {key = key, tick = tick}
    if command == "attack" then
        member.unit:attack(target)
    else
        member.unit:move(front_module().point({x = x, z = z}), false)
    end
end

local function order_all(group, command, target, x, z, tick)
    for _, member in ipairs(group.members) do
        order(member, command, target, x, z, tick)
    end
end

local function home_point(me)
    local home = squads.home(me)
    if home ~= nil then
        return squads.raw_of(home.x) / 65536, squads.raw_of(home.z) / 65536
    end
    local own = sight.starts()
    if own ~= nil then
        return own.x, own.z
    end
    return nil
end

-- A place held MAP_MARGIN inside the map.
local function inside_map(x, z)
    local map = game.map
    local width = map ~= nil and (map.world_width or 0) or 0
    local height = map ~= nil and (map.world_height or 0) or 0
    if width > 2 * MAP_MARGIN then
        x = math.max(MAP_MARGIN, math.min(width - MAP_MARGIN, x))
    end
    if height > 2 * MAP_MARGIN then
        z = math.max(MAP_MARGIN, math.min(height - MAP_MARGIN, z))
    end
    return x, z
end

-- Whether every movement class of the group may stand at a place.
local function standable(group, x, z)
    local front = front_module()
    for class in pairs(group.classes) do
        if not front.enterable(class, x, z) then
            return false
        end
    end
    return true
end

-- Where the group retreats to: RETREAT_STEP away from the armed enemy near it (their centre, by fire), or half
-- that, where it may stand; else home.
local function away_point(me, group, threats)
    local sx, sz, weight = 0, 0, 0
    for _, threat in ipairs(threats) do
        local radius = math.max(raid.THREAT_NEAR, threat.reach + raid.DANGER_MARGIN)
        if distance2(threat.x, threat.z, group.x, group.z) <= radius * radius then
            sx, sz, weight = sx + threat.x * threat.fire, sz + threat.z * threat.fire, weight + threat.fire
        end
    end
    if weight > 0 then
        local dx, dz = group.x - sx / weight, group.z - sz / weight
        local length = math.sqrt(dx * dx + dz * dz)
        if length > 1 then
            for _, step in ipairs({raid.RETREAT_STEP, raid.RETREAT_STEP / 2}) do
                local x, z = inside_map(group.x + dx / length * step, group.z + dz / length * step)
                if standable(group, x, z) then
                    return x, z
                end
            end
        end
    end
    return home_point(me)
end

-- Where the group heads for a place: the place itself, or for a far one first a waypoint off the straight line
-- on the side with the weaker remembered armed enemy, which the group passes once within FLANK_REACH. `key`
-- names the place, so the waypoint is chosen once for it.
local function approach(group, threats, x, z, key, tick)
    local flank = state.flank
    if flank ~= nil and flank.key == key then
        if flank.x == nil or flank.passed then
            return x, z
        end
        if distance2(flank.x, flank.z, group.x, group.z) <= raid.FLANK_REACH * raid.FLANK_REACH then
            flank.passed = true
            return x, z
        end
        return flank.x, flank.z
    end
    flank = {key = key, passed = false}
    state.flank = flank
    local dx, dz = x - group.x, z - group.z
    local length = math.sqrt(dx * dx + dz * dz)
    if raid.FLANK_FROM <= 0 or length < raid.FLANK_FROM then
        return x, z
    end
    local mx, mz = (group.x + x) / 2, (group.z + z) / 2
    local px, pz = -dz / length * raid.FLANK_SHARE * length, dx / length * raid.FLANK_SHARE * length
    local best, best_danger = nil, math.huge
    for _, side in ipairs({1, -1}) do
        local wx, wz = inside_map(mx + side * px, mz + side * pz)
        if standable(group, wx, wz) and reachable(group, wx, wz, tick) ~= false then
            local danger = strength_near(threats, wx, wz, raid.THREAT_NEAR)
            if danger < best_danger then
                best, best_danger = {x = wx, z = wz}, danger
            end
        end
    end
    if best == nil then
        return x, z
    end
    flank.x, flank.z = best.x, best.z
    raid.counts.flanks = raid.counts.flanks + 1
    if raid.TRACE then
        print(string.format("raid: flank by %.0f,%.0f to %.0f,%.0f at tick %d", best.x, best.z, x, z, tick))
    end
    return best.x, best.z
end

-- The group goes back to Classic's tasks: the wave is spent.
local function release(reason, tick)
    local count = owned_count()
    raid.counts.released = raid.counts.released + count
    state.owned = {}
    state.orders = {}
    state.mode = "forming"
    state.first_join = nil
    if state.launched then
        state.waves = state.waves + 1
        state.launched = false
    end
    print(string.format("raid: wave %d released %d raiders at tick %d (%s)", state.waves, count, tick, reason))
end

-- Starts and metal spots in sight or near the group count as looked at.
local function mark_looked(me, group, tick)
    local reach2 = raid.LOOK_REACH * raid.LOOK_REACH
    for _, list in ipairs({state.starts, state.spots}) do
        for _, spot in ipairs(list) do
            if tick - spot.looked >= raid.LOOK_EVERY then
                local near = distance2(spot.x, spot.z, group.x, group.z) <= reach2
                if near or me:sees(math.floor(spot.x), math.floor(spot.z)) then
                    spot.looked = tick
                end
            end
        end
    end
end

-- The nearest start, else metal spot, not looked at lately, that the group reaches and has not fled.
local function look_of(group, threats, tick)
    local limit = raid.FIGHT_RATIO * group.strength
    for _, list in ipairs({state.starts, state.spots}) do
        local best, best_d2 = nil, math.huge
        for _, spot in ipairs(list) do
            if tick - spot.looked >= raid.LOOK_EVERY and not avoided(spot.x, spot.z, tick) then
                local d2 = distance2(spot.x, spot.z, group.x, group.z)
                if d2 < best_d2 and strength_near(threats, spot.x, spot.z, raid.DANGER_LEAST) <= limit
                    and reachable(group, spot.x, spot.z, tick) ~= false then
                    best, best_d2 = spot, d2
                end
            end
        end
        if best ~= nil then
            return best
        end
    end
    return nil
end

-- While forming: the land army's finished raiders join, up to SIZE.
local function recruit(me, tick)
    if tick >= raid.LIFT_UNTIL or state.waves >= raid.WAVES then
        return
    end
    local room = raid.SIZE - owned_count()
    if room <= 0 then
        return
    end
    local plan = plan_module()
    local count = squads.count(me, LAND_ARMY)
    for index = 1, count do
        if room <= 0 then
            break
        end
        local unit = me:squad_member(LAND_ARMY, index)
        if unit ~= nil and state.owned[unit.id] == nil and unit.type_index ~= nil and unit.finished == true
            and not plan.claimed(unit, tick) and raider_any(unit.type_index) then
            join(unit, tick)
            raid.counts.recruited = raid.counts.recruited + 1
            room = room - 1
        end
    end
end

local function turn(me, tick)
    if not wanted() then
        return
    end
    local group = group_now(me, tick)
    if state.mode == "forming" then
        recruit(me, tick)
        group = group_now(me, tick)
        if group.count == 0 then
            state.first_join = nil
            return
        end
        if group.count < raid.MIN and tick >= raid.LIFT_UNTIL then
            -- No more raiders are coming: the few at home go back to Classic's tasks.
            release("too few", tick)
            return
        end
        -- With fewer than SIZE, the group waits for the raiders being built, then WAIT ticks.
        local enough = group.count >= raid.SIZE
            or (group.count >= raid.MIN and pending_count() == 0 and state.first_join ~= nil
                and tick - state.first_join >= raid.WAIT)
        if tick >= raid.GO_FROM and enough then
            state.mode = "out"
            state.launched = true
            raid.counts.launches = raid.counts.launches + 1
            print(string.format("raid: wave %d out at tick %d with %d raiders (fire %.0f, hit points %.0f)", state.waves + 1,
                tick, group.count, group.fire, group.health))
        else
            local hx, hz = home_point(me)
            if hx ~= nil then
                order_all(group, "move", nil, hx, hz, tick)
            end
            return
        end
    end
    if group.count == 0 then
        -- The last raider died: the wave is spent.
        release("lost", tick)
        return
    end
    local threats = threats_now(tick)
    local limit = raid.FIGHT_RATIO * group.strength
    if state.mode == "back" then
        local threatened = strength_near(threats, group.x, group.z, raid.THREAT_NEAR) > limit
        if threatened then
            state.back_x, state.back_z = away_point(me, group, threats)
        end
        if tick < state.back_until or threatened then
            if state.back_x ~= nil then
                order_all(group, "move", nil, state.back_x, state.back_z, tick)
            end
            return
        end
        if group.count < raid.MIN then
            -- Too few to go again: they wait at home for the next raiders.
            state.mode = "forming"
            state.first_join = tick
            if state.launched then
                state.waves = state.waves + 1
                state.launched = false
            end
            return
        end
        state.mode = "out"
    end
    mark_looked(me, group, tick)
    if strength_near(threats, group.x, group.z, raid.THREAT_NEAR) > limit then
        state.mode = "back"
        state.back_until = tick + raid.BACK_TICKS
        state.avoid[#state.avoid + 1] = {x = group.x, z = group.z, until_tick = tick + raid.AVOID_TICKS}
        raid.counts.retreats = raid.counts.retreats + 1
        if raid.TRACE then
            print(string.format("raid: retreat at tick %d from %.0f,%.0f: strength %.0f against %.0f", tick, group.x,
                group.z, group.strength, strength_near(threats, group.x, group.z, raid.THREAT_NEAR)))
        end
        state.back_x, state.back_z = away_point(me, group, threats)
        state.flank = nil
        if state.back_x ~= nil then
            order_all(group, "move", nil, state.back_x, state.back_z, tick)
        end
        return
    end
    local item = target_of(group, threats, tick)
    if item ~= nil then
        local entry = item.entry
        local key = "targets_" .. TIER_NAMES[item.tier]
        if state.target ~= entry then
            state.target = entry
            raid.counts[key] = raid.counts[key] + 1
            if raid.TRACE then
                print(string.format("raid: target type %d tier %d at %.0f,%.0f tick %d", entry.type, item.tier, entry.world_x,
                    entry.world_z, tick))
            end
        end
        local seen_now = false
        if entry.handle ~= nil then
            local ok, visible = pcall(me.sees_unit, me, entry.handle)
            seen_now = ok and visible == true
        end
        if seen_now then
            order_all(group, "attack", entry.handle, nil, nil, tick)
        else
            local x, z = approach(group, threats, entry.world_x, entry.world_z, entry, tick)
            order_all(group, "move", nil, x, z, tick)
        end
        return
    end
    state.target = nil
    local spot = look_of(group, threats, tick)
    if spot ~= nil then
        if state.look ~= spot then
            state.look = spot
            raid.counts.looks = raid.counts.looks + 1
            if raid.TRACE then
                print(string.format("raid: look at %.0f,%.0f at tick %d from %.0f,%.0f", spot.x, spot.z, tick, group.x, group.z))
            end
        end
        local x, z = approach(group, threats, spot.x, spot.z, spot, tick)
        order_all(group, "move", nil, x, z, tick)
        return
    end
    release("nothing left to raid", tick)
end

-- Every turn of a live seat at a network level (plan.tick), on PHASE of every EVERY.
function raid.turn(me, tick)
    if not raid.on() or stagger.of(tick) % raid.EVERY ~= raid.PHASE then
        return
    end
    local ok, problem = pcall(turn, me, tick)
    if not ok then
        raid.fault(problem)
        if state ~= nil then
            state.owned = {}
        end
    end
end

-- One status-line part.
function raid.status()
    if not raid.active then
        return "raid off"
    end
    local c = raid.counts
    return string.format(
        "raid %s mode %s group %d pending %d waves %d launches %d retreats %d seen_top %d targets %d/%d/%d looks %d"
            .. " flanks %d kills %d/%d/%d/%d killed_metal %d lost %d joined %d recruited %d lifted %d released %d metal %d",
        raid.disabled and "fault" or (kinds == nil and "waiting" or (kinds.wanted and "on" or "idle")),
        state ~= nil and state.mode or "-",
        state ~= nil and owned_count() or 0,
        state ~= nil and pending_count() or 0,
        state ~= nil and state.waves or 0,
        c.launches, c.retreats, c.seen_top, c.targets_top, c.targets_extractor, c.targets_builder, c.looks, c.flanks,
        c.kills_top, c.kills_extractor, c.kills_builder, c.kills_other, c.killed_metal, c.lost, c.joined, c.recruited,
        c.lifted, c.released, c.spent
    )
end

return raid
