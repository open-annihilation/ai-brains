-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Defend, then punish (R12; README.md, "Defend, then punish"): meet the
-- original AI's first wave on prepared ground and strike back while its
-- army is down. Each rule is a package option, off by default (decision
-- 51), for R06's search to turn on. The brain standard allows 16 options,
-- so the rules are one choice, `defence`, each value keeping the rules of
-- the one before it and adding one, with one number beside it:
--
--   none     no rule (the default)
--   share    R21's (placement.lua, "Defences and walls, placed where they
--            count"): the defences' share of the armed metal follows the
--            share strong players keep
--   limit    and a pick is weighed by what it adds per unit slot as the
--            seat's units near the match's unit limit
--   sites    and defences and walls are placed by the site network, walls
--            take their share of the draw
--   predict  the approach, from the nearest enemy start to the seat's, by
--            the route its ground units take (map:route), and when the
--            first wave should come down it: R10's waves (R01's before
--            it), scaled by the approach's length. From HOLD_LEAD minutes
--            before then until that wave breaks (DUE_SPAN minutes after at
--            most), a strike group at home holds there and fights only an
--            enemy in sight near the base; a group already out plays on.
--            While any wave is near the base the commander shelters behind
--            the approach's defences (SHELTER_SHARE of the way from the
--            start to the hold point) and builds nowhere else
--   prepare  and from PREPARE_LEAD minutes before the wave, the land strike
--            group waits at a hold point on the approach, OUT_SHARE of the
--            way out, and until the wave is due, while the seat's defences
--            within RING of that point cost less than `defence_metal`,
--            defences take SHARE of each builder's draw and are sited at
--            the point
--   punish   and when a wave breaks (the enemy's fighting metal seen near
--            the base falls to BREAK_SHARE of the most that came), for
--            PUNISH_TICKS the strike groups launch at any size above
--            Classic's floor and patrol to the nearest remembered enemy
--            factory or economy building they reach, else the enemy start
--
-- `defence_metal` (0 none) is the metal of defences the prepare rule
-- wants on the approach. When to start (PREPARE_LEAD) and how far out
-- (OUT_SHARE) are constants: the standard's 16 options leave room for one
-- number.
--
-- Everything here reads the map's terrain (map:route, map:passable), the
-- route helper's answer (rows.lua), the seat's own units, a type's own
-- numbers and the enemy units the seat has seen (sight.lua). No rule reads
-- a unit the seat has not seen, no rule names a unit, a mod or a map, and
-- none is a build order: the prepare rule moves the network's draw toward
-- defences, and the network picks which.

local enemy = require("enemy")
local stagger = require("stagger")
local facts = require("facts")
local routes = require("routes")
local rows = require("rows")
local sight = require("sight")

local defend = {}

defend.VALUES = {"none", "share", "limit", "sites", "predict", "prepare", "punish"}
local RANK = {}
for at, name in ipairs(defend.VALUES) do
    RANK[name] = at - 1
end
defend.RANK = RANK
defend.DEFAULT = "sites"
defend.METAL_DEFAULT = 600

-- A game minute in ticks.
local MINUTE = 1800

