-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- What an armed option is worth against the enemy's mobile force: for each
-- pair of an option and an enemy type the seat remembers, the exchange
-- (enemy value destroyed for each unit of own value lost) that the fight
-- lab's numbers table predicts (`data/fightlab/table.py`), corrected by the
-- matchup network (I06, `train/nets/matchup`) when it runs. An option's
-- counter score is the weighted mean of its log exchanges against the
-- enemy's types, the weights the enemy picture's (enemy.lua).
--
-- The network reads each unit's 93 P05 numbers (`facts.info`, in the
-- matchup trainer's `vectors.py` scale) and the table's prediction; it
-- runs a few pairs a turn, and a pair it has not run yet counts with the
-- table's value. No input is a name: a type is its index into `units`.

local facts = require("facts")

local matchup = {}

-- Network runs a turn, and the enemy types an option is weighed against.
matchup.PER_TURN = 24
matchup.ENEMY_TYPES = 12
-- A log exchange is held within this (an exchange of 1/20 to 20).
matchup.LIMIT = 3
matchup.stats = {pairs = 0, network = 0, table_only = 0}

local LOG32 = math.log(32)
local CODE_LIMIT = 0.999
local UNSET_RANGE = 32767
-- The matchup trainer's scale (vectors.py): flags as they are, depths over
-- 10000, slopes over 255, the rest a signed log over 16; velocity,
-- acceleration and brake rate are P05's 16.16 counts.
local FLAGS = {
    bmcode = true, builder = true, canmove = true, canfly = true, canhover = true,
    commander = true, candgun = true, downloadable = true,
}
local DEPTHS = {min_water_depth = true, max_water_depth = true}
local SLOPES = {max_slope = true, max_water_slope = true}
local RAW = {max_velocity = true, acceleration = true, brake_rate = true}
local LOG_DIVISOR = 16

local network = nil
local numbers = {}
local tables = {}
local corrected = {}
local queue = {}
local queued = {}
local enemies = nil

function matchup.setup(given)
    network = given
end

local function scale(name, value)
    if RAW[name] then
        value = value * 65536
    end
    if FLAGS[name] then
        return value
    end
    if DEPTHS[name] then
        return value / 10000
    end
    if SLOPES[name] then
        return value / 255
    end
    local sign = value < 0 and -1 or 1
    return sign * math.log(1 + math.abs(value)) / LOG_DIVISOR
end

