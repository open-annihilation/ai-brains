-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The strategy network's inputs and the plan its output names. Not yet wired
-- into the learned brain: a later ticket loads it beside the brain's own
-- modules (`facts`, `rows`, `econ`, `sight`), runs it every 300 ticks and
-- hands the plan to production and the army.
--
-- Inputs (README.md, "Inputs"; `lbstrategy/inputs.py` makes the same
-- numbers offline, in the same order):
--   plan_vector  139 numbers: the state line's economy estimate and the
--                economy as read, the map's 24 columns, the seat's units by
--                role, what it is building, what changed since the last
--                state, the enemies it remembers by role, its radar
--                contacts, three distances, which side of the map the
--                armies stand on (now and at the last state), and the seats;
--   plan_grid    14 x 16 x 16: the seat's army, moving army, buildings and
--                builders, the enemy's recent and older army and its
--                buildings, contacts, each cell's side, the seat's army and
--                the enemy's recent army at the last state, and the
--                terrain's water, height and metal.
-- A unit enters only through its type's numbers (`facts.info`): no type
-- index, name, mod or version is an input.
--
-- Output `plan`, 70 numbers: the economy/army/tech split's logits, the
-- attack/defend/expand posture's logits, then a logit for each cell of an
-- 8 x 8 grid over the map (row-major, rows north to south). strategy.plan
-- turns them into the plan.

local strategy = {}

strategy.STEP = 300
strategy.GRID = 16
strategy.TARGET = 8
strategy.CATEGORIES = {"economy", "army", "tech"}
strategy.POSTURES = {"attack", "defend", "expand"}
strategy.ROLES = {"army_ground", "army_air", "defence", "builder_mobile", "plant", "economy", "other"}
-- 139 numbers from the state, then the seat's 19 route columns (rows.route_values).
strategy.VECTOR_SIZE = 158
strategy.BASE_VECTOR_SIZE = 139
-- Set when the network takes the state's numbers only (strategy.run).
strategy.base_only = false
strategy.GRID_CHANNELS = 14
strategy.OUTPUTS = 70
strategy.FINISHED = 0.999
strategy.TECH_MIN_BUILDS = 3
-- The most a grid plane's cell holds (log of 1 + 3.3 million metal): the
-- integer network's grid input holds up to 16.
strategy.PLANE_CAP = 15.0
strategy.RECENT_MINUTES = 1.0

local ROLE = {}
for at, name in ipairs(strategy.ROLES) do
    ROLE[name] = at
end
local ECONOMY, ARMY, TECH = 1, 2, 3
local NONE = 0
-- `economy` columns whose change since the last state is an input:
-- e_spent, m_spent and builds_started.
local SPENT = {8, 9, 13}

local function slog(value)
    if value > 0 then
        return math.log(1 + value)
    elseif value < 0 then
        return -math.log(1 - value)
    end
    return 0
end

local function unslog(value)
    if value > 0 then
        return math.exp(value) - 1
    elseif value < 0 then
        return 1 - math.exp(-value)
    end
    return 0
end

local function round(value)
    if value >= 0 then
        return math.floor(value + 0.5)
    end
    return -math.floor(-value + 0.5)
end

local function value_of(value)
    if type(value) == "number" then
        return value
    end
    if value ~= nil and type(value.tonumber) == "function" then
        return value:tonumber()
    end
    return tonumber(value) or 0
end