-- When the first wave comes (R10's model of the original AI,
-- data/arena/original-ai.json; README.md, "Defend, then punish"): on a map
-- whose starts a land or steep route joins, WAVE_MINUTES plus WAVE_PER_1000
-- minutes for every thousand world units of the approach (R10's first
-- shots of its land armies in the seat's half, fitted to the approach's
-- length); where none does, WATER_MINUTES whatever the length (hovercraft
-- and ships first, R10's water maps); held between EARLIEST and LATEST.
defend.WAVE_MINUTES = 11
defend.WAVE_PER_1000 = 1.4
defend.WATER_MINUTES = 30
defend.EARLIEST = 8
defend.LATEST = 45
-- The hold starts HOLD_LEAD minutes before the predicted wave, the
-- preparing PREPARE_LEAD minutes before it, and both end when a wave that
-- came after the hold began breaks, or DUE_SPAN minutes after the
-- predicted wave (while no wave is near the base).
defend.HOLD_LEAD = 2
defend.PREPARE_LEAD = 5
defend.DUE_SPAN = 8
-- The hold point: OUT_SHARE of the approach out from the seat's start,
-- between OUT_LEAST and OUT_MOST world units, and at most OUT_SPAN of the
-- straight way to the enemy start.
defend.OUT_SHARE = 0.2
defend.OUT_LEAST = 384
defend.OUT_MOST = 1280
defend.OUT_SPAN = 0.25
-- Defences within RING world units of the hold point count toward
-- `defence_metal`; while short, defences take SHARE of a builder's draw.
-- A defence here is armed, does not move, and reaches no farther than
-- DEFENCE_REACH (a long-range cannon or a missile silo is no defence of
-- the approach).
defend.RING = 640
defend.SHARE = 0.5
defend.DEFENCE_REACH = 1000
-- Near the base: within BASE_SHARE of the way to the enemy start of the
-- seat's start (at least BASE_LEAST and at most half the way), or within
-- RING of the hold point.
defend.BASE_SHARE = 0.35
defend.BASE_LEAST = 1024
-- A wave: at least WAVE_UNITS fighting units seen near the base (R01's
-- losses.py counts a wave the same way); it breaks when its fighting metal
-- there falls to BREAK_SHARE of the most that came. A remembered mobile
-- enemy counts for FRESH ticks after it was last seen.
defend.WAVE_UNITS = 3
defend.BREAK_SHARE = 0.25
defend.FRESH = 900
-- While a wave is near the base, a commander farther than SHELTER_RING
-- world units from its shelter (SHELTER_SHARE of the way from the seat's
-- start to the hold point, or the start with no approach) walks there and
-- is given no site past SHELTER_RING of it: every one of the original AI's
-- wins against brain 0.9 ended with 0.9's commander killed (R10).
defend.SHELTER_SHARE = 0.5
defend.SHELTER_RING = 320
-- The waves are looked at on this tick of every LOOK_EVERY, after sight.lua
-- has looked (brain.lua, tick % 30 == 7).
defend.LOOK_EVERY = 30
defend.LOOK_PHASE = 7
-- How long the strike groups punish after a wave breaks.
defend.PUNISH_TICKS = 3600
-- Remembered places a punishing group looks at, nearest first.
defend.PLACES = 64
-- The approach is asked once the route helper has answered, or from this
-- tick without it.
defend.ROUTE_LATEST = 600

-- Development: print each wave, break, hold and punish target (off in the
-- package).
defend.TRACE = false

local FIGHTING = {army = true, air = true, ship = true}
local TARGETS = {factory = true, economy = true}
local LAND_STRIKE = 2

defend.value = defend.DEFAULT
defend.rank = 0
defend.metal = defend.METAL_DEFAULT
defend.active = false
defend.disabled = false
defend.counts = {lifted = 0, sites = 0, holds = 0, waves = 0, broken = 0, strikes = 0, sheltered = 0, refused = 0}

local state = nil

local function distance(ax, az, bx, bz)
    return math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))
end

-- Reads the options (plan.setup). `network` is whether the level draws
-- from the network: at any other level no rule runs.
function defend.setup(options, network)
    local value = type(options) == "table" and options.defence or nil
    if type(value) ~= "string" or RANK[value] == nil then
        value = defend.DEFAULT
    end
    defend.value = value
    defend.rank = RANK[value]
    local metal = type(options) == "table" and options.defence_metal or nil
    if type(metal) ~= "number" or metal ~= metal or metal < 0 then
        metal = defend.METAL_DEFAULT
    end
    defend.metal = metal
    defend.active = network == true
    defend.disabled = false
    defend.counts = {lifted = 0, sites = 0, holds = 0, waves = 0, broken = 0, strikes = 0, sheltered = 0, refused = 0}
    state = nil
end

