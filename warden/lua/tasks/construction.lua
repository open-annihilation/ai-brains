-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The builders' tick. Each builder places the level's pick (choice.lua)
-- near the base (and, under the `home` opening rule, in the seat's own
-- half until it has an army), a network pick with no site is drawn again,
-- and an idle one patrols home. `picking` names the
-- builders the tick will ask for a pick, reading only, so that at a
-- network level the turn scores their menus together first (brain.lua). A pick that is a round for
-- the builder's weapon is queued as a factory's pick is, and stockpiled. A
-- capturing builder builds only while the player is under the withhold
-- count and the hold tick has passed.
-- @quirk ai.builder-withhold-threshold moves only the build limit: an idle
-- capturing builder still circles the base from five build-capable units.
--
-- At a network level the commander builds only within its radius of the
-- start: its site search is centred inside that radius, and a site past it
-- or inside a remembered enemy defence's reach is refused and drawn again
-- (front.lua, README.md "Finishing the game"). With R21's `defence` at
-- `sites` or past it, a defence's or a wall's site is the site network's
-- when it finds one the rules in this paragraph keep (placement.lua), else
-- Classic's search, which leaves the lane's corridor clear of the structures
-- it sites past the base. With R12's `defence` at
-- `prepare` or past it, a defence's site search is centred on the hold
-- point while the approach wants defences, and from `predict` up, while a
-- wave is near the base, the commander builds only within reach of its
-- shelter (defend.lua). With the option `tactics` at `commander` or past
-- it, a commander's site inside any remembered enemy's reach is refused
-- too (tactics.lua, README.md "Win every engagement"), and with `home` its
-- search is centred inside the home's typical radius and a site past the
-- home's build limit is refused (commander.lua, "The commander stays home").

local choice = require("choice")
local defend = require("defend")
local front = require("front")
local knowledge = require("knowledge")
local opening = require("opening")
local place = require("place")
local placement = require("placement")
local rng = require("rng")
local tactics = require("tactics")

local construction = {}

-- R43 round 33: builders asked for a pick in one turn. Each pick reads the
-- menu, runs the production network and searches for a site; seven in one
-- turn came to about six million instructions, past the 250 milliseconds a
-- turn may take on a slower computer late in a large game, and the engine
-- then hands the seat to the built-in player. The task asks this many and
-- runs again on the next tick for the rest, from where it stopped, and sends
-- idle builders to patrol only once every builder has been asked.
construction.TURN_PICKS = 2
-- Where the next turn goes on: the squad, the index of the next builder and
-- the tick it was left on; nil when the last turn asked every builder.
local resume = nil

-- The first builder this turn asks: where the last turn stopped, when it was
-- the tick before in the same squad.
local function first_index(squad, tick)
    if resume ~= nil and resume.squad == squad and resume.tick + 1 == tick then
        return resume.index
    end
    return 1
end

local ability_capture = 0x1000
local commander_patrol_quota = 5
local builder_patrol_radius = 0x1400000
local builder_nudge_radius = 0x100000
local commander_patrol_radius = 0x2800000

local function u32(value)
    return value & 0xFFFFFFFF
end

local function i32(value)
    local bits = u32(value)
    if bits >= 0x80000000 then
        return bits - 0x100000000
    end
    return bits
end

local function div_tz(numer, denom)
    if denom == 0 or numer == 0 then
        return 0
    end
    local negative = (numer < 0) ~= (denom < 0)
    local left = numer < 0 and -numer or numer
    local right = denom < 0 and -denom or denom
    local quot = left // right
    if negative then
        return -quot
    end
    return quot
end

local function mul_u32(a, b)
    local left = u32(a)
    local right = u32(b)
    local a0 = left & 0xFFFF
    local a1 = (left >> 16) & 0xFFFF
    local b0 = right & 0xFFFF
    local b1 = (right >> 16) & 0xFFFF
    local low = a0 * b0
    local mid = a0 * b1 + a1 * b0
    return u32(low + ((mid & 0xFFFF) << 16))
