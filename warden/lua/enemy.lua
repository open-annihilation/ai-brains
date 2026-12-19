-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The enemy picture every 300 ticks: what the seat remembers of its
-- enemies, by role, and, with the enemy network (I10, `train/nets/enemy`),
-- how many units of each role that picture stands for. The network's
-- inputs are made exactly as its trainer makes them (`lbenemy/columns.py`,
-- `lbenemy/dataset.py`), from the state the strategy reads (strategy.read).
-- Where the army stands is the centroid of the remembered army, aircraft
-- and ships, or the map's centre when none is remembered: the network's own
-- place head does not beat it (I10's README).
--
-- Roles come from a type's numbers (`role_of`, the trainer's `role_of`),
-- never its name. No input is a type index or a name.
--
-- The picture also gives, for each army role, the units the network
-- projects beyond those remembered (`unseen`) and the remembered ones' mean
-- metal (`mean_metal`): the strike groups' launch ratios read them when the
-- package option `unseen_cap` is above 0 (front.lua), so enemies not yet
-- seen count.

local facts = require("facts")
local required = require("required")

local enemy = {}

enemy.ROLES = {"commander", "economy", "factory", "builder", "defence", "army", "air", "ship", "intel", "other"}
enemy.ARMY_ROLES = {army = true, air = true, ship = true}
-- A remembered unit's 20 numbers, then its type's 32-number key (key.lua;
-- zeros until the keys are ready, which the network was trained to meet).
enemy.SEEN_NUMBERS = 20
enemy.KEY = 32
enemy.SEEN_FEATURES = enemy.SEEN_NUMBERS + enemy.KEY
enemy.SEEN_LENGTH = 48
enemy.CONTACT_FEATURES = 4
enemy.CONTACT_LENGTH = 16
-- Time, what was seen, the mean age, a log count per role, whether a
-- mobile force was seen, and how many enemies the seat faces (over 8).
enemy.CONTEXT_FEATURES = 17
enemy.ENEMIES_CAP = 8
enemy.OUTPUTS = 13
-- A ship needs water under it: its least water depth is above this.
enemy.SHIP_DEPTH = 0
enemy.SENSOR_DISTANCE = 200
enemy.STORAGE = 100
enemy.MINUTES_CAP = 120
-- A role the network projects counts its seen types this many times more
-- at most, when the enemy's force is weighed for counters.
enemy.SCALE_LIMIT = 4

local ROLE = {}
for at, name in ipairs(enemy.ROLES) do
    ROLE[name] = at
end
-- A role's place in ROLES (and in a picture's counts).
enemy.ROLE_INDEX = ROLE

local roles = {}
local choice = nil

function enemy.setup(game)
    roles = {}
    local ok, found = pcall(require, "netchoice")
    choice = ok and type(found) == "table" and found.enemy or nil
    if choice == nil then
        required.fail("table", "netchoice")
    end
end

local function slog(value)
    if value > 0 then
        return math.log(1 + value)
    elseif value < 0 then
        return -math.log(1 - value)
    end
    return 0
end

local function weapon_reach(info)
    local reach, damage = 0, 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots[slot]
        if values ~= nil then
            reach = math.max(reach, values[1] or 0)
            damage = math.max(damage, values[4] or 0)
        end
    end
    return reach, damage
end

