-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- What the seat has seen of its enemies. Classic plays with full awareness
-- and asks the engine for the nearest enemy anywhere on the map; this brain
-- has no full awareness, so it remembers every enemy unit it has seen
-- (type, place, health, when) and answers from that:
--
--   * the nearest enemy in sight now, as a unit handle Classic can attack;
--   * otherwise the nearest place an enemy was last seen, or the nearest
--     start that is not this seat's, as a point a squad patrols to.
--
-- The memory is also the record's enemy set: every unit seen, with the
-- tick it was last seen.

local facts = require("facts")

local sight = {}

-- At most this many remembered units; past it the oldest is forgotten.
local MEMORY_LIMIT = 1024
-- One look at the enemies in sight reads at most this many units.
local LOOK_LIMIT = 512
local LOOK_FIELDS = {"x", "z", "health", "build", "type", "armed", "air", "builder"}
local FIELD_COUNT = #LOOK_FIELDS

local memory = {}
local remembered = 0
local world_width = 0
local world_height = 0
local own_start = nil
local other_starts = {}
local replay = false

sight.memory = memory

local function share(tensor, field, row)
    return tensor:get((field - 1) * LOOK_LIMIT + row):raw() / 65536
end

local function number_of(value)
    if type(value) == "number" then
        return value
    end
    if value == nil then
        return 0
    end
    return value:tonumber()
end

