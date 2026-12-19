-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The ground as a player knows it (R17): where it is high, what a unit sees
-- from a place, and how far its weapons reach from there.
--
--   terrain.high_ground(point, radius, options)  the high cells near a point;
--   terrain.watchers(lane, viewer, options)      a job: the cells whose sight
--                                                covers most of an approach lane;
--   terrain.reach_cells(shooter, target, options) a job: the cells from which a
--                                                weapon hits the target from
--                                                farthest away.
--
-- The grid is the sight grid: cells of 32 world units, the cells
-- `me.sight` and `map:sight` number, `cz * width + cx`. Every answer comes
-- from numbers: the map's heights, a type's sight distance and its weapon's
-- range, speed and angle. No unit, mod or map name is an input; a weapon is
-- found from a type's record only to read its numbers.
--
-- The engine's terrain calls (`map:sight`, `map:sight_heights`, `map:reach`,
-- engine change fix/brain-terrain) give the game's own answers. An engine
-- without them leaves `map.sight_rule` nil, and the module answers from the
-- heights every engine gives (`map:height`, `map:heights`, `map:ground`) with
-- its own approximations, said at each one. `terrain.exact` says which are
-- in use. High ground needs no new call.
--
-- Work: high_ground is one call (radius 512: 45,000 to 122,000
-- instructions on three maps). watchers and reach_cells are jobs whose
-- `advance(n)` does n candidates: 16 watchers a turn cost about 31,000
-- with the engine's sight and 138,000 without, 64 reach cells about
-- 20,000. The measurements are in data/skills/terrain/README.md.

local terrain = {}

-- World units of a sight cell.
local CELL = 32
-- The game's gravity, 16.16 world units a tick squared, when the map sets
-- none, and the scale a map's Gravity is read at (65536 / 900).
local DEFAULT_GRAVITY = 0x1fdb
local GRAVITY_SCALE = 65536 / 900
-- The fallback's eye over the ground, world units.
local FALLBACK_EYE = 16

local state = {
    map = nil,
    width = 0,
    height = 0,
    sea = 0,
    gravity = DEFAULT_GRAVITY,
    rule = "true",
    grounds = {},
    slopes = {},
    lows = {},
    highs = {},
    reaches = {},
}

terrain.exact = {sight = false, heights = false, reach = false}

-- A whole number of world units from an integer, a float, or a fixed value.
local function whole(value)
    if value == nil then
        return 0
    end
    if type(value) ~= "number" then
        value = value:tonumber()
    end
    if math.type(value) == "integer" then
        return value
    end
    return math.tointeger(math.floor(value)) or 0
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

-- Starts the module on this match's map. Cheap: nothing is walked yet.
function terrain.begin(game)
    local map = game and game.map or nil
    state.map = map
    state.grounds, state.slopes, state.lows, state.highs, state.reaches = {}, {}, {}, {}, {}
    if map == nil then
        state.width, state.height = 0, 0
        return
    end
    state.width = (map.world_width or 0) // CELL
    state.height = (map.world_height or 0) // CELL
    state.sea = map.sea_level or 0
    local raw = map.gravity or 0
    if raw ~= 0 then
        state.gravity = math.tointeger(math.modf(raw * GRAVITY_SCALE)) or DEFAULT_GRAVITY
    else
        state.gravity = DEFAULT_GRAVITY
    end
    local rule = map.sight_rule
    terrain.exact.sight = rule ~= nil and map.sight ~= nil
    terrain.exact.heights = rule ~= nil and map.sight_heights ~= nil
    terrain.exact.reach = rule ~= nil and map.reach ~= nil
    -- Without the engine's word the module assumes true sight, the rule
    -- most recorded games were played under and the one terrain matters to.
    state.rule = rule or "true"
end

function terrain.rule()
    return state.rule
end

function terrain.size()
    return state.width, state.height
end

function terrain.cell_of(x, z)
    return whole(x) // CELL, whole(z) // CELL
end

function terrain.centre(cx, cz)
    return cx * CELL + CELL // 2, cz * CELL + CELL // 2
end

function terrain.number(cx, cz)
    return cz * state.width + cx
end

