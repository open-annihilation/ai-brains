-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Build what can reach the enemy (R30, from the maintainer's watch of the
-- tracker, decision 69): ships where the water joins the bases, aircraft
-- where a canyon or a choke blocks the land, and never a land army that
-- can never cross. The package option `reach` is a choice, each value
-- keeping the rules of the one before it and adding one:
--
--   none    no rule: the production draw as the other networks steer it
--   reach   a type that cannot reach any enemy start (and whose weapons do
--           not fire across the gap that stops it) is drawn at the share
--           strong players keep for defence, a plant by what it builds
--   mix     and the draw is steered toward the share of ground, air and
--           sea that strong players keep on a map like this one, learned
--           from the archive (train/skills/reach/mix.py, lua/reachtable.lua)
--   use     and the aircraft go out as a strike group, anti-air comes into
--           the mix when the enemy flies, and the navy's group gathers
--           (the aircraft's group launches at the size strong players'
--           sorties had, strikes where little enemy anti-air is
--           remembered, and comes home when it is much reduced)
--   carry   and the transport task (transport.lua, R38) carries the units
--           that cannot reach the enemy to a place near it, and lifts an
--           enemy commander where little shoots at aircraft
--
-- The reach table. At match start the route helper (routes.lua, read as
-- rows.route_answer) says which movement families reach the nearest enemy
-- start. Each type's own numbers give its family (rows.option_family), and
-- a type of a family that does not reach is asked a second question: where
-- does its family stop, and do its weapons fire across what is left? The
-- stop is the farthest point of the straight line between the starts a
-- route from the seat's start reaches (a handful of map:route searches, one
-- a turn, after the helper has finished); the gap is what lies between it
-- and the enemy start. A type fires across when its longest ground weapon
-- (and the 640 world units of a base's edge) covers the gap.
--
-- The categories. A fighting unit is ground (g1 where it reaches or fires
-- across, g0 where it does not), air (always reaches) or sea. A plant is the
-- category of the armed units on its menu that carry the most metal. The
-- learned mix gives ground, air and sea shares of the seat's armed metal
-- from the phase of the game, the map's reach, water and the enemy's mix
-- seen so far; of the ground share, a defence share (learned too) goes to
-- types that cannot reach when others can. The production draw moves toward
-- those shares the way the strategy split moves it (plan.lua): units by the
-- draw's own mass, plants by the seat's plants started (a plant's output is
-- what the seat spends; a plant's mass is not taken to pay for another's, so
-- one that cannot be placed starves no other), so the network still picks the
-- unit.
--
-- The table follows what the seat learns of the map: a ground family an
-- enemy unit has been seen coming at the seat's start by counts as reaching
-- (reach.contacts). A unit that cannot reach is held back once the seat has
-- spent more of its armed metal on such units than the learned share and a
-- little over (a plant with nothing else on its menu waits), and a plant that
-- cannot be placed is no option to steer toward (the picks that found no site
-- are left out, as the draw leaves them out).
--
-- Everything is read from a type's numbers (facts.info, its weapons'
-- flags), the route answer, the map's facts and what the seat has seen; no
-- name of a unit, a mod or a map, and no full awareness.

local econ = require("econ")
local enemy = require("enemy")
local facts = require("facts")
local required = require("required")
local rows = require("rows")
local routes = require("routes")
local sight = require("sight")
local squads = require("squads")

local reach = {}

reach.VALUES = {"none", "reach", "mix", "use", "carry"}
local RANK = {}
for at, name in ipairs(reach.VALUES) do
    RANK[name] = at - 1
end
-- The learned mix by default since R30's AWS run (decision 74). Every value
-- past `none` reads the table (lua/reachtable.lua, packed, never committed);
-- a package without it raises (required.lua), never plays as none.
reach.DEFAULT = "mix"

reach.value = reach.DEFAULT
reach.rank = RANK[reach.DEFAULT]
reach.active = false
-- What the table worked out of the route answer, by type (cleared when the
-- answer or a gap changes).
reach.cache = {}
reach.state = nil

-- The strategy split's weight for units (plan.SPLIT_WEIGHT is 0.5 and moves
-- the draw halfway; a category the table wants is moved all the way).
reach.UNIT_WEIGHT = 1.0
-- A plant's gain on the log ratio of the share the table wants over the
-- share of plants started, and the most that ratio's log counts.
reach.PLANT_GAIN = 1.5
reach.PLANT_CAP = 2.0
reach.PLANT_DOWN = 1.0
-- The most of the draw a first plant of a kind is lifted to, and the least
-- share of the table's that kind must have for it to be lifted at all.
reach.FIRST_CAP = 0.5
reach.FIRST_FROM = 0.1
-- A category not yet started counts for this many plants in the share.
reach.PLANT_PRIOR = 0.25
-- A route is asked for the gap at most once a turn, after the helper's
-- answer and from this tick; this many steps of halving the line.
reach.PROBE_FROM = 240
reach.PROBE_STEPS = 6
-- A cell this near a point of the line may stand for it when a class can
-- enter it (cells).
reach.SNAP = 3
-- A base's edge: a weapon this far past the gap covers the enemy start.
reach.BASE_EDGE = 640
-- The enemy's units count in its mix for this many ticks after they were
-- last seen, and the mix is read again at most this often.
reach.FRESH = 3600
reach.EVERY = 90
-- Anti-air: the metal of the seat's own anti-air should reach this share of
-- the enemy aircraft's metal it remembers; the bonus grows to BONUS_AA.
reach.AA_RATIO = 1.0
reach.BONUS_AA = math.log(6)
reach.AA_FLOOR = 600
-- What shoots at aircraft only is drawn at this share of its draw while the
-- seat holds the anti-air the enemy's aircraft (and the floor) call for.
reach.AA_IDLE = 0.25
-- The units that cannot reach are held back once they are more than this
-- much over the table's share of the seat's armed metal started, and once
-- that metal is at least HOLD_FROM.
reach.HOLD_SLACK = 0.05
reach.HOLD_FROM = 400

reach.counts = {plants = 0, units = 0, aa = 0, launches = 0, strikes = 0, returns = 0, probes = 0}
-- Development: print every steered decision (off in the package).
reach.TRACE = false

-- ---------------------------------------------------------------- setup

-- The learned numbers, when the package carries them (lua/reachtable.lua).
local learned = nil
-- Forget what was made for a tick (set below, with the caches).
local target_cache_reset = function() end
local seen_cache_reset = function() end
local shore_reset = function() end
local contact_reset = function() end

local function load_table()
    local ok, found = pcall(require, "reachtable")
    if ok and type(found) == "table" and type(found.features) == "table" then
        learned = found
    else
        learned = nil
        required.fail("table", "reachtable")
    end
end

-- Reads the option (choice.setup). `network` is whether the level draws
-- from the network: at any other level no rule runs.
function reach.setup(given, network)
    local value = type(given) == "table" and given.reach or nil
    if type(value) ~= "string" or RANK[value] == nil then
        value = reach.DEFAULT
    end
    reach.value = value
    reach.rank = RANK[value]
    local hold = type(given) == "table" and tonumber(given.reach_extractors) or nil
    reach.hold_extractors = hold ~= nil and hold > 0 and math.floor(hold) or 0
    reach.active = network == true and reach.rank > 0
    reach.counts = {plants = 0, units = 0, aa = 0, launches = 0, strikes = 0, returns = 0, probes = 0}
    reach.state = nil
    reach.cache = {}
    reach.air = {attacking = false, launched = 0, target = nil, since = 0}
    target_cache_reset()
    seen_cache_reset()
    shore_reset()
    contact_reset()
    if reach.active then
        load_table()
    end
end

-- The learned table, or nil before the rules are set up.
function reach.table()
    return learned
end

-- Test hook: a table in the form reachtable.lua has.
function reach.set_table(value)
    learned = value
    target_cache_reset()
end

function reach.mix_on()
    return reach.active and reach.rank >= RANK.mix and learned ~= nil
end

function reach.use_on()
    return reach.active and reach.rank >= RANK.use
end

-- R38's transport task (transport.lua): `carry` adds it to the aircraft
-- group and the rest of `use`.
function reach.carry_on()
    return reach.active and reach.rank >= RANK.carry
end

-- ---------------------------------------------------------------- types

local function fighting(info)
    return info ~= nil and info.mobile and info.dps > 0 and not info.is_builder and not info.is_commander
end

local function plant(info)
    return facts.is_plant(info)
end

-- A type's weapons as the engine's records say: any that shoots at
-- aircraft (the rest cannot), the longest range of a weapon that shoots at
-- the ground or the sea, and whether it has one that does.
local weapon_cache = {}

local function weapons_of(type_index)
    local cached = weapon_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local found = {aa = false, ground = false, range = 0}
    local listed, record = pcall(function()
        return units ~= nil and units[type_index] or nil
    end)
    if not listed then
        record = nil
    end
    if record ~= nil then
        for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
            local name = record[slot]
            if type(name) == "string" and name ~= "" then
                local weapon = weapons[name]
                if weapon ~= nil and weapon:index() ~= 0 then
                    local range = weapon.range
                    if type(range) ~= "number" then
                        range = 0
                    end
                    local damage = weapon:damage()
                    if type(damage) ~= "number" then
                        damage = 0
                    end
                    if weapon.toairweapon == true then
                        found.aa = true
                    elseif damage > 0 or range > 0 then
                        found.ground = true
                        if range > found.range then
                            found.range = range
                        end
                    end
                end
            end
        end
    end
    weapon_cache[type_index] = found
    return found
