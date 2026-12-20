-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 8's army-quality steer (decision 91: "as the battle progresses, bias towards higher value units
-- and longer range weapons"), from data/openings/r43army.py. Each armed mobile type is placed among the armed
-- mobile types of its own family (land, steep, hover, amphibious, ship or air) by z of the log of its metal and
-- of the log of its longest army weapon's reach, as the fit placed players' picks. The table holds, by the
-- minute, the metal-weighted mean of both over strong players' picks: about -1.4 and -0.8 at the start, +1.5
-- and +0.9 past an hour. The seat's own finished armed units are weighed the same way; while they fall short
-- (each deficit at most CAP), an armed mobile option gains WEIGHT * (the metal deficit times its z of metal
-- less the mean of those offered, plus the same for reach).

local facts = require("facts")
local required = require("required")
local routes = require("routes")

local quality = {}

quality.WEIGHT = 0.5
quality.CAP = 1.5
-- R43 round 24 (decision 96): the goal is at least the enemy's. Once the seat remembers ENEMY_LEAST armed
-- mobile enemies, the goal is the larger of the table's and their metal-weighted mean z of metal and of reach.
-- Strong players' first minutes are cheap raiders, and the table follows them, so against one mod's computer
-- players, who field 200 to 350 metal units by minute eight, the seat drew 20 metal infantry and scouts.
-- false plays as round 23 did.
quality.ENEMY_ON = true
quality.ENEMY_LEAST = 4
quality.on = false
quality.steered = 0

local model = nil
local scales = nil

local function load_table()
    local ok, found = pcall(require, "armytable")
    if not ok or type(found) ~= "table" or type(found.minutes) ~= "table" or type(found.z_metal) ~= "table"
        or type(found.z_reach) ~= "table" or #found.z_metal ~= #found.minutes or #found.z_reach ~= #found.minutes then
        return nil
    end
    return found
end

-- Called from opening.setup: with opening `tempo` a seat without the table is not seated (required.lua).
function quality.setup(on, network)
    quality.on = on == true
    quality.steered = 0
    model, scales = nil, nil
    if quality.on then
        model = load_table()
        if model == nil and network == true then
            required.fail("table", "armytable")
        end
    end
end

local function reach_of(info)
    local best = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local numbers = info.slots[slot]
        if numbers ~= nil then
            local reach, damage = numbers[1] or 0, numbers[4] or 0
            if damage > 0 and reach > 0 and reach < 32767 then
                best = math.max(best, reach)
            end
        end
    end
    return best
end

local function family_of(info)
    local values = info.values
    if (values.canfly or 0) ~= 0 then
        return "air"
    end
    return routes.family_of(values)
end