-- A type's spending category, role and numbers, from `facts.info`'s raw
-- values and damage (the rules of `lbstrategy/units.py`).
function strategy.sort_type(info)
    local values = info.values
    local dps = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local numbers = info.slots and info.slots[slot]
        if numbers ~= nil then
            local damage = round(numbers[4] or 0)
            if damage > 0 then
                local burst = math.max(1, round(numbers[6] or 0))
                local reload = math.max(1, round(numbers[2] or 0))
                dps = dps + damage * burst * 30 / reload
            end
        end
    end
    local commander = (values.commander or 0) ~= 0
    local mobile = round(values.bmcode or 0) ~= 0
    local makes = math.fmod(round(values.makes_metal or 0), 256)
    if makes < 0 then
        makes = makes + 256
    end
    local output = (values.energy_make or 0) > 0 or (values.energy_use or 0) < 0
        or (values.wind_generator or 0) > 0 or (values.tidal_generator or 0) > 0
        or (values.metal_make or 0) > 0 or (values.extracts_metal or 0) > 0 or makes > 0
        or (values.energy_storage or 0) > 0 or (values.metal_storage or 0) > 0
    local category
    if commander then
        category = NONE
    elseif (values.builder or 0) ~= 0 and (values.worker_time or 0) > 0.5
        and (mobile or (dps <= 0 and ((values.metal_storage or 0) > 0 or not output))) then
        -- A constructor, or a standing builder that does not shoot and
        -- stores metal or makes nothing (a plant, a gantry, a construction
        -- turret). A unit that builds only its own upgrade (a fusion
        -- reactor, an upgradeable tower) is not tech. No build-list length
        -- is read: it differs between brain versions (lbstrategy/units.py).
        category = TECH
    elseif dps > 0 then
        category = ARMY
    elseif output then
        category = ECONOMY
    else
        category = ARMY
    end
    local role
    if commander or (category == TECH and mobile) then
        role = ROLE.builder_mobile
    elseif category == TECH then
        role = ROLE.plant
    elseif category == ECONOMY then
        role = ROLE.economy
    elseif dps > 0 then
        if not mobile then
            role = ROLE.defence
        elseif (values.canfly or 0) ~= 0 then
            role = ROLE.army_air
        else
            role = ROLE.army_ground
        end
    else
        role = ROLE.other
    end
    return {
        category = category,
        role = role,
        cost_m = math.max(0, round(values.build_cost_metal or 0)),
        cost_e = math.max(0, round(values.build_cost_energy or 0)),
        dps = dps,
        mobile = mobile,
        army = role == ROLE.army_ground or role == ROLE.army_air,
    }
end

local state = nil

-- Water share, height / 255 and signed-log metal of a {3+, 64, 64} grid
-- (a sequence of numbers, layer-major), each averaged to 16 x 16.
local function terrain_channels(values, size)
    local grid = strategy.GRID
    local out = {}
    for at = 1, 3 * grid * grid do
        out[at] = 0
    end
    if values == nil or size == nil or size < grid then
        return out
    end
    local block = math.floor(size / grid)
    for channel = 1, 3 do
        local base = (channel - 1) * size * size
        for row = 0, grid - 1 do
            for column = 0, grid - 1 do
                local sum = 0
                for dz = 0, block - 1 do
                    for dx = 0, block - 1 do
                        sum = sum + values[base + (row * block + dz) * size + column * block + dx + 1]
                    end
                end
                local mean = sum / (block * block)
                if channel == 2 then
                    mean = mean / 255
                elseif channel == 3 then
                    mean = slog(mean)
                end
                out[(channel - 1) * grid * grid + row * grid + column + 1] = mean
            end
        end
    end
    return out
end