-- Whether any of R12's rules runs: a network level, a value from `predict`
-- up (the values before it are R21's, placement.lua), the seat's start
-- known (defend.begin), and no fault.
function defend.on()
    return defend.active and defend.rank >= RANK.predict and state ~= nil and not defend.disabled
end

-- A fault turns the rules off for the rest of the match, printed once.
function defend.fault(problem)
    if not defend.disabled then
        defend.disabled = true
        print("defend: turned off: " .. tostring(problem))
    end
end

-- The seat's start and the other starts, in world units (plan.first).
function defend.begin(own, others)
    if not defend.active or defend.rank < RANK.predict or own == nil then
        state = nil
        return
    end
    local span = nil
    for _, spot in ipairs(others or {}) do
        local d = distance(own.x, own.z, spot.x, spot.z)
        if span == nil or d < span then
            span = d
        end
    end
    state = {
        own = {x = own.x, z = own.z},
        others = others or {},
        span = span,
        approach = nil,
        asked = false,
        -- The wave near the base: none, or the most that came.
        wave = nil,
        held_from = nil,
        first_broken = nil,
        punish_until = -1,
        defences = 0,
        defences_tick = -1,
    }
    defend.base_radius()
end

function defend.state()
    return state
end

-- The tick the first wave should reach the base: R10's minutes, scaled by
-- the approach's length in world units where `land` (a land or steep
-- route joins the starts), else WATER_MINUTES.
function defend.arrival(length, land)
    local minutes = defend.WATER_MINUTES
    if land then
        minutes = defend.WAVE_MINUTES + defend.WAVE_PER_1000 * math.max(0, length) / 1000
    end
    minutes = math.max(defend.EARLIEST, math.min(defend.LATEST, minutes))
    return math.floor(minutes * MINUTE)
end

-- How far out the hold point stands, in world units of the approach.
function defend.out_of(length, span)
    local out = math.max(defend.OUT_LEAST, math.min(defend.OUT_MOST, defend.OUT_SHARE * length))
    if span ~= nil and span > 0 then
        out = math.min(out, defend.OUT_SPAN * span)
    end
    return out
end

-- The point `out` world units along a path of points from its last point
-- (the seat's start) back toward its first (the enemy's), and the path's
-- length. A path shorter than `out` gives its first point.
function defend.point_along(path, out)
    local count = #path
    if count == 0 then
        return nil
    end
    local along = 0
    for at = count, 2, -1 do
        local a, b = path[at], path[at - 1]
        local step = distance(a.x, a.z, b.x, b.z)
        if along + step >= out and step > 0 then
            local share = (out - along) / step
            return {x = a.x + (b.x - a.x) * share, z = a.z + (b.z - a.z) * share}
        end
        along = along + step
    end
    return {x = path[1].x, z = path[1].z}
end

-- The near-base radius: BASE_SHARE of the way to the enemy start, at least
-- BASE_LEAST, and at most half the way.
function defend.base_radius()
    if state == nil then
        return defend.BASE_LEAST
    end
    if state.radius == nil then
        local radius = defend.BASE_LEAST
        if state.span ~= nil and state.span > 0 then
            radius = math.min(math.max(defend.BASE_LEAST, defend.BASE_SHARE * state.span), 0.5 * state.span)
        end
        state.radius = radius
    end
    return state.radius
end

-- Whether a place in world units is near the base.
function defend.near_base(x, z)
    if state == nil or x == nil or z == nil then
        return false
    end
    local radius = defend.base_radius()
    if distance(x, z, state.own.x, state.own.z) <= radius then
        return true
    end
    local approach = state.approach
    if approach ~= nil and approach.hold ~= nil then
        return distance(x, z, approach.hold.x, approach.hold.z) <= defend.RING
    end
    return false
end

-- The family the approach is asked for: the first of land, steep,
-- amphibious and hover the route helper found joining the starts.
local FAMILIES = {"land", "steep", "amphibious", "hover"}

local function family_of(answer)
    local reach = answer.reach or {}
    for _, family in ipairs(FAMILIES) do
        if (reach[family] or 0) == 1 then
            return family
        end
    end
    return nil
end

-- The class the route helper picked for a family (routes.lua), or nil.
local function class_of(family)
    local work = routes.work
    local picked = type(work) == "table" and work.picked or nil
    local class = type(picked) == "table" and picked[family] or nil
    if type(class) == "table" and type(class.name) == "string" and class.name ~= "" then
        return class.name
    end
    return nil
end