end
reach.weapons_of = weapons_of

-- Test hook: what a type's weapons are, when the type is no engine record.
function reach.set_weapons(type_index, aa, range)
    weapon_cache[type_index] = {aa = aa == true, ground = (range or 0) > 0 and not aa, range = aa and 0 or (range or 0)}
end

-- Whether a type shoots at aircraft.
function reach.anti_air(type_index)
    return weapons_of(type_index).aa
end

-- Whether a type is armed with weapons that shoot at aircraft and nothing
-- else (a fighter, a flak vehicle, a missile tower): no use against what is
-- on the ground, so no unit that reaches or does not.
function reach.anti_air_only(type_index)
    local info = facts.info[type_index]
    if info == nil or info.dps <= 0 or info.is_commander or info.is_builder then
        return false
    end
    local found = weapons_of(type_index)
    return found.aa and not found.ground
end

-- ---------------------------------------------------------------- the table

local function distance(ax, az, bx, bz)
    return math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))
end

local GROUND_FAMILIES = {"land", "steep", "hover", "amphibious"}

local function answer_known()
    local answer = rows.route_answer
    if answer == nil or answer.known ~= 1 then
        return nil
    end
    return answer
end

-- The reach state of the seat: the route answer, the gap of each ground
-- family that does not reach (nil until probed), the probes under way.
local function state_of(answer)
    local state = reach.state
    if state ~= nil and state.answer == answer then
        return state
    end
    state = {
        answer = answer,
        gap = {},
        probe = nil,
        queue = nil,
        done = false,
        straight = nil,
        steps = 0,
    }
    if answer.own_x ~= nil and answer.enemy_x ~= nil then
        state.straight = distance(answer.own_x, answer.own_z, answer.enemy_x, answer.enemy_z)
    end
    reach.state = state
    reach.cache = {}
    return state
end

-- The movement class a family's units use (the route helper's pick), or nil.
local function class_name_of(family)
    local work = routes.work
    local picked = work ~= nil and work.picked or nil
    local cls = picked ~= nil and picked[family] or nil
    if cls == nil or type(cls.name) ~= "string" or cls.name == "" then
        return nil
    end
    return cls.name
end

-- The nearest cell within SNAP of (x, z) that `class` may enter, as a
-- world position, or nil.
local function standing(class, x, z)
    local map = game.map
    local cx, cz = math.floor(x / 16), math.floor(z / 16)
    for ring = 0, reach.SNAP do
        for dz = -ring, ring do
            for dx = -ring, ring do
                if math.max(math.abs(dx), math.abs(dz)) == ring then
                    local ok, open = pcall(map.passable, map, class, cx + dx, cz + dz)
                    if ok and type(open) == "number" and open >= 1 then
                        return {x = (cx + dx) * 16 + 8, z = (cz + dz) * 16 + 8}
                    end
                end
            end
        end
    end
    return nil
end

-- One step of the gap search for one family: halve the line between the
-- seat's start (reached) and the enemy start (not): the middle is reached
-- when the class may stand near it and a route leads there. Nil work left
-- when a family is done.
local function probe_step(state)
    local answer = state.answer
    local probe = state.probe
    if probe == nil then
        -- The next family that does not reach and has a class.
        while state.queue ~= nil and #state.queue > 0 do
            local family = table.remove(state.queue, 1)
            local name = class_name_of(family)
            if name ~= nil then
                probe = {family = family, class = name, lo = 0, hi = 1, steps = 0}
                break
            end
        end
        if probe == nil then
            state.done = true
            return
        end
        state.probe = probe
    end
    local mid = (probe.lo + probe.hi) / 2
    local x = answer.own_x + (answer.enemy_x - answer.own_x) * mid
    local z = answer.own_z + (answer.enemy_z - answer.own_z) * mid
    local reached = false
    local place = standing(probe.class, x, z)
    if place ~= nil then
        local ok, route = pcall(game.map.route, game.map, {x = answer.own_x, z = answer.own_z}, place, probe.class)
        reached = ok and route ~= nil
        reach.counts.probes = reach.counts.probes + 1
    end
    if reached then
        probe.lo = mid
    else
        probe.hi = mid
    end
    probe.steps = probe.steps + 1
    if probe.steps >= reach.PROBE_STEPS then
        state.gap[probe.family] = (state.straight or 0) * (1 - probe.lo)
        state.probe = nil
        reach.cache = {}
    end
end