local function inside(cx, cz)
    return cx >= 0 and cz >= 0 and cx < state.width and cz < state.height
end

-- The ground under a cell's centre, as a unit standing there stands.
function terrain.ground(cx, cz)
    local at = cz * state.width + cx
    local known = state.grounds[at]
    if known ~= nil then
        return known
    end
    local x, z = terrain.centre(cx, cz)
    local height = state.map:ground(x, z)
    if height < 0 then
        height = 0
    end
    state.grounds[at] = height
    return height
end

-- A cell's four plots: their lowest low, highest high and steepest slope,
-- the slope the movement classes judge (high less low).
local function survey(cx, cz)
    local at = cz * state.width + cx
    local map = state.map
    local low, high, steepest = nil, nil, 0
    for pz = 2 * cz, 2 * cz + 1 do
        for px = 2 * cx, 2 * cx + 1 do
            local a, b = map:heights(px, pz)
            if a ~= nil then
                if low == nil or a < low then
                    low = a
                end
                if high == nil or b > high then
                    high = b
                end
                if b - a > steepest then
                    steepest = b - a
                end
            end
        end
    end
    state.slopes[at] = steepest
    if low == nil then
        low, high = 0, 0
    end
    state.lows[at], state.highs[at] = low, high
end

function terrain.slope(cx, cz)
    local at = cz * state.width + cx
    if state.slopes[at] == nil then
        survey(cx, cz)
    end
    return state.slopes[at]
end

-- The low and high a sight ray reads in a cell: the engine's own heights,
-- or, without them, the cell's plots raised to sea level.
function terrain.sight_heights(cx, cz)
    if terrain.exact.heights then
        local low, high = state.map:sight_heights(cx, cz)
        if low ~= nil then
            return low, high
        end
    end
    local at = cz * state.width + cx
    if state.lows[at] == nil then
        survey(cx, cz)
    end
    return math.max(state.lows[at], state.sea), math.max(state.highs[at], state.sea)
end

local function point_of(point)
    if point.x ~= nil then
        return whole(point.x), whole(point.z)
    end
    return whole(point[1]), whole(point[2])
end

-- Orders cells by a key and then by cell number, so ties fall one way.
local function by(key, descending)
    return function(a, b)
        if a[key] ~= b[key] then
            if descending then
                return a[key] > b[key]
            end
            return a[key] < b[key]
        end
        return a.cell < b.cell
    end
end