-- The map's size, this seat's start and the other starts, read once.
function sight.setup(game, me, start)
    local map = game.map
    if map ~= nil then
        world_width = map.world_width or 0
        world_height = map.world_height or 0
    end
    own_start = start
    other_starts = {}
    replay = me.replay == true
    local known = false
    local players = me:players()
    -- A replay seat never reads its players' start fields (brain.lua,
    -- start_of).
    if not replay and type(players) == "table" then
        for _, row in ipairs(players) do
            if row.player ~= me.player and row.start_x ~= nil and not me:allied(row.player) then
                other_starts[#other_starts + 1] = {x = number_of(row.start_x), z = number_of(row.start_z)}
                known = true
            end
        end
    end
    if not known and map ~= nil and type(map.starts) == "function" then
        local starts = map:starts()
        if type(starts) == "table" and start ~= nil then
            -- With random starts, every start but the one this seat stands on.
            for _, spot in ipairs(starts) do
                local x = number_of(spot.x)
                local z = number_of(spot.z)
                local dx = x - start.x
                local dz = z - start.z
                if dx * dx + dz * dz > 256 * 256 then
                    other_starts[#other_starts + 1] = {x = x, z = z}
                end
            end
        end
    end
end

local function forget_oldest()
    local oldest_id, oldest_tick = nil, nil
    for id, entry in pairs(memory) do
        if oldest_tick == nil or entry.tick < oldest_tick then
            oldest_id, oldest_tick = id, entry.tick
        end
    end
    if oldest_id ~= nil then
        memory[oldest_id] = nil
        remembered = remembered - 1
    end
end

-- R43 round 8 (decision 91, radar): the seat's radar and sonar contacts keep its memory of the units it has
-- seen where they are. At each look, each contact moves the nearest remembered unit out of sight that moves,
-- within TRACK_RADIUS world units (not one already moved this look), to the contact's place, and marks it seen
-- then: a group's lead and the enemy picture follow the dots the seat's sensors show, not where a unit was
-- last in sight. A contact matches no unit the seat has not seen, since it carries no type, and a contact
-- within VISIBLE_RADIUS of a unit in sight is that unit's own dot.
sight.TRACK_RADIUS = 384
sight.VISIBLE_RADIUS = 48
-- R43 round 20: off at the levels that leave radar tracking out (levels.lua).
sight.TRACK_ON = true
sight.tracked = 0
local CELL = 512

local function track(me, tick, seen_now)
    local contacts = me.radar
    if type(contacts) ~= "table" or #contacts == 0 or world_width <= 0 or world_height <= 0 then
        return
    end
    local cells, visible = {}, {}
    for _, entry in pairs(memory) do
        local info = facts.info[entry.type or 0]
        if entry.world_x ~= nil and (seen_now[entry] or (info ~= nil and info.mobile)) then
            local key = math.floor(entry.world_x / CELL) * 4096 + math.floor(entry.world_z / CELL)
            local into = seen_now[entry] and visible or cells
            local list = into[key]
            if list == nil then
                list = {}
                into[key] = list
            end
            list[#list + 1] = entry
        end
    end
    local radius2 = sight.TRACK_RADIUS * sight.TRACK_RADIUS
    local visible2 = sight.VISIBLE_RADIUS * sight.VISIBLE_RADIUS
    local function in_sight(cx, cz, gx, gz)
        for dx = -1, 1 do
            for dz = -1, 1 do
                for _, entry in ipairs(visible[(gx + dx) * 4096 + gz + dz] or {}) do
                    local ex, ez = entry.world_x - cx, entry.world_z - cz
                    if ex * ex + ez * ez <= visible2 then
                        return true
                    end
                end
            end
        end
        return false
    end
    for at = 1, #contacts do
        local contact = contacts[at]
        local cx, cz = contact.x, contact.z
        if cx ~= nil and cz ~= nil then
            cx, cz = number_of(cx), number_of(cz)
            local gx, gz = math.floor(cx / CELL), math.floor(cz / CELL)
            local best, best_d = nil, nil
            if not in_sight(cx, cz, gx, gz) then
                for dx = -1, 1 do
                    for dz = -1, 1 do
                        for _, entry in ipairs(cells[(gx + dx) * 4096 + gz + dz] or {}) do
                            if not seen_now[entry] then
                                local ex, ez = entry.world_x - cx, entry.world_z - cz
                                local d = ex * ex + ez * ez
                                if d <= radius2 and (best_d == nil or d < best_d) then
                                    best, best_d = entry, d
                                end
                            end
                        end
                    end
                end
            end
            if best ~= nil then
                seen_now[best] = true
                best.world_x, best.world_z = cx, cz
                best.x, best.z = cx / world_width, cz / world_height
                best.tick = tick
                sight.tracked = sight.tracked + 1
            end
        end
    end
end

-- Looks at the enemies in sight now and remembers each one; with `me`, the radar contacts move the rest.
function sight.look(tick, me)
    local set, handles = brain.unit_set({who = "enemies", fields = LOOK_FIELDS, limit = LOOK_LIMIT})
    if set == nil then
        return
    end
    local seen_now = {}
    for row = 1, #handles do
        local handle = handles[row]
        local id = handle.id
        local entry = memory[id]
        if entry == nil then
            if remembered >= MEMORY_LIMIT then
                forget_oldest()
            end
            entry = {}
            memory[id] = entry
            remembered = remembered + 1
        end
        entry.handle = handle
        entry.x = share(set, 1, row)
        entry.z = share(set, 2, row)
        entry.health = share(set, 3, row)
        entry.build = share(set, 4, row)
        entry.type = set:get(4 * LOOK_LIMIT + row):floor()
        if replay and entry.build < 1 then
            -- A replay seat's unit set reads a starting commander as
            -- unbuilt until its first full unit record, about tick 1,000
            -- (engine ticket F23), where a live seat reads it built.
            local info = facts.info[entry.type]
            if info ~= nil and info.is_commander then
                entry.build = 1
            end
        end
        entry.armed = share(set, 6, row)
        entry.air = share(set, 7, row)
        entry.builder = share(set, 8, row)
        entry.world_x = entry.x * world_width
        entry.world_z = entry.z * world_height
        entry.tick = tick
        seen_now[entry] = true
    end
    if me ~= nil and sight.TRACK_ON then
        track(me, tick, seen_now)
    end
end

-- An enemy unit died where the seat may know it.
function sight.forget(unit)
    if unit == nil then
        return
    end
    local id = unit.id
    if memory[id] ~= nil then
        memory[id] = nil
        remembered = remembered - 1
    end
end

function sight.count()
    return remembered
end

-- The remembered units in id order, so a record lists them the same way
-- on every machine.
function sight.sorted()
    local ids = {}
    for id in pairs(memory) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    local list = {}
    for index = 1, #ids do
        list[index] = memory[ids[index]]
    end
    return list
end

-- How far below sea level a unit stands to count as submerged, in world
-- units.
local SUBMERGED_DEPTH = 8
-- How many of the nearest enemies are looked at when the submerged ones
-- are passed over.
local NEAREST_LOOKED = 8

-- The nearest enemy in sight of a point given in 16.16 counts, or nil.
-- With `skip_submerged`, an enemy standing more than SUBMERGED_DEPTH below
-- sea level is passed over, as Classic's search passes over a fully
-- submerged unit; a seen unit's height is what the seat may read.
function sight.nearest_seen(x_raw, z_raw, skip_submerged)
    local limit = skip_submerged and NEAREST_LOOKED or 1
    local set, handles = brain.unit_set({
        who = "enemies",
        fields = {"air"},
        limit = limit,
        near = {x = fixed.raw(x_raw), y = 0, z = fixed.raw(z_raw)},
    })
    if set == nil or #handles == 0 then
        return nil
    end
    if not skip_submerged then
        return handles[1]
    end
    local sea = 0
    if game.map ~= nil then
        sea = game.map.sea_level or 0
    end
    for row = 1, #handles do
        local handle = handles[row]
        local height = handle.y
        if set:get(row):raw() > 0 or height == nil or number_of(height) >= sea - SUBMERGED_DEPTH then
            return handle
        end
    end
    return nil
end

-- Where to look for an enemy no unit sees: the nearest place one was last
-- seen, else the nearest other start, in whole world units, or nil.
function sight.nearest_lead(x_raw, z_raw)
    local x = x_raw / 65536
    local z = z_raw / 65536
    local best, best_distance = nil, nil
    for _, entry in pairs(memory) do
        local dx = entry.world_x - x
        local dz = entry.world_z - z
        local distance = dx * dx + dz * dz
        if best_distance == nil or distance < best_distance or
            (distance == best_distance and entry.tick > best.tick) then
            best, best_distance = entry, distance
        end
    end
    if best ~= nil then
        return {x = math.floor(best.world_x), z = math.floor(best.world_z)}
    end
    for _, spot in ipairs(other_starts) do
        local dx = spot.x - x
        local dz = spot.z - z
        local distance = dx * dx + dz * dz
        if best_distance == nil or distance < best_distance then
            best, best_distance = spot, distance
        end
    end
    if best ~= nil then
        return {x = best.x, z = best.z}
    end
    return nil
end

-- The seat's start and the other starts, in whole world units (front.lua).
function sight.starts()
    return own_start, other_starts
end

-- Forgets every remembered unit within `radius` world units of (x, z) that
-- was not seen at or after tick `before`: a squad stood there and found
-- nothing (front.lua). Returns how many were forgotten.
function sight.forget_near(x, z, radius, before)
    local gone = {}
    local reach = radius * radius
    for id, entry in pairs(memory) do
        local dx = entry.world_x - x
        local dz = entry.world_z - z
        if entry.tick < before and dx * dx + dz * dz <= reach then
            gone[#gone + 1] = id
        end
    end
    for _, id in ipairs(gone) do
        memory[id] = nil
        remembered = remembered - 1
    end
    return #gone
end

-- Remembered places in sight again where nothing was seen this look are
-- stale: the unit has moved on. They are forgotten, so a lead points at a
-- place worth going to.
function sight.prune(me, tick)
    local stale = {}
    for id, entry in pairs(memory) do
        if entry.tick < tick and me:sees(math.floor(entry.world_x), math.floor(entry.world_z)) then
            stale[#stale + 1] = id
        end
    end
    for _, id in ipairs(stale) do
        memory[id] = nil
        remembered = remembered - 1
    end
end

sight.number_of = number_of
sight.FIELD_COUNT = FIELD_COUNT

return sight
