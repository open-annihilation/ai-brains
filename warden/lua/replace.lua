-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 8 (decision 91): giving slots and spots to better buildings, from the seat's own numbers.
--
-- Extractors. When a builder the seat has can build an extractor that draws SWAP_RATIO times the metal of
-- one the seat stands, on the same ground (both under water or neither), the weakest such extractor is
-- reclaimed and the better one built on its spot: one swap at a time, and only while the swapped extractor
-- makes at most SWAP_SHARE of the seat's metal income, the seat can pay for the new one with what it holds
-- and UPGRADE_SECONDS of income, and its energy over its drain covers the new one's use.
--
-- Slots. From LIMIT_START of the unit limit's slots held (placement.lua), a power structure or a defence
-- whose worth per slot is under 1 / REPLACE_RATIO of the best of its kind the seat already stands is
-- reclaimed, the least worth first, at most REPLACE_IN_FLIGHT at once; the freed slot goes to the draw, which
-- weighs picks per slot near the limit. Power is worth what it makes (facts.output_here; a store, which makes
-- nothing, is never reclaimed); a defence its fire, against the seat's defences that reach between
-- 1 / REACH_BAND and REACH_BAND as far and fire at the same targets (aircraft or not), so a light tower gives
-- way to a heavy one, never to a long-range gun.
-- A power structure goes only while the seat's energy over its drain, less what the structure makes, stays
-- above ENERGY_MARGIN of the drain; a damaged defence (under HEALTHY of its health) is in a fight and stays.

local econ = require("econ")
local stagger = require("stagger")
local facts = require("facts")
local maker = require("maker")
local placement = require("placement")

local replace = {}

replace.SWAP_RATIO = 2
replace.SWAP_SHARE = 0.2
replace.SWAP_GIVE_UP = 3600
replace.UPGRADE_SECONDS = 60
replace.REPLACE_RATIO = 4
replace.REPLACE_IN_FLIGHT = 2
replace.ENERGY_MARGIN = 0.1
replace.HEALTHY = 0.9
replace.REACH_BAND = 2
replace.EVERY = 150
replace.PHASE = 37
-- R43 round 20: off at the levels that leave replacing out (levels.lua).
replace.ON = true
replace.counts = {swaps = 0, swaps_built = 0, swaps_dropped = 0, replaced = 0}

local swap = nil
local replacing = {}

function replace.reset()
    swap = nil
    replacing = {}
    replace.counts = {swaps = 0, swaps_built = 0, swaps_dropped = 0, replaced = 0}
end

local function raw_of(component)
    if type(component) == "userdata" or type(component) == "table" then
        local method = component.raw
        if type(method) == "function" then
            return method(component)
        end
    end
    return component or 0
end

local function distance(ax, az, bx, bz)
    local dx, dz = ax - bx, az - bz
    return math.sqrt(dx * dx + dz * dz)
end

local function under_water(info)
    return (info.values.min_water_depth or 0) > 0
end

local function finished(unit)
    return unit.finished == true or unit.finished == 1
end

local function quiet(unit)
    local present, _, idle = unit:head_order()
    return present == nil or idle == true
end

-- What a structure is worth per slot, by its kind.
local function worth(type_index, kind)
    local info = facts.info[type_index]
    if info == nil then
        return 0
    end
    if kind == "power" then
        return placement.output_of(type_index)
    end
    return info.dps
end

local AIMS_AIR = nil
for at, key in ipairs(facts.WEAPON_FLAGS) do
    if key == "aims_air" then
        AIMS_AIR = at
    end
end

local function aims_air(type_index)
    local weapons = facts.weapon_facts(type_index)
    return AIMS_AIR ~= nil and type(weapons) == "table" and weapons[AIMS_AIR] == 1
end

-- Whether a standing defence `other` is one `entry` can give way to: the same targets, a like reach.
local function like(entry, other)
    local a, b = facts.info[entry.type_index], facts.info[other.type_index]
    local ra, rb = placement.reach_of(a), placement.reach_of(b)
    if ra <= 0 or rb <= 0 or rb > ra * replace.REACH_BAND or rb * replace.REACH_BAND < ra then
        return false
    end
    return aims_air(entry.type_index) == aims_air(other.type_index)
end

local function affords(money, info)
    local seconds = replace.UPGRADE_SECONDS
    return money.m_bank + math.max(0, money.m_income) * seconds >= info.cost_m
        and money.e_bank + math.max(0, money.e_income - money.e_drain) * seconds >= (info.cost_e or 0)