local function enterable(class, x, z)
    if class == nil then
        return true
    end
    local map = game.map
    local ok, value = pcall(map.passable, map, class, math.floor(x / 16), math.floor(z / 16))
    return ok and type(value) == "number" and value > 0
end

-- The approach, once: the route from the nearest enemy start to the
-- seat's for the first family that joins them, its length, the predicted
-- wave and the hold point (walked back toward the start until the land
-- army's class may stand there). Nil when no surface route joins them.
local function make_approach(answer)
    local family = family_of(answer)
    if family == nil or answer.own_x == nil or answer.enemy_x == nil then
        return false
    end
    local own = {x = answer.own_x, z = answer.own_z}
    local foe = {x = answer.enemy_x, z = answer.enemy_z}
    local class = class_of(family)
    local path = {foe}
    local length = nil
    if class ~= nil then
        local map = game.map
        local ok, route = pcall(map.route, map, {x = math.floor(foe.x), z = math.floor(foe.z)},
            {x = math.floor(own.x), z = math.floor(own.z)}, class, {points = true})
        if ok and type(route) == "table" then
            for _, point in ipairs(route.points or {}) do
                local x, z = facts.number_of(point.x), facts.number_of(point.z)
                local last = path[#path]
                if distance(x, z, last.x, last.z) > 0 then
                    path[#path + 1] = {x = x, z = z}
                end
            end
            if type(route.length) == "number" and route.length > 0 then
                length = route.length
            end
        end
    end
    local last = path[#path]
    if distance(last.x, last.z, own.x, own.z) > 0 then
        path[#path + 1] = own
    end
    if length == nil then
        length = 0
        for at = 2, #path do
            length = length + distance(path[at - 1].x, path[at - 1].z, path[at].x, path[at].z)
        end
    end
    local span = distance(own.x, own.z, foe.x, foe.z)
    local out = defend.out_of(length, span)
    local hold = defend.point_along(path, out)
    local land_class = class_of("land") or class_of("steep")
    local step = out
    while hold ~= nil and step > 0 and not enterable(land_class, hold.x, hold.z) do
        step = step - 32
        hold = defend.point_along(path, math.max(0, step))
    end
    if hold == nil or not enterable(land_class, hold.x, hold.z) then
        hold = {x = own.x, z = own.z}
    end
    local land = family == "land" or family == "steep"
    local arrival = defend.arrival(length, land)
    print(string.format("defend: approach %s length %.0f points %d arrival %.1f min hold %.0f,%.0f out %.0f",
        family, length, #path, arrival / MINUTE, hold.x, hold.z, out))
    return {family = family, length = length, hold = hold, arrival = arrival, out = out}
end

-- What came near the base: the enemy's finished fighting units seen there
-- in the last FRESH ticks, their count and metal.
function defend.near_force(tick)
    local count, metal = 0, 0
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 and tick - (entry.tick or 0) <= defend.FRESH then
            local type_index = entry.type
            local info = facts.info[type_index]
            if info ~= nil and FIGHTING[enemy.role_of(type_index)] and defend.near_base(entry.world_x, entry.world_z) then
                count = count + 1
                metal = metal + math.max(1, info.cost_m)
            end
        end
    end
    return count, metal
end

-- The wave's state from what came near the base now: a wave starts at
-- WAVE_UNITS fighting units and breaks when its metal falls to BREAK_SHARE
-- of the most that came. Returns true when a wave breaks this look.
function defend.look_at_wave(count, metal, tick)
    local wave = state.wave
    if wave == nil then
        if count >= defend.WAVE_UNITS then
            state.wave = {from = tick, peak = metal}
            defend.counts.waves = defend.counts.waves + 1
            if defend.TRACE then
                print(string.format("defend: tick %d wave %d units %d metal %d", tick, defend.counts.waves, count, metal))
            end
        end
        return false
    end
    if metal > wave.peak then
        wave.peak = metal
    end
    if metal <= defend.BREAK_SHARE * wave.peak then
        state.wave = nil
        defend.counts.broken = defend.counts.broken + 1
        if defend.TRACE then
            print(string.format("defend: tick %d wave broke, peak %d metal now %d after %d ticks", tick, wave.peak, metal,
                tick - wave.from))
        end
        if state.held_from ~= nil and state.first_broken == nil and tick >= state.held_from then
            state.first_broken = tick
        end
        if defend.rank >= RANK.punish then
            state.punish_until = tick + defend.PUNISH_TICKS
        end
        return true
    end
    return false
end

-- Every turn at a network level (plan.tick): the approach once the
-- route helper has answered, and the wave near the base.
function defend.tick(me, tick)
    if not defend.on() then
        return
    end
    if not state.asked then
        local answer = rows.route_answer
        if answer ~= nil or tick >= defend.ROUTE_LATEST then
            state.asked = true
            if answer ~= nil and answer.known == 1 and defend.rank >= RANK.predict then
                state.approach = make_approach(answer) or nil
            end
        end
    end
    local approach = state.approach
    if approach ~= nil and state.held_from == nil and tick >= approach.arrival - defend.HOLD_LEAD * MINUTE then
        state.held_from = tick
        if defend.TRACE then
            print(string.format("defend: tick %d hold from, defences %d", tick, state.defences))
        end
    end
    if stagger.of(tick) % defend.LOOK_EVERY == defend.LOOK_PHASE then
        local count, metal = defend.near_force(tick)
        defend.look_at_wave(count, metal, tick)
        if state.wave ~= nil then
            defend.shelter(me)
        end
    end
end

-- Whether the first wave is still due at `tick`, from `lead` minutes
-- before it: until a wave that came after the hold began breaks, or
-- DUE_SPAN minutes after the predicted wave while none is near the base.
local function due(tick, lead)
    local approach = state.approach
    if approach == nil or state.first_broken ~= nil then
        return false
    end
    if tick < approach.arrival - lead * MINUTE then
        return false
    end
    return tick < approach.arrival + defend.DUE_SPAN * MINUTE or state.wave ~= nil
end

-- The predict rule: the strike groups hold at home.
function defend.holding(tick)
    return defend.on() and defend.rank >= RANK.predict and due(tick, defend.HOLD_LEAD)
end

-- The prepare rule: the land group waits at the hold point.
function defend.preparing(tick)
    return defend.on() and defend.rank >= RANK.prepare and due(tick, defend.PREPARE_LEAD)
end

-- The prepare rule's defences: from PREPARE_LEAD minutes before the
-- predicted wave until it is due, while no wave has broken since the hold
-- began.
function defend.building(tick)
    return defend.preparing(tick) and tick < state.approach.arrival
end

-- The punish rule: a wave broke within PUNISH_TICKS.
function defend.punishing(tick)
    return defend.on() and defend.rank >= RANK.punish and tick < state.punish_until
end

-- The commander's shelter while a wave is near the base, in world units:
-- SHELTER_SHARE of the way from the seat's start to the hold point, behind
-- the approach's defences, or the start where there is no approach.
function defend.shelter_point()
    local own = state.own
    local approach = state.approach
    if approach == nil or approach.hold == nil then
        return own.x, own.z
    end
    local share = defend.SHELTER_SHARE
    return own.x + (approach.hold.x - own.x) * share, own.z + (approach.hold.z - own.z) * share
end

local function raw_of(component)
    if type(component) == "userdata" or type(component) == "table" then
        local method = component.raw
        if type(method) == "function" then
            return method(component)
        end
    end
    return 0
end

-- Each commander farther than SHELTER_RING from the shelter walks there.
function defend.shelter(me)
    local sx, sz = defend.shelter_point()
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and info.is_commander and unit.x ~= nil then
            local x, z = facts.number_of(unit.x), facts.number_of(unit.z)
            if distance(x, z, sx, sz) > defend.SHELTER_RING then
                local y = unit.position ~= nil and raw_of(unit.position.y) or 0
                unit:move({x = fixed.raw(math.floor(sx * 65536)), y = fixed.raw(y), z = fixed.raw(math.floor(sz * 65536))},
                    false)
                defend.counts.sheltered = defend.counts.sheltered + 1
            end
        end
    end
end

-- Whether a commander may build at a site (16.16 counts): while a wave is
-- near the base, only within SHELTER_RING of its shelter.
function defend.commander_site_ok(unit, site)
    if not defend.on() or state.wave == nil or site == nil then
        return true
    end
    local ok, kept = pcall(function()
        local info = unit ~= nil and facts.info[unit.type_index or 0] or nil
        if info == nil or not info.is_commander then
            return true
        end
        local sx, sz = defend.shelter_point()
        if distance(site.x / 65536, site.z / 65536, sx, sz) > defend.SHELTER_RING then
            defend.counts.refused = defend.counts.refused + 1
            return false
        end
        return true
    end)
    if not ok then
        defend.fault(kept)
        return true
    end
    return kept
end

-- Where the land strike group waits while preparing: the hold point, in
-- 16.16 counts, or nil (Classic's home).
function defend.home(task, tick)
    if task == nil or task.squad ~= LAND_STRIKE or not defend.preparing(tick) then
        return nil
    end
    local hold = state.approach.hold
    defend.counts.holds = defend.counts.holds + 1
    return {x = math.floor(hold.x * 65536), y = 0, z = math.floor(hold.z * 65536)}
end

-- The longest reach of a type's firing weapons, in world units.
local function reach_of(info)
    local reach = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots ~= nil and info.slots[slot] or nil
        if values ~= nil and (values[1] or 0) > 0 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
            reach = math.max(reach, values[1])
        end
    end
    return reach
end

-- A defence of the approach: armed, does not move, reaches no farther
-- than DEFENCE_REACH.
local defence_cache = {}

function defend.is_defence(type_index)
    local cached = defence_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local found = false
    if info ~= nil and enemy.role_of(type_index) == "defence" then
        local reach = reach_of(info)
        found = reach > 0 and reach <= defend.DEFENCE_REACH
    end
    defence_cache[type_index] = found
    return found
end

-- The metal of the seat's defences, started or finished, within RING of
-- the hold point; counted again once a LOOK_EVERY at most.
function defend.defence_metal(me, tick)
    if state.defences_tick >= 0 and tick - state.defences_tick < defend.LOOK_EVERY then
        return state.defences
    end
    state.defences_tick = tick
    local hold = state.approach.hold
    local metal = 0
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local type_index = unit.type_index or 0
        if unit.x ~= nil and defend.is_defence(type_index) then
            local x, z = facts.number_of(unit.x), facts.number_of(unit.z)
            if distance(x, z, hold.x, hold.z) <= defend.RING then
                metal = metal + math.max(1, facts.info[type_index].cost_m)
            end
        end
    end
    state.defences = metal
    return metal
end

-- Whether the approach still wants defences now.
local function short(me, tick)
    return defend.metal > 0 and defend.building(tick) and defend.defence_metal(me, tick) < defend.metal
end

-- The scores with every defence on the menu lifted together, so that
-- defences hold SHARE of the draw (a new list), or the same list: only
-- while building and short of `defence_metal`, and only when the menu
-- holds a defence and the defences hold less than SHARE. The network's
-- order among the defences is kept, and an option left out stays out.
function defend.lift(options, scores)
    local best = -math.huge
    for at = 1, #scores do
        if scores[at] > best then
            best = scores[at]
        end
    end
    if best == -math.huge then
        return scores
    end
    local total, mass, any = 0, 0, false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local weight = math.exp(scores[at] - best)
            total = total + weight
            if defend.is_defence(options[at]) then
                mass = mass + weight
                any = true
            end
        end
    end
    if not any or total <= 0 then
        return scores
    end
    local share = mass / total
    if share >= defend.SHARE or share <= 0 then
        return scores
    end
    local offset = math.log(defend.SHARE / (1 - defend.SHARE)) - math.log(share / (1 - share))
    local out = {}
    for at = 1, #scores do
        local value = scores[at]
        if value > -math.huge and defend.is_defence(options[at]) then
            value = value + offset
        end
        out[at] = value
    end
    return out
end

function defend.steer(decision, scores, me)
    if decision == nil or scores == nil or not defend.on() then
        return scores
    end
    local ok, out = pcall(function()
        local tick = me.tick or 0
        if not short(me, tick) then
            return scores
        end
        local lifted = defend.lift(decision.options, scores)
        if lifted ~= scores then
            defend.counts.lifted = defend.counts.lifted + 1
        end
        return lifted
    end)
    if not ok then
        defend.fault(out)
        return scores
    end
    return out
end

-- Whether the prepare rule is building the hold point's defences now: the
-- approach still wants them, so its lift is the draw's (placement.lua).
function defend.building_now(me)
    if not defend.on() then
        return false
    end
    local ok, building = pcall(short, me, me.tick or 0)
    if not ok then
        defend.fault(building)
        return false
    end
    return building
end

-- The ground a defence of this type is sited on while the approach wants
-- defences: the hold point and RING round it, in world units, or nil
-- (placement.lua gives the site network that cloud).
function defend.hold_site(me, pick)
    if not defend.on() or not defend.is_defence(pick) then
        return nil
    end
    local ok, hold = pcall(function()
        if not short(me, me.tick or 0) then
            return nil
        end
        local at = state.approach.hold
        return {x = at.x, z = at.z, radius = defend.RING}
    end)
    if not ok then
        defend.fault(hold)
        return nil
    end
    return hold
end

-- Where a builder's site search for its pick is centred, in 16.16 counts:
-- the hold point for a defence while the approach wants defences, else
-- where the builder stands.
function defend.site_origin(me, pick, builder_at)
    if not defend.on() then
        return builder_at
    end
    local ok, origin = pcall(function()
        local tick = me.tick or 0
        if not defend.is_defence(pick) or not short(me, tick) then
            return builder_at
        end
        local hold = state.approach.hold
        defend.counts.sites = defend.counts.sites + 1
        return {x = math.floor(hold.x * 65536), y = builder_at.y, z = math.floor(hold.z * 65536)}
    end)
    if not ok then
        defend.fault(origin)
        return builder_at
    end
    return origin
end

-- Where a punishing group goes, in world units: the remembered enemy
-- factory or economy building nearest the group that `reaches(x, z)`
-- (front.lua: the group's fighting metal whose class gets there, more than
-- 0) says some of it gets to, else the nearest enemy start it gets to;
-- nil when none.
function defend.punish_target(group, reaches)
    local places = {}
    for id, entry in pairs(sight.memory) do
        local type_index = entry.type
        if facts.info[type_index] ~= nil and TARGETS[enemy.role_of(type_index)] then
            places[#places + 1] = {id = id, x = entry.world_x, z = entry.world_z,
                d = distance(entry.world_x, entry.world_z, group.x, group.z)}
        end
    end
    table.sort(places, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.id < b.id
    end)
    for at, place in ipairs(places) do
        if at > defend.PLACES then
            break
        end
        local x, z = math.floor(place.x), math.floor(place.z)
        if reaches(x, z) > 0 then
            return {x = x, z = z}
        end
    end
    local starts = {}
    for index, spot in ipairs(state.others) do
        starts[#starts + 1] = {index = index, x = spot.x, z = spot.z, d = distance(spot.x, spot.z, group.x, group.z)}
    end
    table.sort(starts, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.index < b.index
    end)
    for _, spot in ipairs(starts) do
        if reaches(spot.x, spot.z) > 0 then
            return {x = spot.x, z = spot.z}
        end
    end
    return nil
end

-- A strike group launched to punish (strike.lua).
function defend.note_strike()
    defend.counts.strikes = defend.counts.strikes + 1
end

-- One status-line part.
function defend.status()
    if not defend.active or defend.rank < RANK.predict then
        return "defend off"
    end
    local c = defend.counts
    local approach = state ~= nil and state.approach or nil
    local route = "-"
    if approach ~= nil then
        route = string.format("%s/%.0f/%.1f", approach.family, approach.length, approach.arrival / MINUTE)
    end
    return string.format(
        "defend %s%s approach %s defences %d/%d lifted %d sites %d holds %d waves %d/%d strikes %d sheltered %d/%d",
        defend.value, defend.disabled and "(off)" or "", route, state ~= nil and math.floor(state.defences) or 0,
        math.floor(defend.metal), c.lifted, c.sites, c.holds, c.waves, c.broken, c.strikes, c.sheltered, c.refused)
end

return defend