end

local function wrap_add(a, b)
    return i32(u32(a) + u32(b))
end

local function wrap_sub(a, b)
    return i32(u32(a) - u32(b))
end

local function wrap_mul(a, b)
    return i32(mul_u32(a, b))
end

local function raw_of(component)
    if type(component) == "userdata" or type(component) == "table" then
        local method = component.raw
        if type(method) == "function" then
            return i32(method(component))
        end
    end
    return i32(component or 0)
end

local function length_of(x, y, z)
    return i32(geometry.length(fixed.raw(x), fixed.raw(y), fixed.raw(z)):raw())
end

local function point(x, y, z)
    return {x = fixed.raw(x), y = fixed.raw(y), z = fixed.raw(z)}
end

local function negated_scaled(angle, magnitude)
    local sine = i32(-geometry.sine_scaled(angle, fixed.raw(magnitude)):raw())
    local cosine = i32(-geometry.cosine_scaled(angle, fixed.raw(magnitude)):raw())
    return sine, cosine
end

local function captures(row)
    return ((row.abilities or 0) & ability_capture) ~= 0
end

-- The commander's rules (front.lua) at a network level: where its search
-- is centred, and whether a site is kept. A fault turns them off.
local function commander_origin(unit, builder_at, tick, pick)
    if not front.active() or not front.is_commander(unit) then
        return builder_at
    end
    local ok, origin = pcall(front.commander_origin, builder_at)
    if not ok then
        front.fault(origin)
        return builder_at
    end
    return tactics.commander_origin(unit, origin, tick, pick)
end

local function commander_site_ok(unit, site, tick, pick)
    if not front.active() or not front.is_commander(unit) then
        return true
    end
    local ok, kept = pcall(front.commander_site_ok, site, tick)
    if not ok then
        front.fault(kept)
        return true
    end
    return kept and tactics.commander_site_ok(unit, site, tick, pick)
end

-- A round for the builder's first weapon to stockpile: the type's unit name
-- holds MAKENUKE or MAKEANTI, as the build queue tells it.
-- Whether a capturing builder is held back from building this turn.
local function holds_back(row, builders, withhold, held, tick)
    if not captures(row) then
        return false
    end
    return builders >= withhold or (held ~= nil and tick < held)
end

local function stockpile_round(row)
    if type(row) ~= "table" or type(row.unit_name) ~= "string" then
        return false
    end
    return string.find(row.unit_name, "MAKENUKE", 1, true) ~= nil
        or string.find(row.unit_name, "MAKEANTI", 1, true) ~= nil
end

-- What the tick reads before its loop: the squad's size, the withhold
-- count, the hold tick, the tick and the builders counted; nil when the
-- squad cannot be read.
local function tick_state(seat, squad)
    local me = seat.me
    if me == nil or type(me.squad_size) ~= "function" then
        return nil
    end
    local count = me:squad_size(squad)
    if type(count) ~= "number" then
        return nil
    end
    local withhold = 5
    if type(seat.rules) == "table" and type(seat.rules.builder_withhold) == "number" then
        withhold = seat.rules.builder_withhold
    end
    return {
        count = count,
        withhold = withhold,
        held = me.builds_held_until,
        tick = me.tick or 0,
        builders = knowledge.builders(seat),
    }
end