end

-- The seat's extractors and the best extractor each finished builder can build, on land and under water.
local function extractor_picture(me)
    local own, builders, best = {}, {}, {}
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and unit.x ~= nil and finished(unit) then
            if info.extractor and not info.mobile then
                own[#own + 1] = {unit = unit, info = info, x = facts.number_of(unit.x), z = facts.number_of(unit.z)}
            elseif info.is_builder and info.mobile and not info.is_commander and (info.values.worker_time or 0) > 0 then
                builders[#builders + 1] = {unit = unit, info = info, x = facts.number_of(unit.x), z = facts.number_of(unit.z)}
                for _, option in ipairs(info.menu) do
                    local made = facts.info[option]
                    if made ~= nil and made.extractor and not made.mobile then
                        local ground = under_water(made) and "water" or "land"
                        local found = best[ground]
                        if found == nil or made.values.extracts_metal > facts.info[found].values.extracts_metal then
                            best[ground] = option
                        end
                    end
                end
            end
        end
    end
    return own, builders, best
end

local function swap_turn(me, tick, money)
    if swap ~= nil then
        local builder = swap.builder
        if builder.live ~= true or tick - swap.since >= replace.SWAP_GIVE_UP then
            replace.counts.swaps_dropped = replace.counts.swaps_dropped + 1
            placement.reclaimers[swap.builder_id] = nil
            swap = nil
        elseif builder:head_order() ~= "ReclaimUnit" then
            placement.reclaimers[swap.builder_id] = nil
            local accepted = builder:build(swap.type_index, swap.at)
            if accepted then
                replace.counts.swaps_built = replace.counts.swaps_built + 1
            else
                replace.counts.swaps_dropped = replace.counts.swaps_dropped + 1
            end
            swap = nil
        end
        return
    end
    local own, builders, best = extractor_picture(me)
    if #own == 0 or #builders == 0 then
        return
    end
    local income = math.max(0, money.m_income)
    local weakest = nil
    for _, entry in ipairs(own) do
        local better = best[under_water(entry.info) and "water" or "land"]
        local better_info = better ~= nil and facts.info[better] or nil
        if better_info ~= nil and better_info.values.extracts_metal >= replace.SWAP_RATIO * entry.info.values.extracts_metal
            and placement.output_of(entry.unit.type_index) <= replace.SWAP_SHARE * income
            and affords(money, better_info)
            and money.e_income - money.e_drain >= math.max(0, better_info.values.energy_use or 0) then
            if weakest == nil or entry.info.values.extracts_metal < weakest.info.values.extracts_metal then
                weakest = entry
                weakest.better = better
            end
        end
    end
    if weakest == nil then
        return
    end
    local chosen, chosen_distance = nil, nil
    for _, builder in ipairs(builders) do
        if builder.info.menu_set[weakest.better] and quiet(builder.unit) and placement.reclaimers[builder.unit.id] == nil then
            local d = distance(builder.x, builder.z, weakest.x, weakest.z)
            if chosen == nil or d < chosen_distance then
                chosen, chosen_distance = builder, d
            end
        end
    end
    if chosen == nil then
        return
    end
    local position = weakest.unit.position
    if position == nil then
        return
    end
    local at = {x = fixed.raw(raw_of(position.x)), y = fixed.raw(raw_of(position.y)), z = fixed.raw(raw_of(position.z))}
    if chosen.unit:reclaim(weakest.unit) then
        replace.counts.swaps = replace.counts.swaps + 1
        placement.reclaimers[chosen.unit.id] = tick
        swap = {builder = chosen.unit, builder_id = chosen.unit.id, type_index = weakest.better, at = at, since = tick}
    end
end

local function slot_turn(me, tick, money)
    local limit = placement.unit_limit()
    if type(limit) ~= "number" or limit <= 0 then
        return
    end
    local scan = placement.scan(me, tick)
    if scan.units < placement.LIMIT_START * limit then
        return
    end
    local in_flight = 0
    for id, since in pairs(replacing) do
        if placement.reclaimers[id] == nil or tick - since >= replace.SWAP_GIVE_UP then
            replacing[id] = nil
        else
            in_flight = in_flight + 1
        end
    end
    if in_flight >= replace.REPLACE_IN_FLIGHT then
        return
    end
    local best_power = 0
    local defences = {}
    for _, entry in ipairs(scan.held) do
        if entry.kind == "power" then
            best_power = math.max(best_power, worth(entry.type_index, "power"))
        elseif entry.kind == "defence" then
            defences[#defences + 1] = entry
        end
    end
    -- The best standing defence like each defence type, once a turn.
    local best_like = {}
    local function best_of(entry)
        local found = best_like[entry.type_index]
        if found == nil then
            found = 0
            for _, other in ipairs(defences) do
                if like(entry, other) then
                    found = math.max(found, worth(other.type_index, "defence"))
                end
            end
            best_like[entry.type_index] = found
        end
        return found
    end
    local surplus = money.e_income - money.e_drain
    local weakest, weakest_worth = nil, nil
    for _, entry in ipairs(scan.held) do
        local kind = entry.kind
        if kind == "power" or kind == "defence" then
            local value = worth(entry.type_index, kind)
            local best = kind == "power" and best_power or best_of(entry)
            -- R43 round 9: a metal maker whose energy is not spare makes nothing; it is the first to go.
            local info = facts.info[entry.type_index]
            local idle_maker = kind == "power" and info ~= nil and info.maker and not maker.spare(me, info)
            if idle_maker and best > 0 then
                value = best * 1e-6
            end
            if value > 0 and value * replace.REPLACE_RATIO <= best and (weakest == nil or value < weakest_worth) then
                -- A maker gone frees the energy it burns, so only other power is kept for the energy it makes.
                local keep = false
                if kind == "power" and not idle_maker then
                    local energy = facts.output_here(entry.type_index)
                    keep = surplus - math.max(0, energy or 0) < replace.ENERGY_MARGIN * money.e_drain
                else
                    local health, most = entry.unit.health, entry.unit.max_health
                    if health ~= nil and most ~= nil and facts.number_of(most) > 0 then
                        keep = facts.number_of(health) < replace.HEALTHY * facts.number_of(most)
                    end
                end
                if not keep then
                    weakest, weakest_worth = entry, value
                end
            end
        end
    end
    if weakest == nil then
        return
    end
    local chosen, chosen_distance = nil, nil
    for _, builder in ipairs(scan.builders) do
        if quiet(builder.unit) and placement.reclaimers[builder.unit.id] == nil then
            local d = distance(builder.x, builder.z, weakest.x, weakest.z)
            if chosen == nil or d < chosen_distance then
                chosen, chosen_distance = builder, d
            end
        end
    end
    if chosen ~= nil and chosen.unit:reclaim(weakest.unit) then
        replace.counts.replaced = replace.counts.replaced + 1
        placement.reclaimers[chosen.unit.id] = tick
        replacing[chosen.unit.id] = tick
    end
end

function replace.turn(me, tick)
    if not replace.ON or stagger.of(tick) % replace.EVERY ~= replace.PHASE then
        return
    end
    local money = econ.money(me)
    swap_turn(me, tick, money)
    slot_turn(me, tick, money)
end

function replace.status()
    local c = replace.counts
    local text = string.format("replace swaps %d built %d dropped %d replaced %d", c.swaps, c.swaps_built,
        c.swaps_dropped, c.replaced)
    local ok, structures = pcall(require, "tasks.structures")
    if ok and type(structures) == "table" and structures.counts ~= nil then
        local s = structures.counts
        text = text .. string.format(" upgrades asked %d held %d standing %d", s.upgrade_asked, s.upgrade_held, s.standing)
    end
    local found, naval = pcall(require, "naval")
    if found and type(naval) == "table" then
        text = text .. string.format(" naval %d", naval.steered or 0)
    end
    text = text .. " " .. maker.status() .. string.format(" sensor sites refused %d", placement.counts_sensor_refused or 0)
    text = text .. " " .. require("levels").status()
    local armed, nuke = pcall(require, "nuke")
    if armed and type(nuke) == "table" then
        text = text .. " " .. nuke.status()
    end
    local got, quality = pcall(require, "quality")
    if got and type(quality) == "table" then
        text = text .. string.format(" quality %d", quality.steered or 0)
    end
    local wet, water = pcall(require, "water")
    if wet and type(water) == "table" and water.counts ~= nil then
        text = text .. string.format(" water air_only %d guard %d hover %d", water.counts.air_only, water.counts.guard,
            water.counts.hover)
    end
    local seen, sight = pcall(require, "sight")
    if seen and type(sight) == "table" then
        text = text .. string.format(" radar tracked %d", sight.tracked or 0)
    end
    return text
end

return replace