-- 1. High ground near a point.
--
-- Every cell within `radius` world units of the point, with its ground
-- height, its rise over the point's ground, its steepest plot slope and its
-- prominence (its height less the mean of the eight cells `ring` cells
-- away). Options: `count` (8) cells kept, `min_rise` (1), `max_slope`
-- (none; give a movement class's max_slope to keep cells a unit can stand
-- on), `order` "rise" (the default) or "prominence", `ring` (2).
function terrain.high_ground(point, radius, options)
    options = options or {}
    local count = options.count or 8
    local min_rise = options.min_rise or 1
    local max_slope = options.max_slope
    local ring = options.ring or 2
    local order = options.order or "rise"
    local px, pz = point_of(point)
    local ocx, ocz = terrain.cell_of(px, pz)
    if not inside(ocx, ocz) then
        return {}
    end
    local base = terrain.ground(ocx, ocz)
    local reach = whole(radius) // CELL
    local limit = whole(radius) * whole(radius)
    local found = {}
    for cz = math.max(0, ocz - reach), math.min(state.height - 1, ocz + reach) do
        for cx = math.max(0, ocx - reach), math.min(state.width - 1, ocx + reach) do
            local x, z = terrain.centre(cx, cz)
            local dx, dz = x - px, z - pz
            local distance2 = dx * dx + dz * dz
            if distance2 <= limit then
                local height = terrain.ground(cx, cz)
                local rise = height - base
                if rise >= min_rise and (max_slope == nil or terrain.slope(cx, cz) <= max_slope) then
                    found[#found + 1] = {
                        cell = cz * state.width + cx,
                        cx = cx,
                        cz = cz,
                        x = x,
                        z = z,
                        height = height,
                        rise = rise,
                        distance = math.sqrt(distance2),
                    }
                end
            end
        end
    end
    for _, entry in ipairs(found) do
        local sum, n = 0, 0
        for dz = -ring, ring, ring do
            for dx = -ring, ring, ring do
                local rx, rz = entry.cx + dx, entry.cz + dz
                if (dx ~= 0 or dz ~= 0) and inside(rx, rz) then
                    sum = sum + terrain.ground(rx, rz)
                    n = n + 1
                end
            end
        end
        entry.prominence = n > 0 and entry.height - sum / n or 0
        entry.slope = terrain.slope(entry.cx, entry.cz)
    end
    table.sort(found, by(order, true))
    local kept = {}
    for at = 1, math.min(count, #found) do
        kept[at] = found[at]
    end
    return kept
end

-- The cells a polyline crosses, in order from its first point, each once.
-- A lane is points such as `map:route(a, b, class, {points = true}).points`,
-- from where an enemy comes toward where it is going.
function terrain.lane_cells(points)
    local cells, seen = {}, {}
    local function add(cx, cz)
        if inside(cx, cz) then
            local at = cz * state.width + cx
            if not seen[at] then
                seen[at] = #cells + 1
                cells[#cells + 1] = at
            end
        end
    end
    for at = 1, #points do
        local x, z = point_of(points[at])
        local cx, cz = terrain.cell_of(x, z)
        if at == 1 then
            add(cx, cz)
        else
            local fx, fz = point_of(points[at - 1])
            local sx, sz = terrain.cell_of(fx, fz)
            local steps = math.max(math.abs(cx - sx), math.abs(cz - sz))
            for k = 1, steps do
                add(sx + (cx - sx) * k // steps, sz + (cz - sz) * k // steps)
            end
            add(cx, cz)
        end
    end
    return cells, seen
end

-- Whether a viewer's eye at one cell sees another, without the engine's
-- call: a straight line of cells, the target seen when its high clears
-- the steepest low before it, the test true sight makes along each ray.
-- Under circular sight it is the distance alone; under permanent, always.
local function fallback_sees(fcx, fcz, eye, tcx, tcz, reach_cells)
    local dx, dz = tcx - fcx, tcz - fcz
    if dx * dx + dz * dz > reach_cells * reach_cells then
        return false
    end
    if state.rule ~= "true" then
        return true
    end
    local steps = math.max(math.abs(dx), math.abs(dz))
    if steps == 0 then
        return true
    end
    -- The steepest low so far, as the fraction slope / step, from none.
    local seen_slope, seen_step = -1, 0
    for k = 1, steps do
        local cx, cz = fcx + dx * k // steps, fcz + dz * k // steps
        local low, high = terrain.sight_heights(cx, cz)
        local top = high - eye
        if top * seen_step <= k * seen_slope then
            if k == steps then
                return false
            end
        else
            if k == steps then
                return true
            end
            local bottom = low - eye
            if bottom * seen_step > k * seen_slope then
                seen_slope, seen_step = bottom, k
            end
        end
    end
    return true
end

-- A sliced job over a list of candidates: `advance(n)` does the next n and
-- returns true when every one is done. `result` is then the best `count`
-- entries, best first, under `better`; they are kept in order as they come,
-- so no slice sorts more than `count`.
local function job(candidates, count, each, better)
    local work = {candidates = candidates, at = 1, done = false, result = nil}
    local best = {}
    function work.advance(n)
        if work.done then
            return true
        end
        local last = math.min(#candidates, work.at + (n or 16) - 1)
        for at = work.at, last do
            local entry = each(candidates[at])
            if entry ~= nil and (#best < count or better(entry, best[#best])) then
                local place = #best + 1
                while place > 1 and better(entry, best[place - 1]) do
                    place = place - 1
                end
                table.insert(best, place, entry)
                if #best > count then
                    best[#best] = nil
                end
            end
        end
        work.at = last + 1
        if work.at > #candidates then
            work.result = best
            work.done = true
        end
        return work.done
    end
    return work
end

-- The cells within `radius` world units of a point, as candidates.
local function disc(point, radius)
    local px, pz = point_of(point)
    local ocx, ocz = terrain.cell_of(px, pz)
    local reach = whole(radius) // CELL
    local limit = whole(radius) * whole(radius)
    local cells = {}
    for cz = math.max(0, ocz - reach), math.min(state.height - 1, ocz + reach) do
        for cx = math.max(0, ocx - reach), math.min(state.width - 1, ocx + reach) do
            local x, z = terrain.centre(cx, cz)
            if (x - px) * (x - px) + (z - pz) * (z - pz) <= limit then
                cells[#cells + 1] = {cx, cz}
            end
        end
    end
    return cells
end

local function sight_of(viewer)
    local distance = whole(viewer.sightdistance)
    if distance < 0 then
        distance = 0
    end
    return distance
end

-- 2. The cells that see an approach lane.
--
-- `lane` is a list of points (see lane_cells); `viewer` is a unit type's
-- record, whose sight is asked. Candidates are the cells within
-- `options.radius` (512) of `options.around` (the lane's last point, the
-- end the enemy comes toward), or `options.candidates` ({cx, cz} pairs).
-- Each result is the cell, `seen` (lane cells in its sight), `share` of
-- the lane, `first` (the earliest lane cell it sees, 1 being the far end:
-- how soon the approach is spotted) and its height. Kept are the best
-- `options.count` (8), most seen first, then earliest, then highest.
-- `options.eye` is the viewer's eye over the ground for the fallback, 16
-- (one plot) unless given: the engine puts a unit's eye at its model's
-- height, which a record does not hold, and an eye on the ground sees no
-- farther than the next cell.
function terrain.watchers(lane, viewer, options)
    options = options or {}
    local cells, order = terrain.lane_cells(lane)
    local around = options.around or lane[#lane]
    local candidates = options.candidates or disc(around, options.radius or 512)
    local sight = sight_of(viewer)
    local reach_cells = sight // CELL
    local eye = options.eye or FALLBACK_EYE
    local count = options.count or 8
    local map = state.map
    local exact = terrain.exact.sight
    local each = function(candidate)
        local cx, cz = candidate[1], candidate[2]
        local x, z = terrain.centre(cx, cz)
        local seen, first = 0, nil
        if exact then
            local list = map:sight({x = x, z = z}, viewer)
            if list ~= nil then
                for _, n in ipairs(list) do
                    local at = order[n]
                    if at ~= nil then
                        seen = seen + 1
                        if first == nil or at < first then
                            first = at
                        end
                    end
                end
            end
        else
            local from_eye = terrain.ground(cx, cz) + eye
            for at, n in ipairs(cells) do
                local tcx, tcz = n % state.width, n // state.width
                if fallback_sees(cx, cz, from_eye, tcx, tcz, reach_cells) then
                    seen = seen + 1
                    if first == nil then
                        first = at
                    end
                end
            end
        end
        if seen == 0 then
            return nil
        end
        return {
            cell = cz * state.width + cx,
            cx = cx,
            cz = cz,
            x = x,
            z = z,
            seen = seen,
            share = seen / #cells,
            first = first,
            height = terrain.ground(cx, cz),
        }
    end
    local better = function(a, b)
        if a.seen ~= b.seen then
            return a.seen > b.seen
        end
        if a.first ~= b.first then
            return a.first < b.first
        end
        if a.height ~= b.height then
            return a.height > b.height
        end
        return a.cell < b.cell
    end
    return job(candidates, count, each, better)
end

local SLOTS = {"weapon1", "weapon2", "weapon3"}

local function weapon_of(shooter, slot)
    local name = shooter[SLOTS[slot or 1]]
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local weapon = weapons[name]
    if weapon == nil or weapon:index() == 0 then
        return nil
    end
    return weapon
end

-- The fallback's reach between two heights, from the weapon's numbers: its
-- range, and for a ballistic weapon the farthest its shell lands below a
-- quarter turn of elevation (the classical range on a slope). The model's
-- height and the minimum barrel angle are not read, so a gun standing in
-- the sea or a steep shot downhill can differ from the engine's answer.
local function fallback_reach(weapon, from_height, to_height)
    local range = weapon.range
    if type(range) ~= "number" then
        range = 32767
    end
    if from_height < state.sea and not weapon.waterweapon then
        return nil
    end
    if not weapon.ballistic then
        return range
    end
    local velocity = weapon.weaponvelocity
    local v = velocity ~= nil and number_of(velocity) or 0
    local g = state.gravity / 65536
    if v <= 0 or g <= 0 then
        return nil
    end
    local drop = from_height - to_height
    local v2 = v * v
    local farthest
    if drop >= 0 then
        -- Downhill or level the best angle is at most a quarter turn: the
        -- farthest point the envelope reaches.
        farthest = math.sqrt(v2 * v2 + 2 * g * drop * v2) / g
    else
        -- Uphill the shell must climb within a quarter turn: the far root
        -- of the 45-degree path through the rise.
        local rise = -drop
        local inner = 1 - 4 * g * rise / v2
        if inner < 0 then
            return nil
        end
        farthest = v2 / (2 * g) * (1 + math.sqrt(inner))
    end
    return math.min(range, math.tointeger(math.floor(farthest)) or range)
end

-- The farthest a type's weapon reaches from one height to another, in
-- whole world units, or nil. The engine's map:reach where it has one.
function terrain.reach(shooter, from_height, to_height, slot)
    slot = slot or 1
    local index = shooter:index()
    local by_type = state.reaches[index]
    if by_type == nil then
        by_type = {}
        state.reaches[index] = by_type
    end
    local key = (slot * 65536 + from_height + 32768) * 65536 + to_height + 32768
    local known = by_type[key]
    if known ~= nil then
        return known or nil
    end
    local answer
    if terrain.exact.reach then
        answer = state.map:reach(shooter, from_height, to_height, slot)
    else
        local weapon = weapon_of(shooter, slot)
        answer = weapon ~= nil and fallback_reach(weapon, from_height, to_height) or nil
    end
    by_type[key] = answer or false
    return answer
end

-- 3. The cells where a weapon reaches farthest.
--
-- `shooter` is a unit type's record and `target` a point (its `y` is used
-- when given, else the ground there). Candidates are the cells within
-- `options.radius` world units of the target (the weapon's range and 64
-- more), or `options.candidates`. Each result is the cell, its height, the
-- weapon's `reach` from there to the target's height, the `distance` to the
-- target and the `margin` (reach less distance). Kept are the cells that
-- hit the target (margin 0 or more, at most `options.count`, 8), farthest
-- first: the place to hit from while standing off. `job.farthest` is the
-- longest reach among the candidates. `options.max_slope` keeps cells a
-- unit can stand on. `options.slot` is the weapon (1).
function terrain.reach_cells(shooter, target, options)
    options = options or {}
    local slot = options.slot or 1
    local tx, tz = point_of(target)
    local tcx, tcz = terrain.cell_of(tx, tz)
    local target_height = target.y ~= nil and whole(target.y)
        or (inside(tcx, tcz) and terrain.ground(tcx, tcz) or 0)
    local weapon = weapon_of(shooter, slot)
    local range = weapon ~= nil and type(weapon.range) == "number" and weapon.range or 0
    local candidates = options.candidates or disc(target, options.radius or (range + 64))
    local count = options.count or 8
    local max_slope = options.max_slope
    local work
    local each = function(candidate)
        local cx, cz = candidate[1], candidate[2]
        if max_slope ~= nil and terrain.slope(cx, cz) > max_slope then
            return nil
        end
        local height = terrain.ground(cx, cz)
        local reach = terrain.reach(shooter, height, target_height, slot)
        if reach == nil then
            return nil
        end
        if work.farthest == nil or reach > work.farthest then
            work.farthest = reach
        end
        local x, z = terrain.centre(cx, cz)
        local distance = math.sqrt((x - tx) * (x - tx) + (z - tz) * (z - tz))
        local margin = reach - distance
        if margin < 0 then
            return nil
        end
        return {
            cell = cz * state.width + cx,
            cx = cx,
            cz = cz,
            x = x,
            z = z,
            height = height,
            reach = reach,
            distance = distance,
            margin = margin,
        }
    end
    work = job(candidates, count, each, by("distance", true))
    return work
end

-- For the module's tests.
terrain._fallback_sees = fallback_sees
terrain._fallback_reach = fallback_reach
terrain._state = state
terrain.CELL = CELL

return terrain
