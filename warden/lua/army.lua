-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The army network's Lua: every 60 ticks it groups the seat's army into
-- squads, builds each squad's three inputs exactly as the trainer does
-- (`armynet/layout.py`, `armynet/samples.py`, `armynet/inputs.py`), runs
-- the network `army` and turns its answer into squad orders.
--
-- The learned brain runs it from plan.lua, which calls
--
--     local army = require("army")
--     army.setup(game, deps)          -- in start
--     army.turn(me, tick)             -- every turn: it reads the squads every
--                                     -- 60 ticks and runs the network for a
--                                     -- few squads a turn
--
-- `deps` gives what the learned brain already reads (brains/learned/lua):
--
--   deps.static_of(type_index)  rows.static_of: the scaled static columns
--   deps.static_names           rows.STATIC: their names (brain 0.1 writes 93,
--                               brain 0.2 184); the columns are found by name
--   deps.memory()               sight.sorted(): remembered enemies, each with
--                               handle, x, z (shares), health, build, type
--                               and tick (last seen)
--   deps.economy(me, tick)      the 15 values of a state line's `economy`
--   deps.economy_read(me)       the 10 values of its `economy_read`
--   deps.map_values()           rows.map_values(): the 24 map columns
--   deps.own_start()            the seat's start, {x, z} in world units
--                               (brain.lua's start_of); the enemies' starts
--                               are not an input (armynet/maps.py says why)
--   deps.dump(info)             optional: called with each squad's inputs as
--                               numbers, for the parity check (armynet/parity.py)
--   deps.network                brain.network("army")
--   deps.record                 optional: true writes one run in
--                               RECORD_EVERY to the record (kind 5: the
--                               three inputs and the choice), at level
--                               `record`
--   deps.held(handle)           optional: true for a unit the learned brain
--                               holds (gone back for repair, tactics.lua),
--                               which is given no order
--
-- No input names a unit, a mod or a map: a type enters by its numbers
-- (its static row), a place as a share of the map.

local rng = require("rng")
local stagger = require("stagger")

local army = {}

army.STEP = 60
-- The squads are read at tick % STEP == PHASE and run from the next turn:
-- in a long game the read alone is a large turn, and tick % 60 == 0 is
-- where Classic's structures task and the production network also fall.
army.PHASE = 20
army.GRID = 16
army.CANDIDATES = 32
army.MAX_SQUADS = 24
army.PER_TURN = 4
-- With deps.record, the network runs written to the record: one in this
-- many, counted over the match (army.stats.runs).
army.RECORD_EVERY = 64
army.recorded = 0
-- With deps.record, a squad the network sends somewhere goes to a cell
-- drawn from the softmax of the cell scores at this temperature, from the
-- brain's own random stream, so its own games try other places; at 0.5 the
-- three best cells hold about two thirds of the draw. Every other level
-- takes the best cell (army.temperature 0).
army.EXPLORE_TEMPERATURE = 0.5
army.temperature = 0

-- Grouping, as the trainer groups (world units, over the last 60 ticks).
army.LINK = 320
army.LINK_AIR = 640
army.SAME_MOVE = 64
army.MOVING = 8
army.HEADING_TICKS = 300
army.HEADING_FAR_TICKS = 600
army.FRESH_MINUTES = 0.1
army.NO_ENEMY = 2
army.RELATIVE = 4

-- The inputs, in the trainer's order (armynet/layout.py).
army.PLANES = {
    "squad", "heading", "heading_far", "own_army",
    "own_static", "own_builders", "enemy_army", "enemy_static", "enemy_fresh",
    "enemy_threat", "enemy_value", "contacts", "explored", "water", "height",
    "metal", "own_start",
    "rel_x", "rel_z", "rel_dist", "heading_dist",
    "c_size", "c_metal", "c_dps", "c_speed", "c_air", "c_ratio",
}
army.SQUAD = {
    "size", "metal", "toughness", "dps", "range", "speed_min", "speed_mean",
    "air", "hover", "naval", "spread", "dx", "dz", "moving", "cx", "cz",
    "home_dist", "enemy_dist", "seen_dist", "army_share", "squads", "squad_rank",
}
army.SEAT = {
    "own_army_metal", "own_army_count", "enemy_army_metal", "enemy_army_count",
    "enemy_static_count", "contact_count", "map_area", "water_share", "metal_total",
}
army.ENEMY = {
    "valid", "dx", "dz", "dist", "beyond_range", "age", "fresh", "health",
    "build", "armed", "mobile", "air", "static", "commander", "builder",
    "metal", "dps", "range", "speed", "heading_cos", "heading_dist", "rank",
}
army.MODES = {"hold", "move", "attack"}
-- The match line's map columns the seat part reads (1-based).
local MAP_AREA, WATER_SHARE, METAL_TOTAL = 7, 6, 11

-- The static columns read, by name (rows.STATIC). The positions are brain
-- 0.1's and 0.2's alike (0.2 adds its category words after them); they are
-- the fallback when deps.static_names is not given.
local COLUMN_NAMES = {
    build_cost_metal = "unit.build_cost_metal", max_damage = "unit.max_damage",
    max_velocity = "unit.max_velocity", sight_distance = "unit.sight_distance",
    min_water_depth = "unit.min_water_depth", bmcode = "unit.bmcode", builder = "unit.builder",
    canmove = "unit.canmove", canfly = "unit.canfly", canhover = "unit.canhover",
    commander = "unit.commander",
}
local COLUMN = {
    build_cost_metal = 2, max_damage = 14, max_velocity = 15,
    sight_distance = 18, min_water_depth = 26, bmcode = 27, builder = 28,
    canmove = 29, canfly = 30, canhover = 31, commander = 32,
}
local WEAPON_COLUMN = {}
for slot = 1, 3 do
    local base = 38 + (slot - 1) * 11
    WEAPON_COLUMN[slot] = {range = base + 1, reload = base + 2, damage = base + 4, burst = base + 6}
end
local MISSING_RANGE = 32767
-- (distance - range) / BEYOND_SCALE, within +-BEYOND_LIMIT; movement / 64
-- within +-MOVE_LIMIT, as armynet/samples.py.
army.BEYOND_SCALE = 512
army.BEYOND_LIMIT = 60
army.MOVE_LIMIT = 16

local deps = nil
local world_width, world_height = 1, 1
local numbers = {}
local last_seen = {}
local last_order = {}
-- The route answers kept (reaches_cell), since when, and the turn they were last asked in.
local route_seen = {}
local route_since = 0
local route_tick = -1
local terrain = nil
local plan = nil

-- What the army part did, for a brain's status lines: squad reads, network
-- runs, each mode chosen, and unit orders given.
army.stats = {plans = 0, squads = 0, runs = 0, hold = 0, move = 0, attack = 0, orders = 0, attacks_given = 0}
-- The units given an order since the caller last cleared it (unit id ->
-- true): the learned brain leaves them to the network for a while.
army.last_ordered = {}
-- An attack is given only on a remembered enemy within this many cells of
-- the chosen cell, the nearest one to it (the network finds one attack in
-- five and picks its target no better than the nearest enemy, I09's
-- README); otherwise the squad moves to the cell.
army.ATTACK_CELLS = 2
-- Squad members left out of an order because their movement class has no
-- route to the chosen cell (a land unit sent onto an island, a ship sent
-- inland), and squads that kept no member: no order is given to them.
army.unreachable = 0
army.unreachable_squads = 0
-- Always on since R04 (it was I12's option `army_reach`): a fix, not a
-- choice (decision 51). Off, every member would be ordered, as in 0.4.
army.reach_check = true

local function unlog(value)
    if value > 0 then
        return math.exp(value) - 1
    elseif value < 0 then
        return -(math.exp(-value) - 1)
    end
    return 0
end

local function clamp(value, low, high)
    if value < low then
        return low
    elseif value > high then
        return high
    end
    return value
end

-- A type's army numbers from its static row, as armynet/units.py reads them.
local function numbers_of(type_index)
    local found = numbers[type_index]
    if found ~= nil then
        return found
    end
    local row = deps.static_of(type_index) or {}
    local function at(column)
        return row[column] or 0
    end
    local dps, reach = 0, 0
    for slot = 1, 3 do
        local columns = WEAPON_COLUMN[slot]
        local damage = unlog(at(columns.damage))
        local burst = math.max(1, math.floor(unlog(at(columns.burst)) + 0.5))
        local reload = math.max(1, math.floor(unlog(at(columns.reload)) + 0.5))
        local weapon_range = unlog(at(columns.range))
        if damage > 0 then
            dps = dps + damage * burst * 30 / reload
            if weapon_range < MISSING_RANGE - 1 and weapon_range > reach then
                reach = weapon_range
            end
        end
    end
    local air = at(COLUMN.canfly) > 0.5
    local hover = at(COLUMN.canhover) > 0.5
    local mobile = at(COLUMN.canmove) > 0.5 and unlog(at(COLUMN.bmcode)) > 0.5
    local builder = at(COLUMN.builder) > 0.5
    local commander = at(COLUMN.commander) > 0.5
    found = {
        metal = at(COLUMN.build_cost_metal),
        metal_raw = unlog(at(COLUMN.build_cost_metal)),
        health_raw = unlog(at(COLUMN.max_damage)),
        dps = math.log(1 + dps),
        dps_raw = dps,
        range = math.log(1 + reach),
        range_raw = reach,
        speed = at(COLUMN.max_velocity),
        sight_raw = unlog(at(COLUMN.sight_distance)),
        air = air and 1 or 0,
        hover = hover and 1 or 0,
        naval = (unlog(at(COLUMN.min_water_depth)) > 0 and not air and not hover) and 1 or 0,
        mobile = mobile,
        builder = builder,
        builds = builder or commander,
        commander = commander,
        army = mobile and not builder and not commander and dps > 0,
    }
    numbers[type_index] = found
    return found
end

local function cell_of(xs, zs)
    local column = clamp(math.floor(xs * army.GRID), 0, army.GRID - 1)
    local row = clamp(math.floor(zs * army.GRID), 0, army.GRID - 1)
    return row * army.GRID + column
end

local function cell_centre(cell)
    local row = cell // army.GRID
    local column = cell % army.GRID
    return (column + 0.5) / army.GRID, (row + 0.5) / army.GRID
end

local function blank_plane()
    local plane = {}
    for at = 1, army.GRID * army.GRID do
        plane[at] = 0
    end
    return plane
end

local function add_to(plane, xs, zs, weight)
    local at = cell_of(xs, zs) + 1
    plane[at] = plane[at] + (weight or 1)
end

local function log1p_plane(plane, divisor)
    local out = {}
    for at = 1, #plane do
        out[at] = math.log(1 + math.max(plane[at], 0)) / (divisor or 1)
    end
    return out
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

function army.setup(game, given)
    deps = given
    local map = game.map
    if map ~= nil then
        world_width = math.max(1, map.world_width or 1)
        world_height = math.max(1, map.world_height or 1)
    end
    if type(deps.static_names) == "table" then
        local where = {}
        for at, name in ipairs(deps.static_names) do
            where[name] = at
        end
        for key, name in pairs(COLUMN_NAMES) do
            COLUMN[key] = where[name] or COLUMN[key]
        end
        for slot = 1, 3 do
            local prefix = "unit.weapon" .. slot .. "_"
            local columns = WEAPON_COLUMN[slot]
            columns.range = where[prefix .. "range"] or columns.range
            columns.reload = where[prefix .. "reload_ticks"] or columns.reload
            columns.damage = where[prefix .. "damage_default"] or columns.damage
            columns.burst = where[prefix .. "burst"] or columns.burst
        end
    end

    numbers = {}
    last_seen = {}
    last_order = {}
    terrain = nil
    plan = nil
    class_names = {}
    route_seen = {}
    route_since = 0
    route_tick = -1
    army.unreachable = 0
    army.unreachable_squads = 0
    army.stats = {plans = 0, squads = 0, runs = 0, hold = 0, move = 0, attack = 0, orders = 0, attacks_given = 0}
    army.recorded = 0
    army.temperature = deps.record and army.EXPLORE_TEMPERATURE or 0
end

-- Terrain planes (water, height / 64, log(1 + metal)), read once.
local function terrain_planes()
    if terrain ~= nil then
        return terrain
    end
    local grid = brain.grid({"water", "height", "metal"}, army.GRID)
    local cells = army.GRID * army.GRID
    terrain = {water = blank_plane(), height = blank_plane(), metal = blank_plane()}
    if grid ~= nil then
        for at = 1, cells do
            terrain.water[at] = grid:get(at):raw() / 65536
            terrain.height[at] = grid:get(cells + at):raw() / 65536 / 64
            terrain.metal[at] = math.log(1 + math.max(grid:get(2 * cells + at):raw() / 65536, 0))
        end
    end
    return terrain
end

-- The seat's units now: place (shares and world units), type, build and
-- the displacement over the last 60 ticks (world units).
local function own_units(me, tick)
    local count = clamp(me:unit_count(), 1, 1024)
    local fields = {"x", "z", "type", "build"}
    local set, handles = brain.unit_set({who = "own", fields = fields, limit = count})
    local list = {}
    if set == nil then
        return list
    end
    local seen_now = {}
    for row = 1, #handles do
        local handle = handles[row]
        local xs = set:get(row):raw() / 65536
        local zs = set:get(count + row):raw() / 65536
        local type_index = set:get(2 * count + row):floor()
        local build = set:get(3 * count + row):raw() / 65536
        local unit = {
            handle = handle, xs = xs, zs = zs, x = xs * world_width, z = zs * world_height,
            type = type_index, build = build, numbers = numbers_of(type_index), dx = 0, dz = 0,
        }
        local before = last_seen[handle.id]
        if before ~= nil and tick > before.tick then
            local scale = army.STEP / (tick - before.tick)
            unit.dx = (unit.x - before.x) * scale
            unit.dz = (unit.z - before.z) * scale
        end
        seen_now[handle.id] = {x = unit.x, z = unit.z, tick = tick}
        list[#list + 1] = unit
    end
    last_seen = seen_now
    return list
end

-- Single-linkage groups, largest first, then west to east and north to
-- south by their centre, as armynet/samples.py cluster().
local function cluster(units)
    local parent = {}
    for index = 1, #units do
        parent[index] = index
    end
    local function root(index)
        while parent[index] ~= index do
            parent[index] = parent[parent[index]]
            index = parent[index]
        end
        return index
    end
    for left = 1, #units do
        local a = units[left]
        for right = left + 1, #units do
            local b = units[right]
            local same_air = a.numbers.air == b.numbers.air
            if same_air then
                local reach = (a.numbers.air == 1) and army.LINK_AIR or army.LINK
                local ddx, ddz = a.x - b.x, a.z - b.z
                local mdx, mdz = a.dx - b.dx, a.dz - b.dz
                if ddx * ddx + ddz * ddz < reach * reach and mdx * mdx + mdz * mdz < army.SAME_MOVE * army.SAME_MOVE then
                    local ra, rb = root(left), root(right)
                    if ra ~= rb then
                        parent[math.max(ra, rb)] = math.min(ra, rb)
                    end
                end
            end
        end
    end
    local groups, order = {}, {}
    for index = 1, #units do
        local key = root(index)
        if groups[key] == nil then
            groups[key] = {}
            order[#order + 1] = key
        end
        local members = groups[key]
        members[#members + 1] = units[index]
    end
    local list = {}
    for _, key in ipairs(order) do
        local sx, sz = 0, 0
        for _, unit in ipairs(groups[key]) do
            sx, sz = sx + unit.x, sz + unit.z
        end
        local count = #groups[key]
        list[#list + 1] = {members = groups[key], cx = sx / count, cz = sz / count}
    end
    table.sort(list, function(a, b)
        if #a.members ~= #b.members then
            return #a.members > #b.members
        end
        if a.cx ~= b.cx then
            return a.cx < b.cx
        end
        return a.cz < b.cz
    end)
    return list
end

-- Classic's home: armed structures, else structures, else builders.
local function home_of(units)
    local sums = {{0, 0, 0}, {0, 0, 0}, {0, 0, 0}}
    local function add(kind, unit)
        local sum = sums[kind]
        sum[1], sum[2], sum[3] = sum[1] + unit.xs, sum[2] + unit.zs, sum[3] + 1
    end
    for _, unit in ipairs(units) do
        local n = unit.numbers
        if not n.mobile then
            add(2, unit)
            if n.dps_raw > 0 then
                add(1, unit)
            end
        elseif n.builds then
            add(3, unit)
        end
    end
    for kind = 1, 3 do
        local sum = sums[kind]
        if sum[3] > 0 then
            return sum[1] / sum[3], sum[2] / sum[3]
        end
    end
    return nil
end

local function remembered(tick)
    local list = {}
    for _, entry in ipairs(deps.memory()) do
        if (entry.type or 0) >= 1 then
            local n = numbers_of(entry.type)
            list[#list + 1] = {
                entry = entry, xs = entry.x, zs = entry.z, health = entry.health or 0,
                build = entry.build or 0, numbers = n, age = (tick - (entry.tick or tick)) / 1800,
            }
        end
    end
    return list
end

local function contact_list()
    local set = brain.unit_set({who = "contacts", fields = {"x", "z"}, limit = 256})
    local list = {}
    if set == nil then
        return list
    end
    for row = 1, 256 do
        local xs = set:get(row):raw() / 65536
        local zs = set:get(256 + row):raw() / 65536
        if xs ~= 0 or zs ~= 0 then
            list[#list + 1] = {xs = xs, zs = zs}
        end
    end
    return list
end

-- The planes every squad of the seat shares this turn, in PLANES order
-- from own_static to own_start.
local function seat_planes(units, enemies, contacts, starts)
    local own_static, own_builders = blank_plane(), blank_plane()
    for _, unit in ipairs(units) do
        if not unit.numbers.mobile then
            add_to(own_static, unit.xs, unit.zs)
        elseif unit.numbers.builds then
            add_to(own_builders, unit.xs, unit.zs)
        end
    end
    local enemy_army, enemy_static, enemy_fresh = blank_plane(), blank_plane(), blank_plane()
    local threat, value = blank_plane(), blank_plane()
    for _, enemy in ipairs(enemies) do
        local n = enemy.numbers
        if n.dps_raw > 0 and n.mobile then
            add_to(enemy_army, enemy.xs, enemy.zs)
        end
        if not n.mobile then
            add_to(enemy_static, enemy.xs, enemy.zs)
        end
        if enemy.age <= army.FRESH_MINUTES then
            add_to(enemy_fresh, enemy.xs, enemy.zs)
        end
        add_to(threat, enemy.xs, enemy.zs, n.dps_raw)
        add_to(value, enemy.xs, enemy.zs, n.metal_raw)
    end
    local contact_plane = blank_plane()
    for _, contact in ipairs(contacts) do
        add_to(contact_plane, contact.xs, contact.zs)
    end
    local explored = blank_plane()
    local grid = brain.grid({"explored"}, army.GRID)
    if grid ~= nil then
        for at = 1, army.GRID * army.GRID do
            explored[at] = grid:get(at):raw() / 65536
        end
    end
    local own_start = blank_plane()
    if starts ~= nil and starts.own ~= nil then
        own_start[cell_of(starts.own.x, starts.own.z) + 1] = 1
    end
    local ground = terrain_planes()
    return {
        log1p_plane(own_static), log1p_plane(own_builders), log1p_plane(enemy_army),
        log1p_plane(enemy_static), log1p_plane(enemy_fresh), log1p_plane(threat, 4),
        log1p_plane(value, 4), log1p_plane(contact_plane), explored, ground.water,
        ground.height, ground.metal, own_start,
    }
end

local function append_plane(values, plane)
    for at = 1, #plane do
        values[#values + 1] = plane[at]
    end
end

local function constant_plane(values, value)
    for _ = 1, army.GRID * army.GRID do
        values[#values + 1] = value
    end
end

-- One squad's three tensors and what the answer needs to become orders.
local function squad_inputs(squad, rank, context)
    local members = squad.members
    local size = #members
    local sx, sz, mdx, mdz = 0, 0, 0, 0
    local metal, toughness, dps, reach = 0, 0, 0, 0
    local speed_min, speed_sum = math.huge, 0
    local air, hover, naval, moving = 0, 0, 0, 0
    for _, unit in ipairs(members) do
        local n = unit.numbers
        sx, sz = sx + unit.x, sz + unit.z
        mdx, mdz = mdx + unit.dx, mdz + unit.dz
        metal = metal + n.metal_raw
        toughness = toughness + n.health_raw
        dps = dps + n.dps_raw
        reach = math.max(reach, n.range_raw)
        speed_min = math.min(speed_min, n.speed)
        speed_sum = speed_sum + n.speed
        air, hover, naval = air + n.air, hover + n.hover, naval + n.naval
        if unit.dx * unit.dx + unit.dz * unit.dz > army.MOVING * army.MOVING then
            moving = moving + 1
        end
    end
    local centre_x, centre_z = sx / size, sz / size
    mdx, mdz = mdx / size, mdz / size
    local spread = 0
    for _, unit in ipairs(members) do
        local ex, ez = unit.x - centre_x, unit.z - centre_z
        spread = spread + ex * ex + ez * ez
    end
    spread = math.sqrt(spread / size)
    local cx, cz = centre_x / world_width, centre_z / world_height
    local enemies = context.enemies
    local distance = {}
    local enemy_dist, seen_dist = army.NO_ENEMY, army.NO_ENEMY
    for index, enemy in ipairs(enemies) do
        local d = math.sqrt((enemy.xs - cx) ^ 2 + (enemy.zs - cz) ^ 2)
        distance[index] = d
        enemy_dist = math.min(enemy_dist, d)
        if enemy.age <= army.FRESH_MINUTES then
            seen_dist = math.min(seen_dist, d)
        end
    end
    local home_dist = army.NO_ENEMY
    if context.home_x ~= nil then
        home_dist = math.sqrt((context.home_x - cx) ^ 2 + (context.home_z - cz) ^ 2)
    end
    local squad_part = {
        math.log(1 + size), math.log(1 + metal), math.log(1 + toughness), math.log(1 + dps),
        math.log(1 + reach), speed_min, speed_sum / size, air / size, hover / size, naval / size,
        math.log(1 + spread), clamp(mdx / 64, -army.MOVE_LIMIT, army.MOVE_LIMIT),
        clamp(mdz / 64, -army.MOVE_LIMIT, army.MOVE_LIMIT), moving / size, cx, cz,
        home_dist, enemy_dist, seen_dist, metal / math.max(context.army_metal, 1),
        math.log(1 + context.squad_count), (rank - 1) / math.max(1, context.squad_count),
    }
    local vector = {}
    for _, part in ipairs({squad_part, context.economy, context.economy_read, context.seat_part}) do
        for _, value in ipairs(part) do
            vector[#vector + 1] = value
        end
    end

    -- Planes.
    local heading_x = cx + mdx / world_width * army.HEADING_TICKS / army.STEP
    local heading_z = cz + mdz / world_height * army.HEADING_TICKS / army.STEP
    local far_x = cx + mdx / world_width * army.HEADING_FAR_TICKS / army.STEP
    local far_z = cz + mdz / world_height * army.HEADING_FAR_TICKS / army.STEP
    local heading_cell = cell_of(heading_x, heading_z)
    local squad_plane, heading_plane, far_plane = blank_plane(), blank_plane(), blank_plane()
    for _, unit in ipairs(members) do
        add_to(squad_plane, unit.xs, unit.zs, 1 / size)
    end
    heading_plane[heading_cell + 1] = 1
    far_plane[cell_of(far_x, far_z) + 1] = 1
    local others = {}
    for at = 1, #context.army_plane do
        others[at] = context.army_plane[at]
    end
    for _, unit in ipairs(members) do
        local at = cell_of(unit.xs, unit.zs) + 1
        others[at] = others[at] - 1
    end
    local values = {}
    append_plane(values, squad_plane)
    append_plane(values, heading_plane)
    append_plane(values, far_plane)
    append_plane(values, log1p_plane(others))
    for _, plane in ipairs(context.shared) do
        append_plane(values, plane)
    end
    local hx, hz = cell_centre(heading_cell)
    local rel_x, rel_z, rel_dist, heading_dist = {}, {}, {}, {}
    for cell = 0, army.GRID * army.GRID - 1 do
        local px, pz = cell_centre(cell)
        rel_x[cell + 1] = (px - cx) * army.RELATIVE
        rel_z[cell + 1] = (pz - cz) * army.RELATIVE
        rel_dist[cell + 1] = math.sqrt((px - cx) ^ 2 + (pz - cz) ^ 2) * army.RELATIVE
        heading_dist[cell + 1] = math.sqrt((px - hx) ^ 2 + (pz - hz) ^ 2) * army.RELATIVE
    end
    append_plane(values, rel_x)
    append_plane(values, rel_z)
    append_plane(values, rel_dist)
    append_plane(values, heading_dist)
    local ratio = clamp((context.seat_part[1] - context.seat_part[3]) / 4, -3, 3)
    for _, value in ipairs({squad_part[1] / 3, squad_part[2] / 10, squad_part[4] / 8, squad_part[7], squad_part[8], ratio}) do
        constant_plane(values, value)
    end

    -- Enemy rows: the 32 nearest remembered enemies, nearest first.
    local order = {}
    for index = 1, #enemies do
        order[index] = index
    end
    table.sort(order, function(a, b)
        if distance[a] ~= distance[b] then
            return distance[a] < distance[b]
        end
        return a < b
    end)
    local norm = math.sqrt((mdx / world_width) ^ 2 + (mdz / world_height) ^ 2)
    local fields = #army.ENEMY
    local table_values = {}
    for at = 1, fields * army.CANDIDATES do
        table_values[at] = 0
    end
    local chosen = {}
    for slot = 1, math.min(army.CANDIDATES, #order) do
        local enemy = enemies[order[slot]]
        local n = enemy.numbers
        local dx, dz = enemy.xs - cx, enemy.zs - cz
        local dist = distance[order[slot]]
        local world = math.sqrt((dx * world_width) ^ 2 + (dz * world_height) ^ 2)
        local cosine = 0
        if norm > 1e-6 and dist > 1e-6 then
            cosine = (dx * mdx / world_width + dz * mdz / world_height) / (dist * norm)
        end
        local row = {
            1, dx * 4, dz * 4, dist * 4,
            clamp((world - reach) / army.BEYOND_SCALE, -army.BEYOND_LIMIT, army.BEYOND_LIMIT),
            math.min(enemy.age, 5),
            enemy.age <= army.FRESH_MINUTES and 1 or 0, enemy.health, enemy.build,
            n.dps_raw > 0 and 1 or 0, n.mobile and 1 or 0, n.air, n.mobile and 0 or 1,
            n.commander and 1 or 0, n.builder and 1 or 0, n.metal, n.dps, n.range, n.speed,
            cosine, math.sqrt((enemy.xs - heading_x) ^ 2 + (enemy.zs - heading_z) ^ 2) * 4,
            (slot - 1) / army.CANDIDATES,
        }
        for field = 1, fields do
            table_values[(field - 1) * army.CANDIDATES + slot] = row[field]
        end
        chosen[slot] = enemy
    end
    if deps.dump ~= nil then
        local cells = army.GRID * army.GRID
        local plane_sums, enemy_sums = {}, {}
        for plane = 1, #army.PLANES do
            local sum = 0
            for at = (plane - 1) * cells + 1, plane * cells do
                sum = sum + values[at]
            end
            plane_sums[plane] = sum
        end
        for field = 1, fields do
            local sum = 0
            for slot = 1, army.CANDIDATES do
                sum = sum + table_values[(field - 1) * army.CANDIDATES + slot]
            end
            enemy_sums[field] = sum
        end
        deps.dump({
            tick = context.tick, rank = rank, size = size, vector = vector, planes = plane_sums,
            enemies = enemy_sums,
        })
    end
    return {
        planes = brain.tensor(values, {#army.PLANES, army.GRID, army.GRID}),
        squad = brain.tensor(vector, {#vector}),
        enemies = brain.tensor(table_values, {fields, army.CANDIDATES, 1}),
    }, chosen
end

-- The network's answer as a decision: mode, destination cell and target.
function army.read(output, candidates)
    local cells = army.GRID * army.GRID
    local best_cell, best_score = 0, -math.huge
    for cell = 1, cells do
        local score = output:get(cell):raw()
        if score > best_score then
            best_cell, best_score = cell - 1, score
        end
    end
    local best_target, target_score = nil, -math.huge
    for slot = 1, candidates do
        local score = output:get(cells + slot):raw()
        if score > target_score then
            best_target, target_score = slot, score
        end
    end
    local mode, mode_score = 1, -math.huge
    for index = 1, #army.MODES do
        local score = output:get(cells + army.CANDIDATES + index):raw()
        if score > mode_score then
            mode, mode_score = index, score
        end
    end
    if army.temperature > 0 and army.MODES[mode] ~= "hold" then
        best_cell = army.draw_cell(output, army.temperature)
    end
    return army.MODES[mode], best_cell, best_target
end

-- A cell (from 0) drawn from the softmax of the cell scores over
-- `temperature`, from the brain's own random stream.
function army.draw_cell(output, temperature)
    local cells = army.GRID * army.GRID
    local scores, top = {}, -math.huge
    for cell = 1, cells do
        local score = output:get(cell):raw() / 65536
        scores[cell] = score
        if score > top then
            top = score
        end
    end
    local weights, total = {}, 0
    for cell = 1, cells do
        local weight = math.exp((scores[cell] - top) / temperature)
        weights[cell] = weight
        total = total + weight
    end
    local draw = rng.below(1000000) / 1000000 * total
    for cell = 1, cells do
        draw = draw - weights[cell]
        if draw < 0 then
            return cell - 1
        end
    end
    return cells - 1
end

local function point_of(cell)
    local xs, zs = cell_centre(cell)
    return {x = fixed.raw(math.floor(xs * world_width * 65536)), y = 0, z = fixed.raw(math.floor(zs * world_height * 65536))}
end

-- A type's movement class name, or false for one that flies (it reaches
-- every cell) or names no class (nothing to ask the map).
local class_names = {}

local function class_of(type_index)
    local cached = class_names[type_index]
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
    class_names[type_index] = name
    return name
end

-- Whether a unit of `class` standing at (x, z) has a route to the cell's
-- centre. Asked once per class, 64-unit start cell and goal, and the answer
-- (the first member's of the start cell) is kept for up to ROUTE_KEEP ticks:
-- a scattered squad stands in more start cells than one turn may ask about,
-- and it is ordered once all of them are answered. Kept for one turn only,
-- such a squad began again on every turn, was never ordered, and cost the
-- match every tick the turn's searches took.
--
-- `map:reachable` is asked first. It takes unseen ground as open, so its no
-- is final, and it costs one look over the map for a class and turn however
-- many cells ask; a search that finds no route goes over all the ground the
-- unit can get to, each time. Only its yes needs `map:route`, which reads the
-- terrain whether or not the seat has seen it. A turn asks about at most
-- ROUTE_CLASSES classes and ROUTES_PER_TURN routes, and a search that found
-- none is the turn's last. Nil when the turn's are spent: the squad goes on
-- where it stopped on the next turn.
army.ROUTES_PER_TURN = 4
army.ROUTE_CLASSES = 3
army.ROUTE_KEEP = 900
local route_asked = 0
local route_classes = {}
local route_class_count = 0

local function reaches_cell(class, x, z, cell, tick)
    if route_tick ~= tick then
        route_tick = tick
        route_asked = 0
        route_classes = {}
        route_class_count = 0
        if tick - route_since >= army.ROUTE_KEEP or tick < route_since then
            route_seen = {}
            route_since = tick
        end
    end
    local from_x = math.floor(x)
    local from_z = math.floor(z)
    local key = class .. ":" .. tostring(from_x // 64) .. ":" .. tostring(from_z // 64) .. ":" .. tostring(cell)
    local known = route_seen[key]
    if known ~= nil then
        return known
    end
    if route_asked >= army.ROUTES_PER_TURN then
        return nil
    end
    if not route_classes[class] then
        if route_class_count >= army.ROUTE_CLASSES then
            return nil
        end
        route_classes[class] = true
        route_class_count = route_class_count + 1
    end
    local xs, zs = cell_centre(cell)
    local from = {x = from_x, z = from_z}
    local to = {x = math.floor(xs * world_width), z = math.floor(zs * world_height)}
    local ok, meets = pcall(game.map.reachable, game.map, from, to, class)
    local reached = true
    if ok and meets == false then
        reached = false
    else
        route_asked = route_asked + 1
        local route
        ok, route = pcall(game.map.route, game.map, from, to, class)
        if ok and route == nil then
            reached = false
            route_asked = army.ROUTES_PER_TURN
        end
    end
    route_seen[key] = reached
    return reached
end

-- The members that can reach the cell; one member per class and start
-- cell asks the map. Nil when this turn's routes ran out first: the squad
-- is ordered on a later turn, from the network's answer it already has.
local function reachable_members(members, cell, tick)
    if not army.reach_check then
        return members
    end
    local kept = {}
    local dropped = 0
    for _, unit in ipairs(members) do
        local class = class_of(unit.type)
        local reached = true
        if class ~= false then
            reached = reaches_cell(class, unit.x, unit.z, cell, tick)
            if reached == nil then
                return nil
            end
        end
        if reached then
            kept[#kept + 1] = unit
        else
            dropped = dropped + 1
        end
    end
    army.unreachable = army.unreachable + dropped
    return kept
end
army.reachable_members = reachable_members

-- Give each member the order unless it already has it, or the learned
-- brain holds it (deps.held: a unit gone back for repair, tactics.lua).
local function order_squad(members, mode, cell, target)
    for _, unit in ipairs(members) do
        local handle = unit.handle
        local key
        if mode == "attack" and target ~= nil then
            key = "attack:" .. tostring(target.id)
        else
            key = "move:" .. tostring(cell)
        end
        if last_order[handle.id] ~= key and not (deps.held ~= nil and deps.held(handle)) then
            if mode == "attack" and target ~= nil then
                handle:attack(target)
                army.stats.attacks_given = army.stats.attacks_given + 1
            else
                handle:move(point_of(cell))
            end
            last_order[handle.id] = key
            army.last_ordered[handle.id] = true
            army.stats.orders = army.stats.orders + 1
        end
    end
end

-- The remembered enemy nearest a cell's centre, within ATTACK_CELLS cells,
-- as a handle to attack, or nil.
local function nearest_to_cell(enemies, cell)
    local cx, cz = cell_centre(cell)
    local best, best_distance = nil, nil
    local limit = army.ATTACK_CELLS / army.GRID
    for _, item in ipairs(enemies or {}) do
        local entry = item.entry
        if entry ~= nil and entry.handle ~= nil then
            local dx = (item.xs or entry.x) - cx
            local dz = (item.zs or entry.z) - cz
            local distance = math.sqrt(dx * dx + dz * dz)
            if distance <= limit and (best_distance == nil or distance < best_distance) then
                best, best_distance = entry.handle, distance
            end
        end
    end
    return best
end

-- The seat's own start, in shares.
local function starts_of()
    local own = deps.own_start and deps.own_start() or nil
    if own == nil then
        return nil
    end
    return {own = {x = number_of(own.x) / world_width, z = number_of(own.z) / world_height}}
end

-- Every 60 ticks the squads and the seat's context are read once; the
-- network then runs for at most PER_TURN squads a turn, largest first, so
-- one turn never carries every squad's run (about 9 million operations
-- each). A plan not finished when the next 60 ticks come is replaced.

local function plan_of(me, tick)
    local units = own_units(me, tick)
    local soldiers = {}
    local army_metal = 0
    local army_plane = blank_plane()
    for _, unit in ipairs(units) do
        if unit.numbers.army and unit.build >= 0.999 then
            soldiers[#soldiers + 1] = unit
            army_metal = army_metal + unit.numbers.metal_raw
            add_to(army_plane, unit.xs, unit.zs)
        end
    end
    if #soldiers == 0 then
        return nil
    end
    local enemies = remembered(tick)
    local contacts = contact_list()
    local enemy_army_metal, enemy_army, enemy_static = 0, 0, 0
    for _, enemy in ipairs(enemies) do
        local n = enemy.numbers
        if n.dps_raw > 0 and n.mobile then
            enemy_army_metal = enemy_army_metal + n.metal_raw
            enemy_army = enemy_army + 1
        end
        if not n.mobile then
            enemy_static = enemy_static + 1
        end
    end
    local map_values = deps.map_values()
    local squads = cluster(soldiers)
    local home_x, home_z = home_of(units)
    local context = {
        tick = tick,
        enemies = enemies,
        shared = seat_planes(units, enemies, contacts, starts_of()),
        army_plane = army_plane,
        army_metal = army_metal,
        squad_count = #squads,
        home_x = home_x,
        home_z = home_z,
        economy = deps.economy(me, tick),
        economy_read = deps.economy_read(me),
        seat_part = {
            math.log(1 + army_metal), math.log(1 + #soldiers), math.log(1 + enemy_army_metal),
            math.log(1 + enemy_army), math.log(1 + enemy_static), math.log(1 + #contacts),
            map_values[MAP_AREA] or 0, map_values[WATER_SHARE] or 0, map_values[METAL_TOTAL] or 0,
        },
    }
    army.stats.plans = army.stats.plans + 1
    army.stats.squads = army.stats.squads + #squads
    return {squads = squads, context = context, next = 1, last = math.min(#squads, army.MAX_SQUADS)}
end

-- One run as a record line (kind 5): the three inputs as the network read
-- them, and `choice`: the mode (army.MODES, from 1), the cell (from 0), the
-- target slot (from 1, 0 for none), the remembered enemies offered and the
-- squad's rank. The line's decision is the cell.
local function record_run(inputs, mode, cell, slot, candidates, rank)
    local mode_index = 0
    for index, name in ipairs(army.MODES) do
        if name == mode then
            mode_index = index
        end
    end
    brain.record({
        features = {
            kind = brain.tensor({5}),
            planes = inputs.planes,
            squad = inputs.squad,
            enemies = inputs.enemies,
            choice = brain.tensor({mode_index, cell, slot or 0, candidates, rank}),
        },
        decision = cell,
    })
    army.recorded = army.recorded + 1
end

-- Returns how many squads were given orders this turn.
function army.turn(me, tick)
    if deps == nil or deps.network == nil then
        return 0
    end
    if stagger.of(tick) % army.STEP == army.PHASE then
        plan = plan_of(me, tick)
        return 0
    end
    if plan == nil then
        return 0
    end
    -- A squad whose routes ran out last turn is ordered first, from the
    -- network's answer it already has; it takes this turn's run.
    local pending = plan.pending
    if pending ~= nil then
        local members = reachable_members(pending.squad.members, pending.cell, tick)
        if members == nil then
            return 0
        end
        plan.pending = nil
        local ordered = 0
        if #members > 0 then
            order_squad(members, pending.mode, pending.cell, pending.target)
            ordered = 1
        else
            army.unreachable_squads = army.unreachable_squads + 1
        end
        if plan.next > plan.last then
            plan = nil
        end
        return ordered
    end
    local ordered = 0
    local stop = math.min(plan.last, plan.next + army.PER_TURN - 1)
    for rank = plan.next, stop do
        local squad = plan.squads[rank]
        local inputs, chosen = squad_inputs(squad, rank, plan.context)
        local output = deps.network:run(inputs).army
        local mode, cell, slot = army.read(output, #chosen)
        army.stats.runs = army.stats.runs + 1
        if deps.record and army.stats.runs % army.RECORD_EVERY == 1 then
            record_run(inputs, mode, cell, slot, #chosen, rank)
        end
        army.stats[mode] = army.stats[mode] + 1
        if mode ~= "hold" then
            local target = nil
            if mode == "attack" then
                target = nearest_to_cell(plan.context.enemies, cell)
                if target == nil then
                    mode = "move"
                end
            end
            -- Never a cell a member's movement class cannot reach: those
            -- members get no order (Classic's tasks keep them).
            local members = reachable_members(squad.members, cell, tick)
            if members == nil then
                -- This turn's routes are spent: the squad is ordered on a
                -- later turn, and the squads after it wait for it.
                army.stats.deferred = (army.stats.deferred or 0) + 1
                plan.pending = {squad = squad, mode = mode, cell = cell, target = target}
                plan.next = rank + 1
                return ordered
            elseif #members > 0 then
                order_squad(members, mode, cell, target)
                ordered = ordered + 1
            else
                army.unreachable_squads = army.unreachable_squads + 1
            end
        end
    end
    plan.next = stop + 1
    if plan.next > plan.last then
        plan = nil
    end
    return ordered
end

return army