-- Once a match: `context` holds `types` (type index -> facts.info entry),
-- `map` (the 24 scaled map columns, rows.map_values()), `terrain` (a
-- {3+, 64, 64} grid of water, height and metal as numbers, or nil),
-- `terrain_size` (64), `players`, `allies` and `route_values` (a function
-- giving the seat's 19 route columns, rows.route_values; zeros without it).
function strategy.begin(context)
    local sorted = {}
    for index, info in pairs(context.types or {}) do
        sorted[index] = strategy.sort_type(info)
    end
    state = {
        sorted = sorted,
        map = context.map or {},
        terrain = terrain_channels(context.terrain, context.terrain_size),
        players = context.players or 0,
        allies = context.allies or 0,
        route_values = context.route_values,
        prior = nil,
        before_sides = {0, 0},
        before_planes = nil,
    }
end

local function cell_of(x, z)
    local grid = strategy.GRID
    local column = math.floor(x * grid)
    local row = math.floor(z * grid)
    if column < 0 then column = 0 elseif column > grid - 1 then column = grid - 1 end
    if row < 0 then row = 0 elseif row > grid - 1 then row = grid - 1 end
    return row * grid + column
end

local function add(plane, x, z, weight)
    local at = cell_of(x, z) + 1
    plane[at] = (plane[at] or 0) + weight
end

-- Each grid cell's side (0-based cells): 1 nearer the seat's building
-- cells (or as near), 0 nearer the enemy's; nil when either has none.
local function side_map(own_cells, enemy_cells)
    local own, enemy = {}, {}
    for cell in pairs(own_cells) do
        own[#own + 1] = cell
    end
    for cell in pairs(enemy_cells) do
        enemy[#enemy + 1] = cell
    end
    if #own == 0 or #enemy == 0 then
        return nil
    end
    local grid = strategy.GRID
    local function nearest(cell, list)
        local row, column = math.floor(cell / grid), cell % grid
        local best = nil
        for _, other in ipairs(list) do
            local dr = row - math.floor(other / grid)
            local dc = column - other % grid
            local d = dr * dr + dc * dc
            if best == nil or d < best then
                best = d
            end
        end
        return best
    end
    local sides = {}
    for cell = 0, grid * grid - 1 do
        sides[cell] = nearest(cell, own) <= nearest(cell, enemy) and 1 or 0
    end
    return sides
end

local function centroid(list)
    local total, sx, sz = 0, 0, 0
    for _, item in ipairs(list) do
        total = total + item.w
        sx = sx + item.x * item.w
        sz = sz + item.z * item.w
    end
    if total <= 0 then
        return nil
    end
    return {x = sx / total, z = sz / total}
end

local function distance(a, b)
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

-- The two inputs of one state. `sample` holds `economy` (15 scaled
-- numbers), `economy_read` (10), `own` (rows {x, z, health, build, type,
-- idle, moving}), `enemies` (rows {x, z, health, build, type, age}) and
-- `contacts` (rows {x, z, air}), as the recorder's state line holds them.
-- Returns the vector and the grid as sequences of numbers.
function strategy.inputs(sample)
    local s = state
    local roles = #strategy.ROLES
    local grid_size = strategy.GRID * strategy.GRID
    local vector = {}
    local function put(value)
        vector[#vector + 1] = value
    end
    local economy = sample.economy
    for at = 1, 15 do
        put(economy[at] or 0)
    end
    for at = 1, 10 do
        put(sample.economy_read and sample.economy_read[at] or 0)
    end
    for at = 1, 24 do
        put(s.map[at] or 0)
    end

    local count, metal, damage, idle, moving = {}, {}, {}, {}, {}
    for at = 1, roles do
        count[at], metal[at], damage[at], idle[at], moving[at] = 0, 0, 0, 0, 0
    end
    local building_m, building_e, finished_m, finished_e = {0, 0, 0}, {0, 0, 0}, {0, 0, 0}, {0, 0, 0}
    local planes = {}
    for channel = 1, strategy.GRID_CHANNELS do
        planes[channel] = {}
    end
    local army_points, base_points = {}, {}
    local army_units, own_cells = {}, {}
    for _, row in ipairs(sample.own or {}) do
        local sorted = s.sorted[round(row[5])]
        if row[5] > 0 and sorted ~= nil then
            local role = sorted.role
            local done = row[4] >= strategy.FINISHED
            count[role] = count[role] + 1
            if done then
                metal[role] = metal[role] + sorted.cost_m
                damage[role] = damage[role] + sorted.dps
            end
            if row[6] > 0 then
                idle[role] = idle[role] + 1
            end
            if row[7] > 0 then
                moving[role] = moving[role] + 1
            end
            local category = sorted.category
            if category ~= NONE then
                if done then
                    finished_m[category] = finished_m[category] + sorted.cost_m
                    finished_e[category] = finished_e[category] + sorted.cost_e
                else
                    building_m[category] = building_m[category] + sorted.cost_m
                    building_e[category] = building_e[category] + sorted.cost_e
                end
            end
            if sorted.army then
                army_points[#army_points + 1] = {x = row[1], z = row[2], w = math.max(sorted.cost_m, 1)}
                army_units[#army_units + 1] = {cell = cell_of(row[1], row[2]), cost = sorted.cost_m}
                add(planes[1], row[1], row[2], sorted.cost_m)
                if row[7] > 0 then
                    add(planes[2], row[1], row[2], sorted.cost_m)
                end
            end
            if not sorted.mobile then
                base_points[#base_points + 1] = {x = row[1], z = row[2], w = math.max(sorted.cost_m, 1)}
                own_cells[cell_of(row[1], row[2])] = true
                add(planes[3], row[1], row[2], sorted.cost_m)
            end
            if role == ROLE.builder_mobile then
                add(planes[4], row[1], row[2], 1)
            end
        end
    end
    for at = 1, roles do
        put(slog(count[at]))
        put(slog(metal[at]))
        put(slog(damage[at]))
    end
    for at = 1, roles do
        put(slog(idle[at]))
    end
    for at = 1, roles do
        put(slog(moving[at]))
    end
    for at = 1, 3 do
        put(slog(building_m[at]))
    end
    for at = 1, 3 do
        put(slog(building_e[at]))
    end
    local prior = s.prior or {metal = {0, 0, 0}, energy = {0, 0, 0}, spent = {0, 0, 0}}
    for at = 1, 3 do
        put(slog(finished_m[at] - prior.metal[at]))
    end
    for at = 1, 3 do
        put(slog(finished_e[at] - prior.energy[at]))
    end
    local spent = {}
    for at, column in ipairs(SPENT) do
        spent[at] = unslog(economy[column] or 0)
        put(slog(spent[at] - prior.spent[at]))
    end
    s.prior = {metal = finished_m, energy = finished_e, spent = spent}

    local ecount, emetal, edamage = {}, {}, {}
    for at = 1, roles do
        ecount[at], emetal[at], edamage[at] = 0, 0, 0
    end
    local recent_count, recent_metal = 0, 0
    local recent_points, enemy_base = {}, {}
    local recent_units, enemy_cells = {}, {}
    for _, row in ipairs(sample.enemies or {}) do
        local sorted = s.sorted[round(row[5])]
        if row[5] > 0 and sorted ~= nil then
            local role = sorted.role
            ecount[role] = ecount[role] + 1
            emetal[role] = emetal[role] + sorted.cost_m
            if row[4] >= strategy.FINISHED then
                edamage[role] = edamage[role] + sorted.dps
            end
            if sorted.army then
                if row[6] <= strategy.RECENT_MINUTES then
                    recent_count = recent_count + 1
                    recent_metal = recent_metal + sorted.cost_m
                    recent_points[#recent_points + 1] = {x = row[1], z = row[2], w = math.max(sorted.cost_m, 1)}
                    recent_units[#recent_units + 1] = {cell = cell_of(row[1], row[2]), cost = sorted.cost_m}
                    add(planes[5], row[1], row[2], sorted.cost_m)
                else
                    add(planes[6], row[1], row[2], sorted.cost_m)
                end
            end
            if not sorted.mobile then
                enemy_base[#enemy_base + 1] = {x = row[1], z = row[2]}
                enemy_cells[cell_of(row[1], row[2])] = true
                add(planes[7], row[1], row[2], sorted.cost_m)
            end
        end
    end
    for at = 1, roles do
        put(slog(ecount[at]))
        put(slog(emetal[at]))
        put(slog(edamage[at]))
    end
    put(slog(recent_count))
    put(slog(recent_metal))

    local contacts, air = 0, 0
    for _, row in ipairs(sample.contacts or {}) do
        contacts = contacts + 1
        if row[3] > 0 then
            air = air + 1
        end
        add(planes[8], row[1], row[2], 1)
    end
    put(slog(contacts))
    put(slog(air))

    local army_at = centroid(army_points)
    local base_at = centroid(base_points)
    local enemy_army_at = centroid(recent_points)
    local function nearest(origin, places)
        if origin == nil or #places == 0 then
            return nil
        end
        local best = nil
        for _, place in ipairs(places) do
            local apart = distance(origin, place)
            if best == nil or apart < best then
                best = apart
            end
        end
        return best
    end
    local measured = {
        nearest(army_at, base_at and {base_at} or {}),
        nearest(army_at, enemy_base),
        nearest(enemy_army_at, base_at and {base_at} or {}),
    }
    for at = 1, 3 do
        put(measured[at] or 0)
    end
    for at = 1, 3 do
        put(measured[at] ~= nil and 1 or 0)
    end
    local sides = side_map(own_cells, enemy_cells)
    local shares = {0, 0}
    if sides ~= nil then
        local army_metal, away, enemy_metal, inside = 0, 0, 0, 0
        for _, item in ipairs(army_units) do
            army_metal = army_metal + item.cost
            if sides[item.cell] == 0 then
                away = away + item.cost
            end
        end
        for _, item in ipairs(recent_units) do
            enemy_metal = enemy_metal + item.cost
            if sides[item.cell] == 1 then
                inside = inside + item.cost
            end
        end
        shares = {army_metal > 0 and away / army_metal or 0, enemy_metal > 0 and inside / enemy_metal or 0}
        put(slog(away))
        put(shares[1])
        put(slog(inside))
        put(shares[2])
        put(1)
    else
        for _ = 1, 5 do
            put(0)
        end
    end
    put(s.before_sides[1])
    put(s.before_sides[2])
    s.before_sides = shares
    put(slog(s.players))
    put(slog(s.allies))
    -- D15's route columns (decision 40), as the production rows read them.
    local route_values = s.route_values and s.route_values() or {}
    for at = 1, 19 do
        put(route_values[at] or 0)
    end
    assert(#vector == strategy.VECTOR_SIZE, "strategy: the vector has " .. #vector .. " numbers")

    local grid = {}
    local logged = {}
    for channel = 1, 8 do
        local plane = planes[channel]
        logged[channel] = {}
        for at = 1, grid_size do
            local value = math.min(math.log(1 + math.max(plane[at] or 0, 0)), strategy.PLANE_CAP)
            logged[channel][at] = value
            grid[#grid + 1] = value
        end
    end
    for cell = 0, grid_size - 1 do
        grid[#grid + 1] = sides ~= nil and sides[cell] or 0.5
    end
    -- The seat's army and the enemy's recent army at the last state.
    for index = 1, 2 do
        local plane = s.before_planes and s.before_planes[index]
        for at = 1, grid_size do
            grid[#grid + 1] = plane and plane[at] or 0
        end
    end
    s.before_planes = {logged[1], logged[5]}
    for at = 1, 3 * grid_size do
        grid[#grid + 1] = s.terrain[at]
    end
    return vector, grid
end

local function softmax(values, first, last)
    local best = values[first]
    for at = first + 1, last do
        if values[at] > best then
            best = values[at]
        end
    end
    local out, total = {}, 0
    for at = first, last do
        local e = math.exp(values[at] - best)
        out[#out + 1] = e
        total = total + e
    end
    for at = 1, #out do
        out[at] = out[at] / total
    end
    return out
end

-- The plan an output names. `output` is the network's 70 numbers (Lua
-- numbers or fixed values); `width` and `height` the map's size in world
-- units (game.map.width * 16, game.map:height() * 16), or nil for shares.
--
--   split      {economy, army, tech}: the share of spending each should take
--   posture    "attack", "defend" or "expand", with `posture_p` the three chances
--   cell       the target cell, 0 to 63 (row * 8 + column)
--   target     {x, z}: the cell's centre, in world units (shares without a size)
--   cell_p     the target cell's chance
function strategy.plan(output, width, height)
    local values = {}
    for at = 1, strategy.OUTPUTS do
        values[at] = value_of(output[at])
    end
    local split = softmax(values, 1, 3)
    local posture_p = softmax(values, 4, 6)
    local cells = softmax(values, 7, strategy.OUTPUTS)
    local posture = 1
    for at = 2, 3 do
        if posture_p[at] > posture_p[posture] then
            posture = at
        end
    end
    local cell = 1
    for at = 2, #cells do
        if cells[at] > cells[cell] then
            cell = at
        end
    end
    local index = cell - 1
    local size = strategy.TARGET
    local column = index % size
    local row = (index - column) / size
    local share_x = (column + 0.5) / size
    local share_z = (row + 0.5) / size
    return {
        split = {economy = split[1], army = split[2], tech = split[3]},
        posture = strategy.POSTURES[posture],
        posture_p = {attack = posture_p[1], defend = posture_p[2], expand = posture_p[3]},
        cell = index,
        cell_p = cells[cell],
        target = {
            x = width and share_x * width or share_x,
            z = height and share_z * height or share_z,
        },
    }
end

-- Runs the network `strategy` (when the manifest names one) on a sample and
-- returns the plan, or nil without the network.
function strategy.run(sample, width, height)
    local ok, net = pcall(brain.network, "strategy")
    if not ok or net == nil then
        return nil
    end
    local vector, grid = strategy.inputs(sample)
    local grid_tensor = brain.tensor(grid, {strategy.GRID_CHANNELS, strategy.GRID, strategy.GRID})
    local out = nil
    if not strategy.base_only then
        local tried, answer = pcall(net.run, net, {
            plan_vector = brain.tensor(vector, {strategy.VECTOR_SIZE}),
            plan_grid = grid_tensor,
        })
        if tried then
            out = answer
        else
            -- A network trained before the route columns (version 0.4's)
            -- takes the state's 139 numbers only.
            strategy.base_only = true
        end
    end
    if out == nil then
        local base = {}
        for at = 1, strategy.BASE_VECTOR_SIZE do
            base[at] = vector[at]
        end
        out = net:run({
            plan_vector = brain.tensor(base, {strategy.BASE_VECTOR_SIZE}),
            plan_grid = grid_tensor,
        })
    end
    local plan = out.plan
    local values = {}
    for at = 1, strategy.OUTPUTS do
        values[at] = plan:get(at)
    end
    return strategy.plan(values, width, height)
end

local function rows_of(set, fields, limit)
    local rows = {}
    if set == nil then
        return rows
    end
    local values = set:totable()
    for row = 1, limit do
        local item = {}
        for field = 1, fields do
            item[field] = values[(field - 1) * limit + row]:tonumber()
        end
        rows[row] = item
    end
    return rows
end

-- The state line's `economy`, as recorder.lua's economy_values makes it.
strategy.ECONOMY = {
    "time", "e_bank", "m_bank", "e_store", "m_store", "e_income", "m_income",
    "e_spent", "m_spent", "e_short", "m_short", "units", "builds_started",
    "enemies_remembered", "contacts",
}
-- The state line's `economy_read`, as recorder.lua's economy_read_values makes it.
strategy.ECONOMY_READ = {
    {"e_bank", "energy"}, {"m_bank", "metal"}, {"e_store", "energy_storage"}, {"m_store", "metal_storage"},
    {"e_income", "energy_produced"}, {"m_income", "metal_produced"}, {"e_requested", "energy_requested"},
    {"m_requested", "metal_requested"}, {"e_spent", "energy_spent"}, {"m_spent", "metal_spent"},
}

-- The sample of this turn, read from the brain API exactly as the learned
-- brain's recorder writes its state line (recorder.lua, `recorder.state`):
-- the economy estimate (`econ`), the economy as read (`me`), the seat's
-- units, the enemies it remembers (`sight`) and its radar contacts. It needs
-- the brain's `econ`, `sight` and `facts` modules.
function strategy.read(me, tick)
    local econ = require("econ")
    local sight = require("sight")
    local facts = require("facts")
    local number_of = facts.number_of
    local radar = me.radar
    local contact_count = type(radar) == "table" and #radar or 0
    local money = econ.money(me)
    local raw = {
        time = (me.tick or 0) / 30,
        e_bank = money.e_bank,
        m_bank = money.m_bank,
        e_store = money.e_store,
        m_store = money.m_store,
        e_income = money.e_income,
        m_income = money.m_income,
        e_spent = money.e_spent,
        m_spent = money.m_spent,
        e_short = money.e_short,
        m_short = money.m_short,
        units = me:unit_count(),
        builds_started = econ.step,
        enemies_remembered = sight.count(),
        contacts = contact_count,
    }
    local economy = {}
    for at, name in ipairs(strategy.ECONOMY) do
        economy[at] = slog(raw[name])
    end
    local economy_read = {}
    for at, pair in ipairs(strategy.ECONOMY_READ) do
        economy_read[at] = slog(number_of(me[pair[2]]))
    end
    local own_count = math.max(1, math.min(me:unit_count(), 1024))
    local own_set, own_handles = brain.unit_set({
        who = "own",
        fields = {"x", "z", "health", "build", "type", "idle", "moving"},
        limit = own_count,
    })
    local own = rows_of(own_set, 7, own_count)
    if me.replay == true and own_handles ~= nil then
        -- As the recorder: a replay seat's starting units read as built.
        for row = 1, #own_handles do
            local handle = own_handles[row]
            if handle and econ.is_start_unit(handle) and own[row] then
                own[row][4] = 1
            end
        end
    end
    local contacts = {}
    if contact_count > 0 then
        local limit = math.min(contact_count, 256)
        contacts = rows_of(brain.unit_set({who = "contacts", fields = {"x", "z", "air"}, limit = limit}), 3, limit)
    end
    local enemy_rows = {}
    local list = sight.sorted()
    for row = 1, math.min(#list, 1024) do
        local entry = list[row]
        local age = (tick - entry.tick) / 1800
        if age < 0 then age = 0 elseif age > 30000 then age = 30000 end
        enemy_rows[#enemy_rows + 1] = {entry.x, entry.z, entry.health, entry.build, entry.type, age}
    end
    return {
        economy = economy,
        economy_read = economy_read,
        own = own,
        enemies = enemy_rows,
        contacts = contacts,
    }
end

return strategy