-- Work for one turn: the gap searches. Called every turn at a network level
-- with the option on, after the route answer is ready.
function reach.tick(me)
    if not reach.active then
        return
    end
    local tick = me.tick or 0
    reach.send_trips(me)
    reach.release_yards(me)
    if tick > 0 and tick % 6000 == 0 then
        print("reach status tick " .. tick .. ": " .. reach.status())
    end
    local answer = answer_known()
    if answer == nil or tick < reach.PROBE_FROM then
        return
    end
    local state = state_of(answer)
    if state.done or state.straight == nil or state.straight <= 0 then
        return
    end
    if state.queue == nil then
        state.queue = {}
        local reached = answer.reach or {}
        for _, family in ipairs(GROUND_FAMILIES) do
            if (reached[family] or 0) == 0 and class_name_of(family) ~= nil then
                state.queue[#state.queue + 1] = family
            end
        end
    end
    if tick % 3 == 0 then
        probe_step(state)
    end
end

-- Whether a type of a ground family that does not reach fires across the
-- gap: its longest ground weapon and a base's edge cover what is left.
local function fires_across(type_index, family)
    local state = reach.state
    local gap = state ~= nil and state.gap[family] or nil
    if gap == nil then
        return false
    end
    return weapons_of(type_index).range + reach.BASE_EDGE >= gap
end

-- Keeping the table current as the seat learns the map: the route answer is
-- made at match start from the terrain as the engine's movement map has it,
-- and an enemy ground unit seen near the seat's own start came by a route
-- the answer may have missed (a pass a feature blocked at tick 0, a family
-- other than the picked class's). A family an enemy unit has been seen
-- coming at the seat by counts as reaching: if it comes to us, ours goes to
-- it. Seen means remembered in the last CONTACT_FRESH ticks, finished, and
-- within the seat's defence radius of its start (front.DEFEND_SHARE of the
-- way to the enemy start, at least CONTACT_LEAST world units).
reach.CONTACT_SHARE = 0.3
reach.CONTACT_LEAST = 640
reach.CONTACT_FRESH = 5400
reach.CONTACT_EVERY = 150

local contact = {tick = -1e9, key = "", families = {}}

contact_reset = function()
    contact = {tick = -1e9, key = "", families = {}}
end

-- The ground families of the enemy's armed units seen near the seat's
-- start lately: {land = true, ...}. Clears the type cache when it changes.
function reach.contacts(tick)
    if tick - contact.tick < reach.CONTACT_EVERY and tick >= contact.tick then
        return contact.families
    end
    local answer = answer_known()
    local families = {}
    if answer ~= nil and answer.own_x ~= nil then
        local span = state_of(answer).straight or 0
        local radius = math.max(reach.CONTACT_LEAST, reach.CONTACT_SHARE * span)
        local limit = radius * radius
        for _, entry in pairs(sight.memory) do
            if tick - (entry.tick or 0) <= reach.CONTACT_FRESH and (entry.build or 1) >= 0.99 then
                local info = facts.info[entry.type]
                if fighting(info) and (info.values.canfly or 0) == 0 and not reach.anti_air_only(entry.type) then
                    local dx, dz = entry.world_x - answer.own_x, entry.world_z - answer.own_z
                    if dx * dx + dz * dz <= limit then
                        local family = rows.option_family(entry.type)
                        if family == "land" or family == "steep" or family == "hover" or family == "amphibious" then
                            families[family] = true
                        end
                    end
                end
            end
        end
    end
    local names = {}
    for family in pairs(families) do
        names[#names + 1] = family
    end
    table.sort(names)
    local key = table.concat(names, ",")
    if key ~= contact.key then
        reach.cache = {}
        target_cache_reset()
        if reach.TRACE then
            print(string.format("reach trace contact tick %d families %s", tick, key))
        end
    end
    contact = {tick = tick, key = key, families = families}
    return families
end

-- A type's reach: its category ("g1", "g0", "air" or "sea", nil for a type
-- that is no fighting unit), whether it reaches an enemy start by its
-- family's route (`reaches`), whether it fires across the gap (`fires`),
-- and the gap its family stops at (nil when it reaches or is not probed).
function reach.reach_of(type_index)
    local info = facts.info[type_index]
    if not fighting(info) then
        return nil
    end
    local answer = answer_known()
    if answer == nil then
        return nil
    end
    local cached = reach.cache[type_index]
    if cached ~= nil then
        return cached
    end
    local values = info.values
    local family = rows.option_family(type_index)
    local out
    if reach.anti_air_only(type_index) then
        out = {cat = "aa", reaches = 1, fires = false}
    elseif (values.canfly or 0) ~= 0 or family == "air" then
        out = {cat = "air", reaches = 1, fires = false}
    elseif family == "ship" or (values.min_water_depth or 0) > 0 then
        out = {cat = "sea", reaches = rows.option_reaches(type_index), fires = false}
    else
        local reached = family == "none" and 1 or rows.option_reaches(type_index)
        if reached == 0 and contact.families[family] then
            reached = 1
        end
        local fires = false
        local gap = nil
        if reached == 0 then
            local state = state_of(answer)
            gap = state.gap[family]
            fires = fires_across(type_index, family)
        end
        out = {cat = (reached == 1 or fires) and "g1" or "g0", reaches = reached, fires = fires, gap = gap, family = family}
    end
    reach.cache[type_index] = out
    return out
end

-- What a plant builds: the share of the metal of the armed units on its
-- menu that is ground that reaches (g1), ground that does not (g0), air and
-- sea; nil for a plant with none. A kbot lab that builds tanks and one
-- kbot that climbs is mostly g0 and a little g1.
local CATEGORIES = {"g1", "g0", "air", "sea"}

function reach.plant_mix(type_index)
    local info = facts.info[type_index]
    if not plant(info) or not info.menu or #info.menu == 0 or not facts.menus_ready then
        return nil
    end
    local answer = answer_known()
    if answer == nil then
        return nil
    end
    local key = "p" .. type_index
    local cached = reach.cache[key]
    if cached ~= nil then
        return cached or nil
    end
    local metal = {g1 = 0, g0 = 0, air = 0, sea = 0}
    local total = 0
    for _, option in ipairs(info.menu) do
        local made = reach.reach_of(option)
        if made ~= nil and made.cat ~= "aa" then
            local cost = math.max(1, facts.info[option].cost_m)
            metal[made.cat] = metal[made.cat] + cost
            total = total + cost
        end
    end
    local out = false
    if total > 0 then
        out = {}
        for _, cat in ipairs(CATEGORIES) do
            out[cat] = metal[cat] / total
        end
    end
    reach.cache[key] = out
    return out or nil
end

-- A fighting unit's category, or a plant's mix of them: (cat, nil) for a
-- unit, (nil, mix) for a plant, nothing for any other type.
local function category_of(type_index)
    local made = reach.reach_of(type_index)
    if made ~= nil then
        return made.cat, nil
    end
    local mix = reach.plant_mix(type_index)
    if mix ~= nil then
        return nil, mix
    end
    return nil, nil
end
reach.category_of = category_of

-- ---------------------------------------------------------------- the enemy

local seen_cache = {tick = -1e9, air = 0, sea = 0, ground = 0}
seen_cache_reset = function()
    seen_cache = {tick = -1e9, air = 0, sea = 0, ground = 0}
end

-- What the seat remembers of the enemy's fighting units seen lately: the
-- metal of the aircraft, the ships and the rest.
function reach.seen_mix(tick)
    if tick - seen_cache.tick < reach.EVERY and tick >= seen_cache.tick then
        return seen_cache
    end
    local air, sea, ground = 0, 0, 0
    for _, entry in pairs(sight.memory) do
        if tick - (entry.tick or 0) <= reach.FRESH and (entry.build or 1) >= 0.99 then
            local info = facts.info[entry.type]
            if fighting(info) then
                local metal = math.max(1, info.cost_m)
                local role = enemy.role_of(entry.type)
                if role == "air" then
                    air = air + metal
                elseif role == "ship" then
                    sea = sea + metal
                else
                    ground = ground + metal
                end
            end
        end
    end
    seen_cache = {tick = tick, air = air, sea = sea, ground = ground}
    return seen_cache
end

-- ---------------------------------------------------------------- the model

local function clamp(value, low, high)
    if value < low then
        return low
    elseif value > high then
        return high
    end
    return value
end

-- The inputs the table's features name, from the route answer, the map's
-- facts and what the enemy has been seen to field.
function reach.features(tick)
    local answer = answer_known()
    if answer == nil then
        return nil
    end
    reach.contacts(tick)
    local reached = answer.reach or {}
    local map = facts.map or {}
    local seen = contact.families
    local land = (reached.land or 0) == 1 and 1 or (seen.land and 1 or 0)
    local steep = (reached.steep or 0) == 1 and 1 or (seen.steep and 1 or 0)
    local ground = math.max(land, steep, (reached.hover or 0) == 1 and 1 or (seen.hover and 1 or 0),
        (reached.amphibious or 0) == 1 and 1 or (seen.amphibious and 1 or 0))
    local shared = answer.sea_shared or 0
    local harbour = answer.harbour or -1
    local enemy_harbour = answer.enemy_harbour or -1
    local cut = learned ~= nil and learned.harbour_cut or rows.HARBOUR_CUT
    local near = shared == 1 and harbour >= 0 and enemy_harbour >= 0 and harbour <= cut and enemy_harbour <= cut
    local seen = reach.seen_mix(tick)
    local total = seen.air + seen.sea + seen.ground
    local values = {
        reach_ground = ground,
        reach_land = land,
        reach_steep = steep,
        reach_ship = shared,
        near_harbours = near and 1 or 0,
        own_harbour = harbour >= 0 and 1 or 0,
        enemy_harbour = enemy_harbour >= 0 and 1 or 0,
        no_reach = (ground == 0 and shared == 0) and 1 or 0,
        detour = land == 1 and clamp((answer.land_ratio or 0) - 1, 0, 2) or 0,
        route_water = clamp(answer.water or 0, 0, 1),
        map_water = clamp((map.water_share or 0) / 100, 0, 1),
        start_water = clamp(map.start_water or 0, 0, 1),
        enemy_air = total > 0 and seen.air / total or 0,
        enemy_sea = total > 0 and seen.sea / total or 0,
        team = (map.seats or 2) > 2 and 1 or 0,
    }
    return values
end

-- One phase's ground, air and sea shares for the inputs.
local function phase_shares(model, phase, values)
    local limit = model.limit or 6
    local air = model.air.intercepts[phase] or 0
    local sea = model.sea.intercepts[phase] or 0
    for at, name in ipairs(model.features) do
        local value = values[name] or 0
        air = air + (model.air.weights[at] or 0) * value
        sea = sea + (model.sea.weights[at] or 0) * value
    end
    air = clamp(air, -limit, limit)
    sea = clamp(sea, -limit, limit)
    local top = math.max(0, air, sea)
    local g, a, s = math.exp(-top), math.exp(air - top), math.exp(sea - top)
    local sum = g + a + s
    return {g / sum, a / sum, s / sum}
end

-- The shares for a minute: each phase's, blended linearly between the
-- phases' midpoints (before the first and after the last, that phase's).
function reach.shares(model, minute, values)
    local marks = model.phase_minutes
    local count = #marks
    if minute <= marks[1] then
        return phase_shares(model, 1, values)
    elseif minute >= marks[count] then
        return phase_shares(model, count, values)
    end
    for at = 1, count - 1 do
        if minute <= marks[at + 1] then
            local blend = (minute - marks[at]) / (marks[at + 1] - marks[at])
            local low, high = phase_shares(model, at, values), phase_shares(model, at + 1, values)
            return {
                low[1] + (high[1] - low[1]) * blend,
                low[2] + (high[2] - low[2]) * blend,
                low[3] + (high[3] - low[3]) * blend,
            }
        end
    end
    return phase_shares(model, count, values)
end

-- The seat's categories the match has: whether any type of the seat's
-- menus is a ground unit that reaches (g1), counted once the menus are
-- loaded and kept.
local function has_reaching_ground()
    local cached = reach.cache.ground_reaches
    if cached ~= nil then
        return cached
    end
    local found = false
    for index = 1, facts.count do
        local made = reach.reach_of(index)
        if made ~= nil and made.cat == "g1" then
            found = true
            break
        end
    end
    if facts.menus_ready then
        reach.cache.ground_reaches = found
    end
    return found
end

-- The target share of each category now: {g1, g0, air, sea}, or nil. Kept
-- for the tick it was made on.
local target_cache = {tick = -1, targets = nil}
target_cache_reset = function()
    target_cache = {tick = -1, targets = nil}
end

function reach.targets(tick)
    if target_cache.tick == tick then
        return target_cache.targets
    end
    local out = reach.targets_now(tick)
    target_cache = {tick = tick, targets = out}
    return out
end

function reach.targets_now(tick)
    local values = reach.features(tick)
    if values == nil then
        return nil
    end
    local nonreach = learned ~= nil and learned.nonreach_ground or nil
    if learned == nil or nonreach == nil then
        return nil
    end
    local shares = reach.shares(learned, tick / 1800, values)
    local ground = shares[1]
    local out
    if has_reaching_ground() then
        out = {g1 = ground * (1 - nonreach), g0 = ground * nonreach, air = shares[2], sea = shares[3]}
    else
        out = {g1 = 0, g0 = ground, air = shares[2], sea = shares[3]}
    end
    return out, values
end

-- A place in world units as an order's point.
local function raw_point(x, z)
    return {x = fixed.raw(math.floor(x * 65536)), y = fixed.raw(0), z = fixed.raw(math.floor(z * 65536))}
end

-- ---------------------------------------------------------------- the draw

-- The plants the seat started, by what they build (a plant counts for its
-- mix), and how many.
local function plant_counts()
    local counts = {g1 = 0, g0 = 0, air = 0, sea = 0}
    local total = 0
    for type_index, count in pairs(econ.started) do
        if count > 0 then
            local mix = reach.plant_mix(type_index)
            if mix ~= nil then
                for _, cat in ipairs(CATEGORIES) do
                    counts[cat] = counts[cat] + count * mix[cat]
                end
                total = total + count
            end
        end
    end
    return counts, total