-- A type's 93 numbers, in P05's order (facts.UNIT_KEYS, then each slot's
-- facts.WEAPON_KEYS), scaled for the network.
local function numbers_of(index)
    local found = numbers[index]
    if found ~= nil then
        return found
    end
    local info = facts.info[index]
    found = {}
    for _, key in ipairs(facts.UNIT_KEYS) do
        found[#found + 1] = scale(key, info.values[key] or 0)
    end
    for _, slot in ipairs(facts.WEAPON_SLOTS) do
        local values = info.slots[slot]
        for at, key in ipairs(facts.WEAPON_KEYS) do
            found[#found + 1] = scale(key, values and values[at] or 0)
        end
    end
    numbers[index] = found
    return found
end

local function field(weapon, name)
    local ok, value = pcall(function()
        return weapon[name]
    end)
    if not ok then
        return nil
    end
    return value
end

local function truthy(value)
    if value == true then
        return true
    end
    return type(value) == "number" and value ~= 0
end

local function weapon_of(record, slot)
    local name = record[slot]
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local weapon = weapons[name]
    if weapon == nil or weapon:index() == 0 then
        return nil
    end
    return weapon
end

local function whole(value)
    return math.modf(facts.number_of(value))
end

-- Sustained damage per second of type `a` against type `b`: each of its
-- three weapons that can hit `b`'s class, left out when it is manual fire,
-- stockpiled, a paralyzer, or has no range (the table's weapon_dps). The
-- second value is the longest range of those weapons that do damage to
-- `b` (the tactical layer's reach, tactics.lua).
local function dps_against(a, b)
    local record = units[a]
    local target = facts.info[b].values
    local flies = (target.canfly or 0) ~= 0
    local water = not flies and (target.canhover or 0) == 0 and (target.min_water_depth or 0) > 0
    local total = 0
    local reach = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local weapon = weapon_of(record, slot)
        if weapon ~= nil then
            local reaches = true
            if truthy(field(weapon, "toairweapon")) and not flies then
                reaches = false
            end
            if truthy(field(weapon, "waterweapon")) and not water then
                reaches = false
            end
            local excluded = truthy(field(weapon, "commandfire")) or truthy(field(weapon, "stockpile"))
                or truthy(field(weapon, "paralyzer"))
            local range = whole(field(weapon, "range") or 0)
            if reaches and not excluded and range > 0 and range < UNSET_RANGE then
                local damage = whole(weapon:damage(b))
                if damage > 0 then
                    local burst = whole(field(weapon, "burst") or 0)
                    local reload = whole(field(weapon, "reloadtime") or 0)
                    total = total + damage * (burst > 0 and burst or 1) * 30 / (reload > 0 and reload or 1)
                    reach = math.max(reach, range)
                end
            end
        end
    end
    return total, reach
end

-- The longest range of type `a`'s manual-fire weapons (a commander's
-- close-range weapon, which never fires by itself), or 0 when it has none.
local function manual_reach(a)
    local record = units[a]
    local reach = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local weapon = weapon_of(record, slot)
        if weapon ~= nil and truthy(field(weapon, "commandfire")) then
            local range = whole(field(weapon, "range") or 0)
            if range > 0 and range < UNSET_RANGE then
                reach = math.max(reach, range)
            end
        end
    end
    return reach
end

local function cost_of(info)
    return math.max(0, info.cost_m) + math.max(0, info.cost_e) / 60
end

-- The numbers table's exchange of `own` against `enemy`, equal metal on
-- both sides (the table's loss rates, its counts taken as metal shares).
local function table_exchange(own, enemy)
    local a = facts.info[own]
    local c = facts.info[enemy]
    local metal_a = math.max(1, a.cost_m)
    local metal_c = math.max(1, c.cost_m)
    local health_a = math.max(0, a.values.max_damage or 0)
    local health_c = math.max(0, c.values.max_damage or 0)
    local rate_a = health_c <= 0 and 0 or dps_against(own, enemy) / metal_a / health_c * cost_of(c)
    local rate_c = health_a <= 0 and 0 or dps_against(enemy, own) / metal_c / health_a * cost_of(a)
    if rate_c <= 0 then
        if rate_a <= 0 then
            return 0
        end
        return math.huge
    end
    return rate_a / rate_c
end

local function code_of(exchange)
    if exchange <= 0 then
        return -CODE_LIMIT
    end
    if exchange == math.huge then
        return CODE_LIMIT
    end
    local value = math.log(exchange) / LOG32
    local e = math.exp(2 * value)
    local code = (e - 1) / (e + 1)
    return math.max(-CODE_LIMIT, math.min(CODE_LIMIT, code))
end

local function log_of_code(code)
    code = math.max(-CODE_LIMIT, math.min(CODE_LIMIT, code))
    return 0.5 * math.log((1 + code) / (1 - code)) * LOG32
end

local function clamp(value)
    return math.max(-matchup.LIMIT, math.min(matchup.LIMIT, value))
end

local function key_of(own, enemy)
    return own * 65536 + enemy
end

-- The pair's log exchange: the network's when it has run, else the table's.
local function pair_log(own, enemy)
    local key = key_of(own, enemy)
    local known = corrected[key]
    if known ~= nil then
        return known
    end
    local exchange = tables[key]
    if exchange == nil then
        exchange = table_exchange(own, enemy)
        tables[key] = exchange
        matchup.stats.pairs = matchup.stats.pairs + 1
        if network ~= nil and not queued[key] then
            queued[key] = true
            queue[#queue + 1] = {own, enemy}
        end
    end
    return clamp(log_of_code(code_of(exchange)))
end

-- A few queued pairs through the network.
function matchup.advance()
    if network == nil then
        return
    end
    local runs = 0
    while runs < matchup.PER_TURN and #queue > 0 do
        local pair = table.remove(queue)
        local own, enemy = pair[1], pair[2]
        local key = key_of(own, enemy)
        local exchange = tables[key]
        local out = network:run({
            own = brain.tensor(numbers_of(own)),
            enemy = brain.tensor(numbers_of(enemy)),
            table = brain.tensor({code_of(exchange)}),
            flags = brain.tensor({exchange <= 0 and 1 or 0, exchange == math.huge and 1 or 0}),
        })
        local port = out.matchup
        corrected[key] = clamp(log_of_code(port:get(1):tonumber()))
        matchup.stats.network = matchup.stats.network + 1
        runs = runs + 1
    end
end

-- Whether an option is weighed: a finished, armed unit that moves, not a
-- builder or a commander.
local function armed_mobile(info)
    return info ~= nil and info.dps > 0 and info.mobile and not info.is_builder and not info.is_commander
end

-- The enemy's mobile force to counter: the picture's composition, the
-- heaviest ENEMY_TYPES types by weight.
function matchup.set_enemies(picture)
    enemies = nil
    if picture == nil or picture.composition == nil then
        return
    end
    local list = {}
    for _, item in ipairs(picture.composition) do
        if item.weight > 0 and facts.info[item.type] ~= nil then
            list[#list + 1] = item
        end
    end
    table.sort(list, function(a, b)
        if a.weight == b.weight then
            return a.type < b.type
        end
        return a.weight > b.weight
    end)
    while #list > matchup.ENEMY_TYPES do
        table.remove(list)
    end
    if #list > 0 then
        enemies = list
    end
end

function matchup.has_enemies()
    return enemies ~= nil
end

-- An armed option's counter score: its weighted mean log exchange against
-- the enemy's types, or nil for an option that is not weighed.
function matchup.counter(option)
    if enemies == nil or not armed_mobile(facts.info[option]) then
        return nil
    end
    local sum, total = 0, 0
    for _, item in ipairs(enemies) do
        sum = sum + item.weight * pair_log(option, item.type)
        total = total + item.weight
    end
    if total <= 0 then
        return nil
    end
    return sum / total
end

matchup.table_exchange = table_exchange
matchup.dps_against = dps_against
matchup.manual_reach = manual_reach

-- R43 round 29: type `a`'s damage a second against type `b` from every weapon that reaches `distance` world
-- units, manual fire included (paralyzers, stockpiled and air-only weapons left out), in dps_against's units.
function matchup.duel_dps(a, b, distance)
    local record = units[a]
    local target = facts.info[b]
    if record == nil or target == nil then
        return 0
    end
    local flies = (target.values.canfly or 0) ~= 0
    local total = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local weapon = weapon_of(record, slot)
        if weapon ~= nil and not truthy(field(weapon, "paralyzer")) and not truthy(field(weapon, "stockpile"))
            and not (truthy(field(weapon, "toairweapon")) and not flies) then
            local range = whole(field(weapon, "range") or 0)
            if range >= distance and range < UNSET_RANGE then
                local damage = whole(weapon:damage(b))
                local burst = whole(field(weapon, "burst") or 0)
                local reload = whole(field(weapon, "reloadtime") or 0)
                total = total + damage * (burst > 0 and burst or 1) * 30 / (reload > 0 and reload or 1)
            end
        end
    end
    return total
end

-- R43 round 29: the damage one volley of type `a`'s manual-fire weapons does to type `b` (each such weapon's
-- damage against `b` times its burst; a paralyzer does none), or 0.
function matchup.manual_volley(a, b)
    local record = units[a]
    if record == nil then
        return 0
    end
    local total = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local weapon = weapon_of(record, slot)
        if weapon ~= nil and truthy(field(weapon, "commandfire")) and not truthy(field(weapon, "paralyzer")) then
            local burst = whole(field(weapon, "burst") or 0)
            total = total + whole(weapon:damage(b)) * (burst > 0 and burst or 1)
        end
    end
    return total
end
matchup.code_of = code_of
matchup.log_of_code = log_of_code
matchup.numbers_of = numbers_of

return matchup