-- The builders run() will ask for a pick this turn, in its order. Reads
-- only: a builder that run() frees from a stuck pick first is not named.
function construction.picking(seat, squad)
    local picking = {}
    local state = tick_state(seat, squad)
    if state == nil then
        return picking
    end
    local me = seat.me
    for index = first_index(squad, state.tick), state.count do
        local unit = me:squad_member(squad, index)
        if unit ~= nil then
            local type_index = unit.type_index
            local row = type(type_index) == "number" and seat.types[type_index] or nil
            if type(row) == "table" and (row.build_count or 0) ~= 0
                and not holds_back(row, state.builders, state.withhold, state.held, state.tick) then
                local present, busy = unit:head_order()
                if present == "ReclaimUnit" then
                    busy = true
                end
                if busy ~= true then
                    picking[#picking + 1] = unit
                    if #picking >= construction.TURN_PICKS then
                        break
                    end
                end
            end
        end
    end
    return picking
end

-- Returns true when builders are left to ask: the task then runs again on
-- the next tick (brain.lua).
function construction.run(seat, squad)
    local state = tick_state(seat, squad)
    if state == nil then
        resume = nil
        return false
    end
    local me = seat.me
    local count = state.count
    local withhold = state.withhold
    local held = state.held
    local tick = state.tick
    local builders = state.builders
    local base = knowledge.base(seat)
    local map = seat.game ~= nil and seat.game.map or nil
    local asked = 0
    for index = first_index(squad, tick), count do
        local unit = me:squad_member(squad, index)
        if unit ~= nil then
            local type_index = unit.type_index
            local row = type(type_index) == "number" and seat.types[type_index] or nil
            if type(row) == "table" and (row.build_count or 0) ~= 0 and asked >= construction.TURN_PICKS then
                local present, busy = unit:head_order()
                if present ~= "ReclaimUnit" and busy ~= true
                    and not holds_back(row, builders, withhold, held, tick) then
                    -- A builder to ask with this turn's asking done: the next
                    -- tick goes on from it.
                    resume = {squad = squad, index = index, tick = tick}
                    return true
                end
            end
            if type(row) == "table" and (row.build_count or 0) ~= 0 then
                local held_back = holds_back(row, builders, withhold, held, tick)
                local present, busy = unit:head_order()
                -- A builder told to reclaim a structure (placement.reclaim) is at work though the order does not
                -- say so: it is left to finish, or to be freed from a stuck order like any other.
                if present == "ReclaimUnit" then
                    busy = true
                end
                if busy == true and choice.stuck(seat, unit) then
                    unit:stop()
                    busy = false
                end
                -- R43 round 29: a commander in the duel builds nothing (tactics.lua).
                if front.is_commander(unit) and tactics.dueling(tick) then
                    held_back = true
                end
                if not held_back and busy ~= true then
                    asked = asked + 1
                    local pick = choice.pick(seat, unit)
                    -- A network pick that finds no site is drawn again from the
                    -- turn's scores (choice.redraw, which answers 0 for a
                    -- Classic pick or when it gives up).
                    while pick ~= 0 do
                        if stockpile_round(seat.types[pick]) then
                            -- A round is no unit to place: the queue stockpiles it.
                            local accepted = unit:queue(pick, 1)
                            choice.ordered(seat, unit, pick, true, accepted == true)
                            break
                        end
                        local position = unit.position
                        local builder_at = {
                            x = raw_of(position.x),
                            y = raw_of(position.y),
                            z = raw_of(position.z),
                        }
                        local origin = defend.site_origin(me, pick, builder_at)
                        -- R21's site network, for a defence or a wall at the
                        -- option `defence`'s `sites` and past it: its choice
                        -- is kept only where the opening, commander and
                        -- shelter rules keep it; else Classic's search.
                        local site = placement.site(me, pick, builder_at, function(candidate)
                            return not opening.site_refused(me, candidate, pick) and not placement.sensor_site_refused(me, candidate, pick)
                                and commander_site_ok(unit, candidate, tick, pick)
                                and defend.commander_site_ok(unit, candidate)
                        end)
                        if site == nil then
                            site = place.build(seat, commander_origin(unit, origin, tick, pick), pick)
                            -- R21: Classic's search leaves the lane's corridor
                            -- clear past the base (placement.lua).
                            local cleared = 0
                            while site ~= nil and placement.blocks(pick, site) do
                                cleared = cleared + 1
                                if cleared >= placement.CLEAR_TRIES then
                                    site = nil
                                else
                                    site = place.build(seat, commander_origin(unit, origin, tick, pick), pick)
                                end
                            end
                        end
                        -- The `home` opening rule: until the seat has an army,
                        -- no site in the enemy's half (opening.lua).
                        if site ~= nil and (opening.site_refused(me, site, pick) or placement.sensor_site_refused(me, site, pick)) then
                            site = nil
                        end
                        local placed = site ~= nil and commander_site_ok(unit, site, tick, pick)
                            and defend.commander_site_ok(unit, site)
                        if placed and captures(row) and map ~= nil then
                            local cells_x = map.width or 0
                            local cells_z = 0
                            if type(map.height) == "function" then
                                cells_z = map:height() or 0
                            end
                            local reach = wrap_mul(
                                div_tz(cells_x * 16 - 32 + cells_z * 16 - 128, 3), 0x10000
                            )
                            local length = length_of(
                                wrap_sub(site.x, base.x), 0, wrap_sub(site.z, base.z)
                            )
                            if length > reach then
                                placed = false
                            end
                        end
                        if placed then
                            local accepted = unit:build(pick, point(site.x, site.y, site.z))
                            choice.ordered(seat, unit, pick, true, accepted == true)
                            break
                        end
                        choice.ordered(seat, unit, pick, false, false)
                        pick = choice.redraw(seat, unit)
                    end
                end
            end
        end
    end
    for index = 1, count do
        local unit = me:squad_member(squad, index)
        if unit ~= nil then
            local type_index = unit.type_index
            local row = type(type_index) == "number" and seat.types[type_index] or nil
            if type(row) == "table" then
                local present, _, idle = unit:head_order()
                if not (present ~= nil and idle ~= true) then
                    if not (captures(row) and builders < commander_patrol_quota) then
                        local position = unit.position
                        local ux = raw_of(position.x)
                        local uy = raw_of(position.y)
                        local uz = raw_of(position.z)
                        if captures(row) then
                            local offset_x = wrap_sub(base.x, ux)
                            local offset_z = wrap_sub(base.z, uz)
                            local length = length_of(offset_x, 0, offset_z)
                            if length > commander_patrol_radius then
                                local angle = rng.below(0x10000)
                                offset_x, offset_z = negated_scaled(angle, commander_patrol_radius)
                            end
                            unit:move(
                                point(wrap_add(base.x, offset_x), uy, wrap_add(base.z, offset_z)),
                                false
                            )
                            unit:patrol(point(base.x, uy, base.z), true)
                        else
                            local offset_x = wrap_sub(base.x, ux)
                            local offset_y = wrap_sub(base.y, uy)
                            local offset_z = wrap_sub(base.z, uz)
                            local length = length_of(offset_x, offset_y, offset_z)
                            local destination_x = base.x
                            local destination_y = base.y
                            local destination_z = base.z
                            if length < builder_patrol_radius then
                                if length < builder_nudge_radius then
                                    local angle = rng.below(0x10000)
                                    offset_x, offset_z = negated_scaled(angle, builder_patrol_radius)
                                    offset_y = 0
                                else
                                    local factor = i32(div_tz(0x140 << 32, length))
                                    local sx, sy, sz = geometry.scale(
                                        fixed.raw(offset_x),
                                        fixed.raw(offset_y),
                                        fixed.raw(offset_z),
                                        fixed.raw(factor)
                                    )
                                    offset_x = i32(sx:raw())
                                    offset_y = i32(sy:raw())
                                    offset_z = i32(sz:raw())
                                end
                                destination_x = wrap_add(ux, offset_x)
                                destination_y = wrap_add(uy, offset_y)
                                destination_z = wrap_add(uz, offset_z)
                            end
                            unit:patrol(point(destination_x, destination_y, destination_z), false)
                        end
                    end
                end
            end
        end
    end
    resume = nil
    return false
end

return construction