end

-- The armed metal the seat has started, by category: what it has spent on
-- ground that reaches, ground that does not, air and sea (what shoots at
-- aircraft only, and what is no fighting unit, are left out).
local army_cache = {tick = -1, value = nil}

function reach.army_metal(tick)
    if army_cache.tick == tick and army_cache.value ~= nil then
        return army_cache.value
    end
    local metal = {g1 = 0, g0 = 0, air = 0, sea = 0, total = 0}
    for type_index, count in pairs(econ.started) do
        if count > 0 then
            local made = reach.reach_of(type_index)
            if made ~= nil and made.cat ~= "aa" then
                local spent = count * math.max(1, facts.info[type_index].cost_m)
                metal[made.cat] = metal[made.cat] + spent
                metal.total = metal.total + spent
            end
        end
    end
    army_cache = {tick = tick, value = metal}
    return metal
end

-- How far the seat's anti-air (what it started that shoots at aircraft)
-- falls short of what it should hold, 0 to 1: the aircraft it remembers the
-- enemy fielding, at least AA_FLOOR metal.
local function anti_air_need(tick)
    local seen = reach.seen_mix(tick)
    local own = 0
    for type_index, count in pairs(econ.started) do
        if count > 0 and reach.anti_air(type_index) then
            local info = facts.info[type_index]
            if info ~= nil and info.dps > 0 and not info.is_commander and not info.is_builder then
                own = own + count * math.max(1, info.cost_m)
            end
        end
    end
    local want = math.max(seen.air * reach.AA_RATIO, reach.AA_FLOOR)
    return clamp((want - own) / want, 0, 1)
end

-- The scores steered toward the share of ground, air and sea the table
-- wants and, from `reach`, with what cannot reach drawn at the defence
-- share. A new list when it moves anything; `scores` itself otherwise.
-- Measurement option `reach_extractors`: the seat's extractors (started or standing) before the mix steers.
local function extractors_held(me)
    local count = 0
    local list = me:units()
    for index = 1, #list do
        local info = facts.info[list[index].type_index or 0]
        if info ~= nil and info.extractor then
            count = count + 1
        end
    end
    return count
end