-- Each armed mobile type's z of metal and of reach within its family, read once the menus are.
local function scale_types()
    local found, by_family = {}, {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and (info.values.canmove or 0) ~= 0 and not info.is_commander and info.cost_m > 0 then
            local reach = reach_of(info)
            local family = reach > 0 and family_of(info) or nil
            if family ~= nil then
                local entry = {family = family, lm = math.log(info.cost_m), lr = math.log(reach)}
                found[index] = entry
                local list = by_family[family] or {}
                list[#list + 1] = entry
                by_family[family] = list
            end
        end
    end
    local least = model.least_types or 3
    local stats = {}
    for family, list in pairs(by_family) do
        if #list >= least then
            local sm, sr = 0, 0
            for _, entry in ipairs(list) do
                sm, sr = sm + entry.lm, sr + entry.lr
            end
            local mm, mr = sm / #list, sr / #list
            local vm, vr = 0, 0
            for _, entry in ipairs(list) do
                vm, vr = vm + (entry.lm - mm) ^ 2, vr + (entry.lr - mr) ^ 2
            end
            stats[family] = {mm, math.max(math.sqrt(vm / #list), 1e-6), mr, math.max(math.sqrt(vr / #list), 1e-6)}
        end
    end
    local out = {}
    for index, entry in pairs(found) do
        local s = stats[entry.family]
        if s ~= nil then
            out[index] = {(entry.lm - s[1]) / s[2], (entry.lr - s[3]) / s[4]}
        end
    end
    return out
end

-- The table's target at `minute`, between the columns.
local function target(minute)
    local minutes = model.minutes
    local function at(list)
        local value = nil
        for column = 1, #minutes do
            if list[column] ~= nil and minute >= minutes[column] then
                value = list[column]
                local following = list[column + 1]
                if following ~= nil and minutes[column + 1] ~= nil and minute < minutes[column + 1] then
                    local share = (minute - minutes[column]) / (minutes[column + 1] - minutes[column])
                    value = value + share * (following - value)
                end
            end
        end
        return value
    end
    return at(model.z_metal), at(model.z_reach)
end

-- The metal-weighted mean z of metal and of reach of the armed mobile enemies the seat remembers, or nil when
-- it remembers fewer than ENEMY_LEAST.
local function enemy_goal()
    local remembered = require("sight").sorted()
    local metal, sum_m, sum_r, count = 0, 0, 0, 0
    for _, enemy in ipairs(remembered or {}) do
        local z = scales[enemy.type or 0]
        local info = facts.info[enemy.type or 0]
        if z ~= nil and info ~= nil and info.cost_m > 0 then
            metal, sum_m, sum_r = metal + info.cost_m, sum_m + info.cost_m * z[1], sum_r + info.cost_m * z[2]
            count = count + 1
        end
    end
    if count < quality.ENEMY_LEAST or metal <= 0 then
        return nil
    end
    return sum_m / metal, sum_r / metal
end

local function finished(unit)
    return unit.finished == true or unit.finished == 1
end

function quality.steer(decision, scores, me)
    if not quality.on or model == nil or decision == nil or scores == nil or me == nil or not facts.menus_ready then
        return scores
    end
    if scales == nil then
        scales = scale_types()
    end
    local options = decision.options
    local offered, sum_m, sum_r = 0, 0, 0
    for at = 1, #scores do
        local z = scores[at] > -math.huge and scales[options[at]] or nil
        if z ~= nil then
            offered, sum_m, sum_r = offered + 1, sum_m + z[1], sum_r + z[2]
        end
    end
    if offered < 2 then
        return scores
    end
    local goal_m, goal_r = target((me.tick or 0) / 1800)
    if goal_m == nil or goal_r == nil then
        return scores
    end
    if quality.ENEMY_ON then
        local enemy_m, enemy_r = enemy_goal()
        if enemy_m ~= nil then
            goal_m, goal_r = math.max(goal_m, enemy_m), math.max(goal_r, enemy_r)
        end
    end
    local metal, own_m, own_r = 0, 0, 0
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local z = scales[unit.type_index or 0]
        if z ~= nil and finished(unit) then
            local cost = facts.info[unit.type_index].cost_m
            metal, own_m, own_r = metal + cost, own_m + cost * z[1], own_r + cost * z[2]
        end
    end
    if metal > 0 then
        own_m, own_r = own_m / metal, own_r / metal
    else
        own_m, own_r = -math.huge, -math.huge
    end
    local deficit_m = math.max(0, math.min(quality.CAP, goal_m - own_m))
    local deficit_r = math.max(0, math.min(quality.CAP, goal_r - own_r))
    if deficit_m <= 0 and deficit_r <= 0 then
        return scores
    end
    local mean_m, mean_r = sum_m / offered, sum_r / offered
    local out = {}
    for at = 1, #scores do
        out[at] = scores[at]
        local z = scores[at] > -math.huge and scales[options[at]] or nil
        if z ~= nil then
            out[at] = out[at] + quality.WEIGHT * (deficit_m * (z[1] - mean_m) + deficit_r * (z[2] - mean_r))
        end
    end
    quality.steered = quality.steered + 1
    return out
end

return quality
