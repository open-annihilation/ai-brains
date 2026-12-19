-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The seat's chance of winning every 300 ticks, from the state the
-- strategy reads (strategy.read): the value network (I07,
-- `train/nets/value`) with its inputs made as its trainer makes them
-- (`value/units.py`), or the calibrated logistic regression on the armed
-- and total metal seen and the game time, where the retrain found it
-- scores better (`netchoice.lua`, written by data/brainpack/pack.py).
-- A unit enters by its type's catalog numbers (rows.static_of), never its
-- index or name.
--
-- With `net_value` "commander" (R04) the baseline's sums count a commander
-- at COMMANDER_METAL, the same in every mod, not at its cost: the base
-- game's commander costs about thirty times one mod's, so its cost
-- alone reads as an army and holds the base game's chance above the
-- expansion line for the first 15 to 20 minutes (README.md, "The value
-- baseline's commander"). The network's unit sets are unchanged.

local required = require("required")
local rows = require("rows")

local value = {}

value.SET_LEN = 128
value.N_UNIT = 16
value.GRID_LAYERS = {"sight", "explored", "allies", "reclaim_metal", "reclaim_energy"}
value.GRID_SIZE = 16
-- The catalog's columns (rows.STATIC, 1-based): metal cost, energy and
-- metal made, health, velocity, builder, moves, flies, commander, and each
-- firing weapon's default damage.
local METAL, ENERGY_MAKE, METAL_MAKE, MAX_DAMAGE, MAX_VELOCITY = 2, 5, 7, 14, 15
local BUILDER, CANMOVE, CANFLY, COMMANDER = 28, 29, 30, 32
-- What a commander counts in the baseline's armed and total metal under
-- `net_value` "commander": about the mean commander cost in the games the
-- baseline was fit on (about 890 in one mod and 715 in another), whatever the
-- mod's commander costs. Otherwise (`commander_counted` false) its cost.
value.COMMANDER_METAL = 800
value.commander_counted = false
local DAMAGE = {42, 53, 64}
-- Health stays 0 on a replay seat until the first full unit record; a
-- finished unit before this tick is alive (the trainer's rule).
local HEALTH_FILLED_TICK = 1300

local choice = nil
-- Whether the network reads the units' places (the first network did;
-- the retrained one reads 0 there).
value.places = true

function value.setup(commander_fix)
    value.commander_counted = commander_fix == true
    -- Which of the network and its baseline the retrain found better is the
    -- package's `netchoice.lua`; a package without it raises (required.lua)
    -- rather than run the network that lost to the baseline.
    local ok, found = pcall(require, "netchoice")
    choice = ok and type(found) == "table" and found.value or nil
    if choice == nil then
        required.fail("table", "netchoice")
    end
    if choice ~= nil and choice.places ~= nil then
        value.places = choice.places
    end
end

local function unslog(number)
    if number > 0 then
        return math.exp(number) - 1
    elseif number < 0 then
        return 1 - math.exp(-number)
    end
    return 0
end

local function slog(number)
    if number > 0 then
        return math.log(1 + number)
    elseif number < 0 then
        return -math.log(1 - number)
    end
    return 0
end

-- One set as {N_UNIT, SET_LEN, 1} numbers, its armed metal and its total
-- live metal (value/units.py pack_set).
local function pack_set(list, tick, enemy)
    local kept = {}
    local army, total = 0, 0
    for index, row in ipairs(list) do
        local type_index = math.floor(row[5] + 0.5)
        if type_index > 0 then
            local static = rows.static_of(type_index)
            if static ~= nil then
                local damage = 0
                for _, column in ipairs(DAMAGE) do
                    damage = math.max(damage, static[column])
                end
                local health, build = row[3], row[4]
                local metal = unslog(static[METAL])
                local counted = metal
                if static[COMMANDER] > 0 and value.commander_counted then
                    counted = value.COMMANDER_METAL
                end
                if health > 0 or (build >= 1 and tick < HEALTH_FILLED_TICK) then
                    total = total + counted
                    if damage > 0 and build >= 1 then
                        army = army + counted
                    end
                end
                local extra
                if enemy then
                    extra = math.log(1 + math.max(row[6], 0))
                else
                    extra = row[7] or 0
                end
                local x, z = row[1], row[2]
                if not value.places then
                    x, z = 0, 0
                end
                kept[#kept + 1] = {
                    metal = metal,
                    order = index,
                    numbers = {
                        x, z, health, build, static[METAL], static[MAX_DAMAGE], static[MAX_VELOCITY],
                        static[ENERGY_MAKE], static[METAL_MAKE], static[CANMOVE], static[BUILDER],
                        static[CANFLY], static[COMMANDER], damage, extra, 1,
                    },
                }
            end
        end
    end
    table.sort(kept, function(a, b)
        if a.metal == b.metal then
            return a.order < b.order
        end
        return a.metal > b.metal
    end)
    local values = {}
    local fields, length = value.N_UNIT, value.SET_LEN
    for at = 1, fields * length do
        values[at] = 0
    end
    for row = 1, math.min(#kept, length) do
        local numbers = kept[row].numbers
        for column = 1, fields do
            values[(column - 1) * length + row] = numbers[column]
        end
    end
    return values, army, total
end

local function logistic(own_army, enemy_army, own_total, enemy_total, minutes)
    local w = choice.logistic
    local x = {
        math.log(1 + own_army) - math.log(1 + enemy_army),
        math.log(1 + own_total) - math.log(1 + enemy_total),
        math.log(1 + own_army),
        math.log(1 + enemy_army),
        math.log(1 + minutes),
    }
    local sum = w.intercept
    for at = 1, #x do
        sum = sum + (w.weights[at] or 0) * (x[at] - (w.mean[at] or 0)) / (w.scale[at] or 1)
    end
    return 1 / (1 + math.exp(-sum))
end

-- The chance of winning for one state, or nil without a network or a
-- baseline to give it.
function value.chance(sample, net)
    local tick = sample.tick or 0
    local own, own_army, own_total = pack_set(sample.own or {}, tick, false)
    local enemies, enemy_army, enemy_total = pack_set(sample.enemies or {}, tick, true)
    if choice ~= nil and choice.use == "logistic" and choice.logistic ~= nil then
        return logistic(own_army, enemy_army, own_total, enemy_total, tick / 1800)
    end
    if net == nil then
        return nil
    end
    local grid = brain.grid(value.GRID_LAYERS, value.GRID_SIZE)
    local grid_values = {}
    if grid ~= nil then
        local cells = grid:totable()
        for at = 1, #cells do
            grid_values[at] = slog(cells[at]:tonumber())
        end
    else
        for at = 1, #value.GRID_LAYERS * value.GRID_SIZE * value.GRID_SIZE do
            grid_values[at] = 0
        end
    end
    local out = net:run({
        economy_read = brain.tensor(sample.economy_read),
        own = brain.tensor(own, {value.N_UNIT, value.SET_LEN, 1}),
        enemies = brain.tensor(enemies, {value.N_UNIT, value.SET_LEN, 1}),
        grid = brain.tensor(grid_values, {#value.GRID_LAYERS, value.GRID_SIZE, value.GRID_SIZE}),
    })
    return out.chance:get(1):tonumber()
end

return value