-- A firing weapon with a range and damage: its default, or the most it
-- does to some type (a floating flak's default damage is 0).
local function has_weapon(info)
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots[slot]
        if values ~= nil and (values[1] or 0) > 0 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
            return true
        end
    end
    return false
end

-- The trainer's makes_economy: makes_metal is the signed 8-bit value. A
-- plant whose energy use is below zero makes that much energy (a solar
-- collector), so it is economy too.
local function makes_economy(values)
    return (values.extracts_metal or 0) > 0 or (values.energy_make or 0) > 1 or (values.metal_make or 0) > 0
        or (values.makes_metal or 0) > 0 or (values.wind_generator or 0) > 0 or (values.tidal_generator or 0) > 0
        or (values.energy_use or 0) < 0
        or (values.energy_storage or 0) >= enemy.STORAGE or (values.metal_storage or 0) >= enemy.STORAGE
end

-- A type's role and its seen-unit numbers, from facts.info alone.
local function sorted_type(index)
    local found = roles[index]
    if found ~= nil then
        return found
    end
    local info = facts.info[index]
    if info == nil then
        return nil
    end
    local values = info.values
    -- Moves: the movement code, not the canmove flag, which most factories
    -- set (lbenemy/columns.py, moves). The seen numbers keep the flag.
    local mobile = math.floor((values.bmcode or 0) + 0.5) ~= 0
    local canmove = (values.canmove or 0) ~= 0
    local canfly = (values.canfly or 0) ~= 0
    local builder = (values.builder or 0) ~= 0 and (values.worker_time or 0) > 0
    local armed = has_weapon(info)
    local economy = makes_economy(values)
    local senses = (values.radar_distance or 0) >= enemy.SENSOR_DISTANCE
        or (values.sonar_distance or 0) >= enemy.SENSOR_DISTANCE
    local ship = mobile and not canfly and (values.min_water_depth or 0) > enemy.SHIP_DEPTH
    local role
    if (values.commander or 0) ~= 0 then
        role = "commander"
    elseif builder and not mobile and not armed and ((values.metal_storage or 0) > 0 or not economy) then
        -- A factory stores metal (some mods' also make a little energy);
        -- a fusion reactor that builds its upgrade stores none.
        role = "factory"
    elseif builder and mobile then
        role = "builder"
    elseif economy and not armed then
        role = "economy"
    elseif armed and not mobile then
        role = "defence"
    elseif canfly then
        role = "air"
    elseif senses and not armed then
        role = "intel"
    elseif ship then
        role = "ship"
    elseif armed and mobile then
        role = "army"
    else
        role = "other"
    end
    local reach, damage = weapon_reach(info)
    local static = require("rows").static_of(index)
    found = {
        role = role,
        role_index = ROLE[role],
        metal = math.max(0, info.cost_m),
        numbers = {
            static[2] / 8,
            static[15] / 4,
            (values.commander or 0) ~= 0 and 1 or 0,
            (values.builder or 0) ~= 0 and 1 or 0,
            canfly and 1 or 0,
            canmove and 1 or 0,
            (values.canhover or 0) ~= 0 and 1 or 0,
            canmove and 0 or 1,
            ship and 1 or 0,
            armed and 1 or 0,
            slog(reach) / 8,
            slog(damage) / 8,
            economy and 1 or 0,
            senses and 1 or 0,
        },
    }
    roles[index] = found
    return found
end

enemy.role_of = function(index)
    local sorted = sorted_type(index)
    return sorted and sorted.role or nil
end

local function centroid(points)
    if #points == 0 then
        return nil
    end
    local sx, sz = 0, 0
    for _, point in ipairs(points) do
        sx = sx + point[1]
        sz = sz + point[2]
    end
    return {sx / #points, sz / #points}
end

-- The baseline count of a role, when the package's choice names one for it
-- (the retrain's table, netchoice.lua): what was seen, seen scaled by time,
-- or the ridge fit of the context row.
local function baseline(role, seen, context, minutes)
    local rule = choice and choice.roles and choice.roles[role] or "network"
    if rule == "seen" then
        return seen
    elseif rule == "median" then
        return choice.median and choice.median[role] or nil
    elseif rule == "time" then
        local alpha = choice.alpha and choice.alpha[role] or 0
        return seen * (1 + alpha * math.min(minutes, choice.time_cap or enemy.MINUTES_CAP))
    elseif rule == "ridge" then
        local weights = choice.ridge and choice.ridge[role]
        if weights == nil then
            return nil
        end
        local sum = weights[1]
        for at = 1, #context do
            sum = sum + (weights[at + 1] or 0) * context[at]
        end
        return math.max(0, math.exp(sum) - 1)
    end
    return nil
end

-- The network's four inputs for one state (strategy.read's sample), as the
-- trainer makes them (`lbenemy/dataset.py` examples_of and _pack_seen,
-- `lbenemy/columns.py`): the remembered units freshest first by their
-- capped age (a stable sort, record order among equals), the first 16
-- contacts, the context row and the anchor; with the seen counts by role,
-- the remembered mobile types and the seen army's centroid. `keys` is
-- key.lua (read once ready), `enemies` how many enemies the seat faces.
function enemy.inputs(sample, keys, enemies)
    local tick = sample.tick or 0
    local minutes = tick / 1800
    local seen_rows = {}
    local counts = {}
    for at = 1, #enemy.ROLES do
        counts[at] = 0
    end
    local points, ages = {}, {}
    local by_type = {}
    for index, row in ipairs(sample.enemies or {}) do
        local type_index = math.floor(row[5] + 0.5)
        local sorted = type_index > 0 and sorted_type(type_index) or nil
        if sorted ~= nil then
            counts[sorted.role_index] = counts[sorted.role_index] + 1
            local age = row[6]
            local numbers = {1, row[1], row[2], row[3], row[4], math.min(age, 30) / 30}
            for _, value in ipairs(sorted.numbers) do
                numbers[#numbers + 1] = value
            end
            local key = keys ~= nil and keys.ready and keys.by_index[type_index] or nil
            for at = 1, enemy.KEY do
                numbers[#numbers + 1] = key ~= nil and (key[at] or 0) or 0
            end
            seen_rows[#seen_rows + 1] = {age = numbers[6], order = index, numbers = numbers}
            ages[#ages + 1] = age
            if enemy.ARMY_ROLES[sorted.role] then
                points[#points + 1] = {row[1], row[2]}
                if row[4] >= 0.999 then
                    local item = by_type[type_index]
                    if item == nil then
                        item = {type = type_index, role = sorted.role, count = 0, metal = sorted.metal}
                        by_type[type_index] = item
                    end
                    item.count = item.count + 1
                end
            end
        end
    end
    local seen_army = centroid(points)
    local mean_age = 0
    if #ages > 0 then
        local sum = 0
        for _, age in ipairs(ages) do
            sum = sum + age
        end
        mean_age = sum / #ages
    end
    local contacts = sample.contacts or {}
    local capped = math.min(math.max(minutes, 0), enemy.MINUTES_CAP)
    local total_seen = 0
    for at = 1, #counts do
        total_seen = total_seen + counts[at]
    end
    local context = {
        capped / 30,
        math.log(1 + capped) / 4,
        math.min(total_seen / 48, 4),
        math.min(#contacts / 16, 1),
        math.min(mean_age, 30) / 30,
    }
    for at = 1, #counts do
        context[#context + 1] = math.log(1 + counts[at]) / 3
    end
    context[#context + 1] = seen_army ~= nil and 1 or 0
    context[#context + 1] = math.min(math.max(enemies or 1, 0), enemy.ENEMIES_CAP) / enemy.ENEMIES_CAP
    table.sort(seen_rows, function(a, b)
        if a.age == b.age then
            return a.order < b.order
        end
        return a.age < b.age
    end)
    local seen_values = {}
    local features, length = enemy.SEEN_FEATURES, enemy.SEEN_LENGTH
    for at = 1, features * length do
        seen_values[at] = 0
    end
    for row = 1, math.min(#seen_rows, length) do
        local numbers = seen_rows[row].numbers
        for column = 1, features do
            seen_values[(column - 1) * length + row] = numbers[column]
        end
    end
    local contact_values = {}
    local cf, cl = enemy.CONTACT_FEATURES, enemy.CONTACT_LENGTH
    for at = 1, cf * cl do
        contact_values[at] = 0
    end
    for row = 1, math.min(#contacts, cl) do
        local contact = contacts[row]
        local numbers = {1, contact[1], contact[2], contact[3]}
        for column = 1, cf do
            contact_values[(column - 1) * cl + row] = numbers[column]
        end
    end
    return {
        seen = seen_values,
        contacts = contact_values,
        context = context,
        anchor = seen_army or {0.5, 0.5},
        counts = counts,
        minutes = minutes,
        by_type = by_type,
        seen_army = seen_army,
    }
end

-- The picture of one state: seen and projected counts by role, the
-- composition of the remembered mobile force, and where the enemy's army
-- stands, in world units. `net` is the enemy network or nil.
function enemy.picture(sample, keys, enemies, net)
    local made = enemy.inputs(sample, keys, enemies)
    local counts = made.counts
    local picture = {seen = counts, projected = false}
    local projected = {}
    for at = 1, #counts do
        projected[at] = counts[at]
    end
    if net ~= nil then
        local out = net:run({
            seen = brain.tensor(made.seen, {enemy.SEEN_FEATURES, enemy.SEEN_LENGTH, 1}),
            contacts = brain.tensor(made.contacts, {enemy.CONTACT_FEATURES, enemy.CONTACT_LENGTH, 1}),
            context = brain.tensor(made.context),
            anchor = brain.tensor(made.anchor),
        }).enemy
        for at = 1, #enemy.ROLES do
            local value = math.max(0, math.exp(out:get(at):tonumber()) - 1)
            local chosen = baseline(enemy.ROLES[at], counts[at], made.context, made.minutes)
            projected[at] = chosen or value
        end
        picture.mobile = out:get(enemy.OUTPUTS):tonumber()
        picture.projected = true
    end
    picture.counts = projected
    -- Each army role's remembered finished units, their metal, and the
    -- units the network projects beyond those remembered.
    local built, metal = {}, {}
    for _, item in pairs(made.by_type) do
        built[item.role] = (built[item.role] or 0) + item.count
        metal[item.role] = (metal[item.role] or 0) + item.count * math.max(1, item.metal)
    end
    picture.mean_metal, picture.unseen = {}, {}
    for role in pairs(enemy.ARMY_ROLES) do
        local at = ROLE[role]
        if (built[role] or 0) > 0 then
            picture.mean_metal[role] = metal[role] / built[role]
        end
        picture.unseen[role] = math.max(0, projected[at] - counts[at])
    end
    -- The composition counters weigh: each remembered mobile type by its
    -- metal, the role scaled up to what the network projects, by at most
    -- SCALE_LIMIT.
    local composition = {}
    for _, item in pairs(made.by_type) do
        local at = ROLE[item.role]
        local scale = 1
        if picture.projected and counts[at] > 0 then
            scale = math.max(1, math.min(enemy.SCALE_LIMIT, projected[at] / counts[at]))
        end
        composition[#composition + 1] = {type = item.type, role = item.role, weight = item.count * math.max(1, item.metal) * scale}
    end
    picture.composition = composition
    local map = game.map
    local width = map and map.world_width or 0
    local height = map and map.world_height or 0
    local at = made.seen_army or {0.5, 0.5}
    picture.at = {x = at[1] * width, z = at[2] * height}
    return picture
end

return enemy