function reach.steer(decision, scores, me, left)
    if not reach.active or decision == nil or scores == nil or reach.rank < RANK.reach then
        return scores
    end
    if (reach.hold_extractors or 0) > 0 and me ~= nil and extractors_held(me) < reach.hold_extractors then
        return scores
    end
    local ok, steered = pcall(reach.steer_scores, decision, scores, me, left)
    if ok then
        if reach.TRACE and steered ~= scores then
            local parts = {}
            for at = 1, #scores do
                if steered[at] ~= scores[at] then
                    parts[#parts + 1] = string.format("%d:%.2f>%.2f", decision.options[at], scores[at], steered[at])
                end
            end
            print("reach trace scores " .. table.concat(parts, " "))
        end
        return steered
    end
    reach.active = false
    print("reach: turned off: " .. tostring(steered))
    return scores
end

-- The factor the defence share puts on a plant's draw: its g0 part is
-- drawn at `nonreach` of what it was.
local function plant_defence_factor(mix, nonreach)
    return (1 - mix.g0) + mix.g0 * nonreach
end

-- `left` names the options the builder is not offered now (a pick that
-- found no site lately: type -> the tick): they are no option to steer
-- toward or to take mass from, as the draw will leave them out.
function reach.steer_scores(decision, scores, me, left)
    local tick = me ~= nil and me.tick or 0
    reach.contacts(tick)
    local count = #scores
    local cats, mixes = {}, {}
    local present_units, present_plants = {}, {}
    local any = false
    local function offered(at)
        return scores[at] > -math.huge and not (left ~= nil and left[decision.options[at]] ~= nil)
    end
    local best = -math.huge
    for at = 1, count do
        if offered(at) and scores[at] > best then
            best = scores[at]
        end
    end
    if best == -math.huge then
        return scores
    end
    for at = 1, count do
        if offered(at) then
            local cat, mix = category_of(decision.options[at])
            if cat == "aa" then
                cat = nil
            end
            if cat ~= nil then
                cats[at] = cat
                any = true
                present_units[cat] = (present_units[cat] or 0) + 1
            elseif mix ~= nil then
                mixes[at] = mix
                any = true
                for _, name in ipairs(CATEGORIES) do
                    if mix[name] > 0 then
                        present_plants[name] = (present_plants[name] or 0) + 1
                    end
                end
            end
        end
    end
    local out = nil
    local function shift(at, amount)
        if out == nil then
            out = {}
            for index = 1, count do
                out[index] = scores[index]
            end
        end
        out[at] = out[at] + amount
    end
    if reach.use_on() then
        -- Anti-air comes into the mix when the enemy flies, and stays out of it when the seat holds what
        -- it needs: what shoots at aircraft only is drawn at AA_IDLE of its draw once the need is met.
        local need = anti_air_need(tick)
        local moved = false
        for at = 1, count do
            local option = decision.options[at]
            if scores[at] > -math.huge and reach.anti_air(option) then
                local info = facts.info[option]
                if info ~= nil and info.dps > 0 and not info.is_commander and not info.is_builder then
                    if need > 0 then
                        shift(at, reach.BONUS_AA * need)
                        moved = true
                    elseif reach.anti_air_only(option) then
                        shift(at, math.log(reach.AA_IDLE))
                        moved = true
                    end
                end
            end
        end
        if moved then
            reach.counts.aa = reach.counts.aa + 1
        end
    end
    if not any then
        return out or scores
    end
    local nonreach = learned ~= nil and learned.nonreach_ground or nil
    -- What cannot reach keeps the defence share. The mass of the units on the
    -- menu, and of its plants, stays what it was (a menu of nothing else
    -- moves nothing): what the types that do not reach lose goes to those
    -- that do.
    local function defence_share()
        if nonreach == nil or nonreach <= 0 or nonreach >= 1 then
            return
        end
        for _, group in ipairs({"units", "plants"}) do
            local factors, before, after = {}, 0, 0
            for at = 1, count do
                local factor = nil
                if group == "units" and cats[at] ~= nil then
                    factor = cats[at] == "g0" and nonreach or 1
                elseif group == "plants" and mixes[at] ~= nil then
                    factor = plant_defence_factor(mixes[at], nonreach)
                end
                if factor ~= nil then
                    factors[at] = factor
                    local weight = math.exp((out or scores)[at] - best)
                    before = before + weight
                    after = after + weight * factor
                end
            end
            if before > 0 and after > 0 and after < before then
                local keep = math.log(before / after)
                for at, factor in pairs(factors) do
                    shift(at, math.log(factor) + keep)
                end
            end
        end
    end
    if reach.rank == RANK.reach then
        defence_share()
        return out or scores
    end
    local targets = reach.targets(tick)
    if reach.TRACE then
        local parts = {}
        for at = 1, count do
            if cats[at] ~= nil then
                parts[#parts + 1] = string.format("%d:%s", decision.options[at], cats[at])
            elseif mixes[at] ~= nil then
                local mix = mixes[at]
                parts[#parts + 1] = string.format("%d:P(%.1f/%.1f/%.1f/%.1f)", decision.options[at], mix.g1, mix.g0, mix.air, mix.sea)
            end
        end
        print(string.format("reach trace tick %d targets %s options %s", tick,
            targets and string.format("g1 %.2f g0 %.2f air %.2f sea %.2f", targets.g1, targets.g0, targets.air, targets.sea) or "none",
            table.concat(parts, " ")))
    end
    if targets == nil then
        defence_share()
        return out or scores
    end
    -- The share of ground that cannot reach: once the seat has spent more on
    -- it than the table's share of its armed metal (and a little over), the
    -- units that cannot reach are left out of the draw, and a plant that
    -- builds nothing else waits (choice.pick backs it off).
    local army_before = 0
    for at = 1, count do
        if cats[at] ~= nil then
            army_before = army_before + math.exp((out or scores)[at] - best)
        end
    end
    if reach.HOLD_SLACK ~= nil and (targets.g0 or 0) >= 0 then
        local spent = reach.army_metal(tick)
        if reach.TRACE then
            local present = false
            for at = 1, count do
                if cats[at] == "g0" then
                    present = true
                end
            end
            if present then
                print(string.format("reach trace hold tick %d g0 %.0f g1 %.0f air %.0f sea %.0f total %.0f target g0 %.3f", tick, spent.g0, spent.g1, spent.air, spent.sea, spent.total, targets.g0))
            end
        end
        if spent.total >= reach.HOLD_FROM and spent.g0 / spent.total > targets.g0 + reach.HOLD_SLACK then
            local held = false
            for at = 1, count do
                if cats[at] == "g0" then
                    shift(at, -math.huge)
                    cats[at] = nil
                    held = true
                end
            end
            if held then
                reach.counts.held = (reach.counts.held or 0) + 1
            end
        end
    end
    -- Units: the draw's own mass of each category moves to the target.
    present_units = {}
    for at = 1, count do
        if cats[at] ~= nil then
            present_units[cats[at]] = true
        end
    end
    local unit_cats = 0
    for _ in pairs(present_units) do
        unit_cats = unit_cats + 1
    end
    if unit_cats >= 2 then
        local mass, total, wanted = {}, 0, 0
        for at = 1, count do
            if cats[at] ~= nil then
                local weight = math.exp((out or scores)[at] - best)
                mass[cats[at]] = (mass[cats[at]] or 0) + weight
                total = total + weight
            end
        end
        for cat in pairs(present_units) do
            wanted = wanted + (targets[cat] or 0)
        end
        if total > 0 and wanted > 0 then
            for at = 1, count do
                local cat = cats[at]
                if cat ~= nil and mass[cat] > 0 then
                    local target = (targets[cat] or 0) / wanted
                    local share = mass[cat] / total
                    local gain
                    if target <= 0 then
                        gain = math.log(1e-3)
                    else
                        gain = reach.UNIT_WEIGHT * (math.log(target) - math.log(share))
                    end
                    shift(at, gain)
                end
            end
            reach.counts.units = reach.counts.units + 1
        end
    end
    -- What the held units lose goes to the units that remain, not to the
    -- builders and scouts on the menu: the army's share of the draw is the
    -- plan's (plan.lua).
    local army_after = 0
    for at = 1, count do
        if cats[at] ~= nil then
            army_after = army_after + math.exp((out or scores)[at] - best)
        end
    end
    if army_after > 0 and army_before > army_after * (1 + 1e-9) then
        local keep = math.log(army_before / army_after)
        for at = 1, count do
            if cats[at] ~= nil then
                shift(at, keep)
            end
        end
    end
    -- Plants: what the seat's plants started build, by category, against the
    -- target. A plant's gain is its mix's: a category the seat's plants fall
    -- short of is drawn more often (the log of the ratio, at most PLANT_CAP,
    -- times PLANT_GAIN), one they exceed less (at most PLANT_DOWN). The plants
    -- the network or the water rule has weighed down are not starved by
    -- another kind that cannot be placed: a plant's mass is not taken to pay
    -- for another's.
    local plant_cats = 0
    for _ in pairs(present_plants) do
        plant_cats = plant_cats + 1
    end
    if plant_cats >= 1 then
        local counts, total = plant_counts()
        local wanted = 0
        for cat in pairs(present_plants) do
            wanted = wanted + (targets[cat] or 0)
        end
        if wanted > 0 then
            local gain_of = {}
            local share_base = total + reach.PLANT_PRIOR * plant_cats
            for cat in pairs(present_plants) do
                local target = (targets[cat] or 0) / wanted
                local have = (counts[cat] + reach.PLANT_PRIOR) / share_base
                if target <= 0 then
                    gain_of[cat] = -reach.PLANT_DOWN * reach.PLANT_GAIN
                else
                    gain_of[cat] = reach.PLANT_GAIN * clamp(math.log(target) - math.log(have), -reach.PLANT_DOWN, reach.PLANT_CAP)
                end
            end
            local moved = false
            for at = 1, count do
                local mix = mixes[at]
                if mix ~= nil then
                    local gain = 0
                    for cat, value in pairs(gain_of) do
                        gain = gain + mix[cat] * value
                    end
                    shift(at, gain)
                    moved = true
                end
            end
            if moved then
                reach.counts.plants = reach.counts.plants + 1
            end
            -- The first plant of a kind the table wants: air and sea are what the
            -- network rarely builds in time (and on a map where nothing reaches,
            -- the ground plant that defence needs), and a plant's gain can only
            -- multiply a draw of next to nothing. Until the seat has started one,
            -- it is drawn with at least the share the table wants of that kind,
            -- among the plants offered (a mass of this share of the draw).
            local lifts, floors = {}, {}
            for at = 1, count do
                local mix = mixes[at]
                if mix ~= nil then
                    local cat = nil
                    for _, name in ipairs(CATEGORIES) do
                        if mix[name] >= 0.5 then
                            cat = name
                        end
                    end
                    local share = (targets[cat or "air"] or 0) / wanted
                    if cat ~= nil and counts[cat] < 0.5 and share >= reach.FIRST_FROM then
                        lifts[#lifts + 1] = at
                        floors[at] = math.min(reach.FIRST_CAP, share)
                    end
                end
            end
            if #lifts > 0 then
                local lifted = {}
                for _, at in ipairs(lifts) do
                    lifted[at] = true
                end
                local rest = 0
                for at = 1, count do
                    if offered(at) and not lifted[at] then
                        rest = rest + math.exp((out or scores)[at] - best)
                    end
                end
                if rest > 0 then
                    for _, at in ipairs(lifts) do
                        local need = floors[at] / (1 - floors[at]) * rest
                        local have = math.exp((out or scores)[at] - best)
                        if need > have then
                            shift(at, math.log(need / have))
                            reach.counts.firsts = (reach.counts.firsts or 0) + 1
                        end
                    end
                end
            end
        end
    end
    return out or scores
end

-- Whether the rules left no option in the draw: only when the option holds
-- units back (a list of scores that was not already empty).
function reach.nothing_left(scores)
    if not reach.active then
        return false
    end
    for at = 1, #scores do
        if scores[at] > -math.huge then
            return false
        end
    end
    return #scores > 0
end

-- ---------------------------------------------------------------- the shore

-- Where there is no ship water within the route helper's search of the
-- start, a shipyard has nowhere to stand: without full awareness a site on
-- ground the seat has not explored is refused, and the sea is far. When a
-- mobile builder's pick for a shipyard finds no site, that builder is sent
-- to the nearest shore, which it explores on the way; its next picks are
-- made there. A shore is the nearest water a ship can sail, with land the
-- builder's class can enter beside it and a route to it.
reach.SHORE_STEP = 8
reach.SHORE_TRIES = 3
reach.TRIP_EVERY = 3600
reach.SHORE_RING = 10
reach.SHORE_SHARE = 0.1

local trips = {}
local shore = {done = false, spots = nil, found = nil}
-- The builders to send at the start of the next turn (a pick that found no
-- site is drawn again in the same turn, and the builder's next order would
-- replace the trip), and those on their way: builder id -> {x, z, until}.
local pending = {}
local holds = {}
-- Builders ordered to build a yard: builder id -> {unit, tick, pick, started}.
local yards = {}
shore_reset = function()
    trips = {}
    shore = {done = false, spots = nil, found = nil}
    pending = {}
    holds = {}
    yards = {}
end
-- A builder arrives within this many world units of the shore, or is given up
-- on after this many ticks.
reach.TRIP_NEAR = 256
reach.TRIP_HOLD = 2400

function reach.movement_class(type_index)
    local ok, record = pcall(function()
        return units[type_index]
    end)
    if not ok or record == nil then
        return nil
    end
    local name = record.movementclass
    if type(name) == "string" and name ~= "" then
        return name
    end
    return nil
end

-- The water cells a ship may sail, a coarse grid, nearest first to a place.
local function water_spots(from_x, from_z)
    local map = game.map
    local ship = class_name_of("ship")
    if ship == nil or map == nil then
        return {}
    end
    local width = map.width or 0
    local height = map:height() or 0
    local spots = {}
    for cz = 2, height - 2, reach.SHORE_STEP do
        for cx = 2, width - 2, reach.SHORE_STEP do
            local ok, open = pcall(map.passable, map, ship, cx, cz)
            if ok and type(open) == "number" and open >= 1 then
                local dx, dz = cx * 16 + 8 - from_x, cz * 16 + 8 - from_z
                spots[#spots + 1] = {cx = cx, cz = cz, d = dx * dx + dz * dz}
            end
        end
    end
    table.sort(spots, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        if a.cz ~= b.cz then
            return a.cz < b.cz
        end
        return a.cx < b.cx
    end)
    return spots
end

-- Land a class may enter beside a water spot, or nil.
local function land_beside(class, spot)
    local map = game.map
    for ring = 1, reach.SHORE_RING do
        for dz = -ring, ring do
            for dx = -ring, ring do
                if math.max(math.abs(dx), math.abs(dz)) == ring then
                    local ok, open = pcall(map.passable, map, class, spot.cx + dx, spot.cz + dz)
                    if ok and type(open) == "number" and open >= 1 then
                        return {x = (spot.cx + dx) * 16 + 8, z = (spot.cz + dz) * 16 + 8}
                    end
                end
            end
        end
    end
    return nil
end

-- The nearest shore a builder of this class reaches, from where it stands:
-- {x, z} in world units, or nil (asked again on a later call while routes
-- are still to be tried).
function reach.find_shore(class, from_x, from_z)
    if shore.found ~= nil and shore.class == class then
        return shore.found
    end
    if shore.spots == nil or shore.class ~= class then
        shore = {done = false, spots = water_spots(from_x, from_z), at = 1, class = class, found = nil}
    end
    if shore.done then
        return nil
    end
    local tried = 0
    local spots = shore.spots
    while shore.at <= #spots and tried < reach.SHORE_TRIES do
        local land = land_beside(class, spots[shore.at])
        shore.at = shore.at + 1
        if land ~= nil then
            tried = tried + 1
            local ok, route = pcall(game.map.route, game.map, {x = math.floor(from_x), z = math.floor(from_z)}, land, class)
            if ok and route ~= nil then
                shore.found = land
                return land
            end
        end
    end
    if shore.at > #spots then
        shore.done = true
    end
    return nil
end

-- A pick that found no site (choice.ordered): if it is a shipyard, the
-- builder is mobile and no sea plant stands, the builder goes to the shore.
function reach.no_site(seat, builder, pick)
    if not reach.use_on() or builder == nil then
        return false
    end
    local info = facts.info[builder.type_index or 0]
    if info == nil or not info.mobile or not info.is_builder or info.is_commander then
        return false
    end
    local mix = reach.plant_mix(pick)
    if mix == nil or mix.sea < 0.5 then
        return false
    end
    local tick = seat.me.tick or 0
    reach.contacts(tick)
    local answer = answer_known()
    if answer == nil or (answer.harbour or -1) >= 0 then
        return false
    end
    local last = trips[builder.id]
    if last ~= nil and tick - last < reach.TRIP_EVERY then
        return false
    end
    for type_index, count in pairs(econ.started) do
        local made = count > 0 and reach.plant_mix(type_index) or nil
        if made ~= nil and made.sea >= 0.5 then
            return false
        end
    end
    local targets = reach.targets(tick)
    if targets == nil or targets.sea < reach.SHORE_SHARE then
        return false
    end
    local class = reach.movement_class(builder.type_index)
    local position = builder.position
    if class == nil or type(position) ~= "table" then
        return false
    end
    local x, z = squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536
    local spot = reach.find_shore(class, x, z)
    if spot == nil then
        return false
    end
    trips[builder.id] = tick
    pending[builder.id] = {unit = builder, x = spot.x, z = spot.z, pick = pick}
    return true
end

-- At the start of a turn: send the builders whose shipyard found no site
-- last turn, and let go of those that have arrived or whose time is up.
function reach.send_trips(me)
    local tick = me.tick or 0
    for id, trip in pairs(pending) do
        pending[id] = nil
        local ok = pcall(trip.unit.move, trip.unit, raw_point(trip.x, trip.z), false)
        if ok then
            holds[id] = {x = trip.x, z = trip.z, until_tick = tick + reach.TRIP_HOLD, pick = trip.pick}
            reach.counts.trips = (reach.counts.trips or 0) + 1
            if reach.TRACE then
                print(string.format("reach trip tick %d builder %d to %.0f,%.0f", tick, id, trip.x, trip.z))
            end
        end
    end
end

-- The site check the engine gives a building (place.lua's), a hook for the test.
function reach.site_check(type_index, cell_x, cell_z)
    return brain.site(type_index, cell_x, cell_z, 0, "site") == true
end

-- A cell a building of this type may stand on near a place, nearest first, or
-- nil: the search the site search of place.lua makes at random, made here in
-- rings around the builder, which has just explored the shore.
reach.YARD_RING = 14

function reach.yard_site(type_index, x, z)
    local cx0, cz0 = math.floor(x / 16), math.floor(z / 16)
    for ring = 1, reach.YARD_RING do
        for dz = -ring, ring do
            for dx = -ring, ring do
                if math.max(math.abs(dx), math.abs(dz)) == ring then
                    local ok, fits = pcall(reach.site_check, type_index, cx0 + dx, cz0 + dz)
                    if ok and fits then
                        return cx0 + dx, cz0 + dz
                    end
                end
            end
        end
    end
    return nil
end

-- Whether a class may stand on a cell (a hook for the test).
function reach.land_open(class, cx, cz)
    local ok, open = pcall(game.map.passable, game.map, class, cx, cz)
    return ok and type(open) == "number" and open >= 1
end

-- The land nearest a site on the way from it toward a place: the first cell a
-- class may stand on, walking from the site's middle back toward (x, z), in
-- world units, or nil. A land builder builds only what is within its reach
-- of where it stands, and a yard wants deep water, so the nearest site there
-- is can be past it.
function reach.land_toward(class, sx, sz, x, z)
    local length = math.sqrt((x - sx) * (x - sx) + (z - sz) * (z - sz))
    if length < 1 then
        return nil
    end
    local steps = math.floor(length / 8)
    for step = 1, steps do
        local px = sx + (x - sx) * step * 8 / length
        local pz = sz + (z - sz) * step * 8 / length
        if reach.land_open(class, math.floor(px / 16), math.floor(pz / 16)) then
            return {x = math.floor(px), z = math.floor(pz)}
        end
    end
    return nil
end

-- The builder is within this many world units of a yard's middle: its own
-- reach and half the yard's width, past which a land builder cannot build it.
reach.YARD_NEAR = 176
reach.YARD_STAGES = 3
-- A builder that has not started its yard this long after the order is
-- stopped.
reach.YARD_WAIT = 1200

-- At the shore: the shipyard whose pick found no site is ordered on the
-- nearest site there is, as construction.lua orders a build (the point is
-- the footprint's middle, in 16.16 counts); when that site is past the
-- builder's reach, the builder first goes to the land nearest it. Returns
-- "built", "moved" or false.
local function build_yard(builder, hold, tick)
    local pick = hold.pick
    local info = facts.info[pick]
    local position = builder.position
    if info == nil or type(position) ~= "table" then
        return false
    end
    local x, z = squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536
    local cx, cz = reach.yard_site(pick, x, z)
    if cx == nil then
        return false
    end
    local fx, fz = info.values.footprint_x or 0, info.values.footprint_z or 0
    local sx, sz = cx * 16 + fx * 8, cz * 16 + fz * 8
    local stage = hold.stage or 1
    if math.sqrt((sx - x) * (sx - x) + (sz - z) * (sz - z)) > reach.YARD_NEAR and stage < reach.YARD_STAGES then
        local class = reach.movement_class(builder.type_index)
        local land = class ~= nil and reach.land_toward(class, sx, sz, x, z) or nil
        if land ~= nil and (land.x - x) * (land.x - x) + (land.z - z) * (land.z - z) > 48 * 48 then
            local ok = pcall(builder.move, builder, raw_point(land.x, land.z), false)
            if ok then
                holds[builder.id] = {x = land.x, z = land.z, until_tick = tick + reach.TRIP_HOLD, pick = pick, stage = stage + 1}
                return "moved"
            end
        end
    end
    local at = {
        x = fixed.raw((fx + cx * 2) << 19),
        y = fixed.raw(squads.raw_of(position.y)),
        z = fixed.raw((fz + cz * 2) << 19),
    }
    local ok, accepted = pcall(builder.build, builder, pick, at)
    if ok and accepted == true then
        reach.counts.yards = (reach.counts.yards or 0) + 1
        yards[builder.id] = {unit = builder, tick = tick, pick = pick, started = econ.started[pick] or 0}
        return "built"
    end
    return false
end

-- Whether a builder is on its way to the shore: it draws no pick until it
-- is there. On arrival it is given its shipyard where the shore has a site.
function reach.holding(builder, tick)
    local hold = holds[builder.id]
    if hold == nil then
        return false
    end
    if tick >= hold.until_tick then
        holds[builder.id] = nil
        return false
    end
    local position = builder.position
    if type(position) == "table" then
        local dx = squads.raw_of(position.x) / 65536 - hold.x
        local dz = squads.raw_of(position.z) / 65536 - hold.z
        if dx * dx + dz * dz <= reach.TRIP_NEAR * reach.TRIP_NEAR then
            holds[builder.id] = nil
            if hold.pick ~= nil then
                local done = build_yard(builder, hold, tick)
                if done ~= false then
                    -- Busy with the yard, or on the way to the land beside its
                    -- site: no pick this turn.
                    return true
                end
            end
            return false
        end
    end
    return true
end

-- A builder ordered to build a yard that has not started it after YARD_WAIT
-- ticks cannot get to it: it is stopped, and picks as it would.
function reach.release_yards(me)
    local tick = me.tick or 0
    for id, yard in pairs(yards) do
        if tick - yard.tick >= reach.YARD_WAIT then
            yards[id] = nil
            if (econ.started[yard.pick] or 0) == yard.started then
                pcall(yard.unit.stop, yard.unit)
                reach.counts.stopped = (reach.counts.stopped or 0) + 1
            end
        end
    end
end

-- ---------------------------------------------------------------- the air group

-- The seat's aircraft group (squad 8): its finished armed members.
local AIRCRAFT = 8

reach.air = {attacking = false, launched = 0, target = nil, since = 0, last = -1e9}

-- The launch size, from strong players' sorties: the metal of the aircraft
-- in a sortie at that minute (the median of the top band's), blended
-- between the table's marks. Nil without the table.
function reach.air_launch(minute)
    local table_ = learned ~= nil and learned.air_launch or nil
    if table_ == nil or #table_.minutes == 0 then
        return nil
    end
    local marks, metals = table_.minutes, table_.metal
    if minute <= marks[1] then
        return metals[1]
    end
    for at = 1, #marks - 1 do
        if minute <= marks[at + 1] then
            local blend = (minute - marks[at]) / (marks[at + 1] - marks[at])
            return metals[at] + (metals[at + 1] - metals[at]) * blend
        end
    end
    return metals[#metals]
end

local function wing_of(me)
    local count = squads.count(me, AIRCRAFT)
    local wing = {count = count, fighting = 0, metal = 0, x = 0, z = 0, members = {}, escorts = {}}
    local sx, sz, placed = 0, 0, 0
    for index = 1, count do
        local unit = me:squad_member(AIRCRAFT, index)
        local position = unit ~= nil and unit.position or nil
        local type_index = unit ~= nil and unit.type_index or 0
        if type(position) == "table" and econ.is_finished(unit) and fighting(facts.info[type_index]) then
            if weapons_of(type_index).ground then
                local x, z = squads.raw_of(position.x) / 65536, squads.raw_of(position.z) / 65536
                sx, sz, placed = sx + x, sz + z, placed + 1
                wing.fighting = wing.fighting + 1
                wing.metal = wing.metal + math.max(1, facts.info[type_index].cost_m)
                wing.members[#wing.members + 1] = unit
            else
                -- A fighter goes where the wing goes and fights what flies at it.
                wing.escorts[#wing.escorts + 1] = unit
            end
        end
    end
    if placed > 0 then
        wing.x, wing.z = sx / placed, sz / placed
    end
    return wing
end

-- The wing's orders: its armed aircraft (and its fighters), not the scouts
-- and transports of the squad, which stay with Classic's task. A unit the
-- army network ordered lately is left to it, as squads.order leaves it.
local function order_wing(me, wing, command, target, at)
    local tick = me.tick or 0
    local plan = require("plan")
    for _, list in ipairs({wing.members, wing.escorts}) do
        for _, unit in ipairs(list) do
            if not plan.claimed(unit, tick) then
                if command == "move" then
                    unit:move(at, false)
                elseif command == "patrol" then
                    unit:patrol(at, false)
                elseif command == "attack" then
                    unit:attack(target)
                end
            end
        end
    end
end

-- The remembered enemy places worth a strike: for each remembered unit
-- that is no aircraft (seen lately, finished), the metal remembered within
-- CLUSTER of it and the anti-air metal within DANGER of it. The best is the
-- most metal the wing can strike where the anti-air it remembers is under
-- AIR_RATIO of the wing's metal.
reach.CLUSTER = 384
reach.DANGER = 704
reach.AIR_RATIO = 0.5
reach.AIR_SEEN = 5400
reach.AIR_CANDIDATES = 24
reach.AIR_RETURN = 0.4
-- A wing of fewer aircraft than this does not strike, whatever their metal.
reach.AIR_MIN = 2

local function air_target(wing, tick)
    local list = {}
    for _, entry in pairs(sight.memory) do
        if tick - (entry.tick or 0) <= reach.AIR_SEEN then
            local info = facts.info[entry.type]
            if info ~= nil and (entry.build or 1) >= 0.99 and not info.is_commander then
                list[#list + 1] = entry
            end
        end
    end
    if #list == 0 then
        return nil
    end
    table.sort(list, function(a, b)
        local da = (a.world_x - wing.x) * (a.world_x - wing.x) + (a.world_z - wing.z) * (a.world_z - wing.z)
        local db = (b.world_x - wing.x) * (b.world_x - wing.x) + (b.world_z - wing.z) * (b.world_z - wing.z)
        if da ~= db then
            return da < db
        end
        return (a.tick or 0) > (b.tick or 0)
    end)
    local best, best_value = nil, 0
    local cluster2, danger2 = reach.CLUSTER * reach.CLUSTER, reach.DANGER * reach.DANGER
    for at = 1, math.min(#list, reach.AIR_CANDIDATES) do
        local entry = list[at]
        local info = facts.info[entry.type]
        local role = enemy.role_of(entry.type)
        local anti_air_only = info.dps > 0 and reach.anti_air(entry.type) and not weapons_of(entry.type).ground
        if role ~= "air" and not anti_air_only then
            local value, danger = 0, 0
            for _, other in ipairs(list) do
                local dx, dz = other.world_x - entry.world_x, other.world_z - entry.world_z
                local d2 = dx * dx + dz * dz
                local other_info = facts.info[other.type]
                if d2 <= danger2 and other_info.dps > 0 and reach.anti_air(other.type) then
                    danger = danger + math.max(1, other_info.cost_m)
                end
                if d2 <= cluster2 and enemy.role_of(other.type) ~= "air" then
                    value = value + math.max(1, other_info.cost_m)
                end
            end
            if danger <= wing.metal * reach.AIR_RATIO and value > best_value then
                best, best_value = entry, value
            end
        end
    end
    return best
end

-- R43 round 27 (decision 99): the enemy commander first. Whatever `reach` is, a wing of at least
-- COMMANDER_STRIKE_MIN armed aircraft that hit the ground goes for the remembered enemy commander (seen within
-- AIR_SEEN) nearest it whose remembered anti-air within DANGER is under AIR_RATIO of the wing's metal: it attacks
-- it in sight, else moves to where it was seen (round 28; round 27 patrolled). In one mod a commander's death ends the game, and the seat's
-- few wins there came from bombers that happened on the computer player's commander while it built at home.
-- 0 turns it off (round 26's play).
reach.COMMANDER_STRIKE_MIN = 3
-- R43 round 27 (decision 99): high-yield buildings next. With no commander to strike, the wing strikes the
-- remembered enemy building that yields at least ECON_STRIKE_MULT times the best of its kind on any players'
-- menu (yield_ratio), the most yield for its hit points first, where its anti-air is as light.
-- One mod's computer players draw a third to three quarters of their income from four boosted buildings of 175
-- to 600 hit points. While such a target or a commander is remembered and the wing is smaller than
-- COMMANDER_STRIKE_MIN, aircraft that hit the ground gain RAID_LIFT in the draw. 0 turns each off.
reach.ECON_STRIKE_MULT = 2
reach.RAID_LIFT = math.log(4)
-- R43 round 28 (decision 100): look, then raid. With nothing remembered to strike, the wing flies to the nearest
-- other start it has not looked at for SCOUT_EVERY ticks (a start counts as looked at once the wing comes within
-- SCOUT_REACH of it), and every approach to a place out of sight is a move, not a patrol: a patrolling wing spent
-- its bombs on infantry on the way and died to the anti-air it met; a raid that has lost its metal to AIR_RETURN of what set out
-- goes home and waits RAID_REST ticks or until the wing is as large again. While the wing is smaller than
-- COMMANDER_STRIKE_MIN, aircraft that hit the ground gain RAID_LIFT in every draw, and once the seat has started a
-- plant, a builder's plants that make such aircraft gain RAID_LIFT until one is started. Round 27's strikes never
-- fired: the seat never saw the computer player's base, and seldom had three aircraft. 0 turns each off.
reach.SCOUT_EVERY = 3600
reach.SCOUT_REACH = 640
reach.RAID_REST = 1800
reach.RAID_PLANT_ON = true

local start_looks = {}
local raid = {active = false, launched = 0, rest_until = -1, rested_metal = 0}

-- The best of each output among the buildings on any players' menu, kept once the menus are: an extractor's
-- rate, a building's metal made and its energy made (round 28: round 27 compared every building with an
-- extractor's estimated output, which no computer player's building reached).
local menu_best = nil

local function energy_of(info)
    local values = info.values
    return (values.energy_make or 0) + math.max(0, -(values.energy_use or 0))
end

local function best_on_menus()
    if menu_best ~= nil then
        return menu_best
    end
    if not facts.menus_ready then
        return nil
    end
    local best, seen = {extracts = 0, metal = 0, energy = 0}, {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and info.is_builder then
            for _, made in ipairs(info.menu or {}) do
                local made_info = facts.info[made]
                if not seen[made] and made_info ~= nil and not made_info.mobile then
                    seen[made] = true
                    local values = made_info.values
                    best.extracts = math.max(best.extracts, values.extracts_metal or 0)
                    best.metal = math.max(best.metal, values.metal_make or 0)
                    best.energy = math.max(best.energy, energy_of(made_info))
                end
            end
        end
    end
    menu_best = best
    return best
end

-- How many times the best on a players' menu a building yields (0 for none): an extractor by its rate, another
-- building by its metal made (any metal counts where no players' building makes any) or its energy made.
local function yield_ratio(type_index)
    local info = facts.info[type_index]
    if info == nil or info.mobile or info.is_commander or info.is_builder or (info.dps or 0) > 0 then
        return 0
    end
    local best = best_on_menus()
    if best == nil then
        return 0
    end
    local values = info.values
    local ratio = 0
    if (values.extracts_metal or 0) > 0 and best.extracts > 0 then
        ratio = math.max(ratio, values.extracts_metal / best.extracts)
    end
    if (values.metal_make or 0) > 0 then
        ratio = math.max(ratio, best.metal > 0 and values.metal_make / best.metal or math.huge)
    end
    if energy_of(info) > 0 and best.energy > 0 then
        ratio = math.max(ratio, energy_of(info) / best.energy)
    end
    return ratio
end
-- R43 round 31 (early raid): the ground raid (raid.lua) ranks its targets by the same ratio.
reach.yield_ratio = yield_ratio

-- A building that yields at least ECON_STRIKE_MULT times the best on a players' menu.
local function high_yield(type_index)
    return reach.ECON_STRIKE_MULT > 0 and yield_ratio(type_index) >= reach.ECON_STRIKE_MULT
end

-- The remembered entries seen within AIR_SEEN, and whether a commander or a high-yield building is among them.
local function remembered_now(tick)
    local remembered, any = {}, false
    for _, entry in pairs(sight.memory) do
        if tick - (entry.tick or 0) <= reach.AIR_SEEN and facts.info[entry.type] ~= nil then
            remembered[#remembered + 1] = entry
            if facts.info[entry.type].is_commander or ((entry.build or 1) >= 0.99 and high_yield(entry.type)) then
                any = true
            end
        end
    end
    return remembered, any
end

-- A plant whose menu holds an armed aircraft that hits the ground (round 28).
local function raid_plant(type_index)
    local info = facts.info[type_index]
    if not facts.is_plant(info) then
        return false
    end
    for _, option in ipairs(info.menu or {}) do
        local unit = facts.info[option]
        if fighting(unit) and (unit.values.canfly or 0) ~= 0 and weapons_of(option).ground then
            return true
        end
    end
    return false
end

-- The draw's lift for aircraft that hit the ground while the wing is small, and for a plant that makes them
-- until one is started (round 28; round 27 lifted aircraft only while a target was remembered).
local raid_cache = {tick = -1, wanted = false, plant = false}

function reach.raid_steer(decision, scores, me)
    if reach.RAID_LIFT <= 0 or reach.COMMANDER_STRIKE_MIN <= 0 or decision == nil or scores == nil then
        return scores
    end
    local tick = me.tick or 0
    if raid_cache.tick ~= tick then
        local plants, raid_plants = 0, 0
        for type_index, count in pairs(econ.started) do
            if count > 0 and facts.is_plant(facts.info[type_index]) then
                plants = plants + count
                if raid_plant(type_index) then
                    raid_plants = raid_plants + count
                end
            end
        end
        raid_cache = {tick = tick, wanted = wing_of(me).fighting < reach.COMMANDER_STRIKE_MIN,
            plant = reach.RAID_PLANT_ON and plants > 0 and raid_plants == 0}
    end
    if not raid_cache.wanted then
        return scores
    end
    local out = nil
    for at = 1, #scores do
        local option = decision.options[at]
        local info = facts.info[option]
        if scores[at] > -math.huge and ((fighting(info) and (info.values.canfly or 0) ~= 0 and weapons_of(option).ground)
            or (raid_cache.plant and raid_plant(option))) then
            out = out or {table.unpack(scores)}
            out[at] = scores[at] + reach.RAID_LIFT
        end
    end
    if out == nil then
        return scores
    end
    reach.counts.raid = (reach.counts.raid or 0) + 1
    return out
end

function reach.commander_strike(seat)
    if reach.COMMANDER_STRIKE_MIN <= 0 then
        return false
    end
    local me = seat.me
    local tick = me.tick or 0
    local wing = wing_of(me)
    -- R43 round 28: a raid that has lost its metal goes home and rests.
    if raid.active and wing.metal < raid.launched * reach.AIR_RETURN then
        raid.active = false
        raid.rest_until = tick + reach.RAID_REST
        raid.rested_metal = raid.launched
        reach.counts.raid_returns = (reach.counts.raid_returns or 0) + 1
    end
    if wing.fighting == 0 then
        raid.active = false
    end
    if not raid.active and (wing.fighting < reach.COMMANDER_STRIKE_MIN
        or (tick < raid.rest_until and wing.metal < raid.rested_metal)) then
        return false
    end
    -- A start the wing has come near counts as looked at.
    local _, others = sight.starts()
    for at, spot in ipairs(others or {}) do
        local dx, dz = spot.x - wing.x, spot.z - wing.z
        if dx * dx + dz * dz <= reach.SCOUT_REACH * reach.SCOUT_REACH then
            start_looks[at] = tick
        end
    end
    local remembered = remembered_now(tick)
    local danger2 = reach.DANGER * reach.DANGER
    local function light(entry)
        local danger = 0
        for _, other in ipairs(remembered) do
            local dx, dz = other.world_x - entry.world_x, other.world_z - entry.world_z
            local other_info = facts.info[other.type]
            if dx * dx + dz * dz <= danger2 and other_info.dps > 0 and reach.anti_air(other.type) then
                danger = danger + math.max(1, other_info.cost_m)
            end
        end
        return danger <= wing.metal * reach.AIR_RATIO
    end
    local best, best_d2 = nil, math.huge
    for _, entry in ipairs(remembered) do
        if facts.info[entry.type].is_commander and light(entry) then
            local dx, dz = entry.world_x - wing.x, entry.world_z - wing.z
            local d2 = dx * dx + dz * dz
            if d2 < best_d2 then
                best, best_d2 = entry, d2
            end
        end
    end
    local why = "commander"
    if best == nil then
        local best_value = 0
        for _, entry in ipairs(remembered) do
            if (entry.build or 1) >= 0.99 and high_yield(entry.type) and light(entry) then
                local info = facts.info[entry.type]
                local value = math.min(yield_ratio(entry.type), 100) / math.max(1, info.values.max_damage or 1)
                if value > best_value then
                    best, best_value = entry, value
                end
            end
        end
        why = "yield"
    end
    if best == nil and reach.SCOUT_EVERY > 0 then
        -- R43 round 28: nothing to strike, so the nearest start not looked at lately.
        local spot_best, spot_d2 = nil, math.huge
        for at, spot in ipairs(others or {}) do
            if tick - (start_looks[at] or -math.huge) >= reach.SCOUT_EVERY then
                local dx, dz = spot.x - wing.x, spot.z - wing.z
                local d2 = dx * dx + dz * dz
                if d2 < spot_d2 then
                    spot_best, spot_d2 = spot, d2
                end
            end
        end
        if spot_best ~= nil then
            if not raid.active then
                raid.active, raid.launched = true, wing.metal
            end
            reach.counts.looks = (reach.counts.looks or 0) + 1
            order_wing(me, wing, "move", nil, raw_point(spot_best.x, spot_best.z))
            return true
        end
    end
    if best == nil then
        if raid.active then
            raid.active = false
            local home = squads.home(me)
            if home ~= nil then
                order_wing(me, wing, "move", nil, squads.fixed_point(home))
                return true
            end
        end
        return false
    end
    if not raid.active then
        raid.active, raid.launched = true, wing.metal
    end
    reach.counts[why] = (reach.counts[why] or 0) + 1
    local seen_now = false
    if best.handle ~= nil then
        local ok, visible = pcall(me.sees_unit, me, best.handle)
        seen_now = ok and visible == true
    end
    if seen_now then
        order_wing(me, wing, "attack", best.handle, nil)
    else
        order_wing(me, wing, "move", nil, raw_point(best.world_x, best.world_z))
    end
    return true
end

-- The aircraft group's turn: with `use`, a wing with armed aircraft gathers
-- at home until it is as large as a strong player's sortie at this minute,
-- then strikes the best remembered place (an enemy in sight is attacked),
-- and comes home when its metal falls to AIR_RETURN of what launched.
-- Returns true when it gave the wing its orders (Classic's wing task then
-- does nothing this time).
function reach.air_run(seat)
    if not reach.use_on() or learned == nil then
        return false
    end
    local me = seat.me
    local tick = me.tick or 0
    local wing = wing_of(me)
    if wing.fighting == 0 then
        reach.air.attacking = false
        return false
    end
    local state = reach.air
    local home = squads.home(me)
    local launch = reach.air_launch(tick / 1800)
    if launch == nil then
        return false
    end
    if state.attacking then
        if wing.metal < state.launched * reach.AIR_RETURN then
            state.attacking = false
            state.target = nil
            reach.counts.returns = reach.counts.returns + 1
        end
    end
    if not state.attacking and wing.metal >= launch and wing.fighting >= reach.AIR_MIN then
        local target = air_target(wing, tick)
        if target ~= nil then
            state.attacking = true
            state.launched = wing.metal
            state.since = tick
            reach.counts.launches = reach.counts.launches + 1
        end
    end
    if not state.attacking then
        if home ~= nil then
            order_wing(me, wing, "move", nil, squads.fixed_point(home))
        end
        return true
    end
    local target = air_target(wing, tick)
    if target == nil then
        -- Nothing left worth the wing's metal: home.
        state.attacking = false
        if home ~= nil then
            order_wing(me, wing, "move", nil, squads.fixed_point(home))
        end
        return true
    end
    reach.counts.strikes = reach.counts.strikes + 1
    local handle = target.handle
    local seen_now = false
    if handle ~= nil then
        local ok, visible = pcall(me.sees_unit, me, handle)
        seen_now = ok and visible == true
    end
    if seen_now then
        order_wing(me, wing, "attack", handle, nil)
    else
        order_wing(me, wing, "patrol", nil, raw_point(target.world_x, target.world_z))
    end
    return true
end

-- ---------------------------------------------------------------- status

function reach.status()
    local state = reach.state
    local gaps = {}
    if state ~= nil then
        for _, family in ipairs(GROUND_FAMILIES) do
            if state.gap[family] ~= nil then
                gaps[#gaps + 1] = string.format("%s:%.0f", family, state.gap[family])
            end
        end
    end
    return string.format(
        "reach %s %s plants %d units %d held %d aa %d air launches %d strikes %d returns %d commander %d yield %d raid %d looks %d raid returns %d probes %d trips %d/%d contact %s gaps %s",
        reach.value,
        learned ~= nil and "table" or "no-table",
        reach.counts.plants,
        reach.counts.units,
        reach.counts.held or 0,
        reach.counts.aa,
        reach.counts.launches,
        reach.counts.strikes,
        reach.counts.returns,
        reach.counts.commander or 0,
        reach.counts.yield or 0,
        reach.counts.raid or 0,
        reach.counts.looks or 0,
        reach.counts.raid_returns or 0,
        reach.counts.probes,
        reach.counts.trips or 0,
        reach.counts.yards or 0,
        contact.key ~= "" and contact.key or "-",
        #gaps > 0 and table.concat(gaps, ",") or "-"
    )
end

return reach
