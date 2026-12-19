-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The structures tick. A metal maker follows the energy on hand. An idle
-- factory queues the level's pick (choice.lua). A building whose secondary
-- queue is busy is left alone when the factory filter says so. `picking`
-- names the factories the tick will ask for a pick, reading only, so that
-- at a network level the turn scores their menus together first
-- (brain.lua).

local choice = require("choice")
local econ = require("econ")
local facts = require("facts")
local rng = require("rng")
local types = require("types")

local structures = {}

-- R43 round 8 (decision 91), upgrades. A building on a standing mission (a tower's default Guard_NoMove)
-- is free to build: before, only one with no order at all was asked, so one mod's Core towers were never
-- upgraded by either player. Such a building is asked at most once every STANDING_EVERY ticks, since its
-- queued build may sit behind the standing mission. A building whose menu is only its upgrades (facts.lua)
-- draws one only when the seat's metal and energy on hand, with UPGRADE_SECONDS of income, pay for it.
structures.STANDING = {Guard_NoMove = true, Standby = true}
structures.STANDING_EVERY = 900
structures.UPGRADE_SECONDS = 60
structures.HOLD_TICKS = 300
-- R43 round 20: off at the levels that leave upgrades out (levels.lua).
structures.UPGRADE_ON = true
structures.counts = {standing = 0, upgrade_held = 0, upgrade_asked = 0}
local standing_asked = {}
-- A building whose upgrade the seat could not pay for is asked again HOLD_TICKS later, not every tick.
local held_until = {}

-- Whether the building's head order leaves it free to build: none, or a standing mission.
local function free(unit, tick)
    if (held_until[unit.id] or -1) > tick then
        return false
    end
    local present = unit:head_order()
    if present == nil then
        return true
    end
    if not structures.STANDING[present] then
        return false
    end
    local asked = standing_asked[unit.id]
    return asked == nil or tick - asked >= structures.STANDING_EVERY
end

-- Whether the seat can pay for an upgrade now (its stores and a minute of income).
local function affords(me, type_index)
    local info = facts.info[type_index]
    if info == nil then
        return false
    end
    local money = econ.money(me)
    local seconds = structures.UPGRADE_SECONDS
    return money.m_bank + math.max(0, money.m_income) * seconds >= info.cost_m
        and money.e_bank + math.max(0, money.e_income - money.e_drain) * seconds >= (info.cost_e or 0)
end

local power_top_byte = 0x42

local function runs_power_toggle(rules, row)
    local filter = rules.factory_tick_filter
    if type(filter) == "table" and filter.power_toggle == "energy-use-32" then
        local bits = types.bits(row.energy_use)
        local top = (bits >> 24) & 0xFF
        if top >= 128 then
            top = top - 256
        end
        return top >= power_top_byte
    end
    return (row.makes_metal or 0) ~= 0
end

-- The building's type row when the tick looks at it at all, else nil.
local function considered(seat, unit)
    if unit == nil or unit.building ~= true or unit.live ~= true then
        return nil
    end
    local filter = seat.rules.factory_tick_filter
    if type(filter) == "table" and filter.skip_busy and unit:has_background_order() == true then
        return nil
    end
    local row = seat.types[unit.type_index]
    if type(row) ~= "table" then
        return nil
    end
    return row
end

-- Whether one_structure will ask this building for a pick.
local function will_pick(seat, unit)
    local row = considered(seat, unit)
    if row == nil or runs_power_toggle(seat.rules, row) or (row.build_count or 0) == 0 then
        return false
    end
    return free(unit, seat.me.tick or 0)
end

local function one_structure(seat, unit)
    local row = considered(seat, unit)
    if row == nil then
        return
    end
    local me = seat.me
    if runs_power_toggle(seat.rules, row) then
        local on = false
        if me.energy > me.metal + me.metal then
            if not (me.energy_produced - me.energy_requested > 0) then
                return
            end
            if rng.below(5) == 0 then
                return
            end
            on = true
        end
        unit:on(on)
        return
    end
    if (row.build_count or 0) == 0 then
        return
    end
    local tick = me.tick or 0
    -- R43 round 18: a launcher or anti-nuke stocks its round in nuke.lua's own turn, whatever its head order
    -- (nuke.lua aims a launcher with attack_ground, and free() would wait on that for ever).
    if require("nuke").kind_of(unit.type_index or 0) then
        return
    end
    if not free(unit, tick) then
        return
    end
    local standing = unit:head_order() ~= nil
    local pick = choice.pick(seat, unit)
    if pick ~= 0 then
        local info = facts.info[pick]
        if info ~= nil and info.upgrade_of ~= nil then
            if not structures.UPGRADE_ON then
                return
            end
            if not affords(me, pick) then
                structures.counts.upgrade_held = structures.counts.upgrade_held + 1
                held_until[unit.id] = tick + structures.HOLD_TICKS
                return
            end
            structures.counts.upgrade_asked = structures.counts.upgrade_asked + 1
        end
        if standing then
            standing_asked[unit.id] = tick
            structures.counts.standing = structures.counts.standing + 1
        end
        local accepted = unit:queue(pick, 1)
        choice.ordered(seat, unit, pick, true, accepted == true)
    end
end

function structures.run(seat, squad)
    local me = seat.me
    if me == nil or type(me.squad_size) ~= "function" then
        return
    end
    local count = me:squad_size(squad)
    if type(count) ~= "number" then
        return
    end
    for index = 1, count do
        one_structure(seat, me:squad_member(squad, index))
    end
end

-- The factories run() will ask for a pick this turn, in its order.
function structures.picking(seat, squad)
    local picking = {}
    local me = seat.me
    if me == nil or type(me.squad_size) ~= "function" then
        return picking
    end
    local count = me:squad_size(squad)
    if type(count) ~= "number" then
        return picking
    end
    for index = 1, count do
        local unit = me:squad_member(squad, index)
        if will_pick(seat, unit) then
            picking[#picking + 1] = unit
        end
    end
    return picking
end

return structures
