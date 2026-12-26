-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 18 (decision 92, the maintainer: "As we approach unit limits, we should look towards building
-- nukes, and targetting enemy bases, optimizing for estimated metal loss from the explosion. We should also
-- build suitable anti-nuke defences where applicable. These units require stockpiling weapons/shots.").
--
-- A launcher is a structure whose weapon stockpiles, does not intercept and does not paralyse, with a reach of
-- at least LAUNCHER_RANGE; an anti-nuke is a structure whose weapon stockpiles and intercepts. Both build their
-- rounds with unit:stockpile (nuke.stock); no name of a unit, a weapon or a mod is read.
--   - The draw: once the game is late (the unit limit's pressure at least LATE_PRESSURE, or minute LATE_MINUTE),
--     while the seat has started fewer than LAUNCHERS_MOST launchers, none is being built, and its income pays
--     one in PAY_SECONDS, a launcher on a builder's menu is drawn as the menu's best other option plus LIFT.
--     An anti-nuke is drawn the same way while the seat has started fewer than ANTI_MOST, once it remembers an
--     enemy launcher, or one from the late game on.
--   - The fire: every FIRE_EVERY ticks each finished launcher is aimed (attack_ground) at the place that loses
--     the enemy the most metal in its blast (half the weapon's area): the remembered enemy structures, enemy
--     movers seen within FRESH ticks at MOVER_SHARE of their metal and an enemy commander at COMMANDER_WORTH
--     times, less OWN_COST times the seat's own metal there, and at ANTI_SHARE of that inside the reach of a
--     remembered enemy anti-nuke. It fires only where that loss is at least WORTH times a round's metal; an
--     aim is given again only when the place moves by more than the blast or after HOLD ticks.

local stagger = require("stagger")
local econ = require("econ")
local enemy = require("enemy")
local facts = require("facts")
local sight = require("sight")

local nuke = {}

-- A launcher or anti-nuke stocks its rounds with unit:stockpile (the engine's BuildWeapon order, as a silo's
-- build-missile button gives it; engine 932d72e8 and later). Without that method a launcher would never fire
-- (the base game's silos have empty build lists: the laptop's first launchers held their aim 70 minutes with
-- no shot), so the module is off on an engine that lacks it.
nuke.ON = true
nuke.LAUNCHER_RANGE = 3000
nuke.LATE_PRESSURE = 0.6
nuke.LATE_MINUTE = 50
nuke.LAUNCHERS_MOST = 2
nuke.ANTI_MOST = 2
nuke.PAY_SECONDS = 300
nuke.LIFT = math.log(4)
nuke.FIRE_EVERY = 300
nuke.FRESH = 600
nuke.MOVER_SHARE = 0.5
nuke.COMMANDER_WORTH = 8
nuke.OWN_COST = 2
nuke.ANTI_SHARE = 0.25
nuke.WORTH = 1
nuke.HOLD = 1800
nuke.STOCK_EVERY = 150
nuke.counts = {launchers = 0, antis = 0, aims = 0, held = 0, stocked = 0, busy = 0, no_round = 0, refused = 0}
nuke.disabled = false

local kinds = {}

-- What a type is to this module: "launcher", "anti" or false, with its longest reach and blast radius.
local function kind_of(type_index)
    local cached = kinds[type_index]
    if cached ~= nil then
        return cached.kind, cached.range, cached.blast
    end
    local info = facts.info[type_index]
    local kind, range, blast = false, 0, 0
    if info ~= nil and not info.mobile then
        local flags = facts.weapon_facts(type_index)
        -- facts.WEAPON_FLAGS: aims_air, under_water, paralyzer, stockpile, interceptor, command_fire.
        local paralyzer, stockpile, interceptor = flags[3] == 1, flags[4] == 1, flags[5] == 1
        local coverage = 0
        for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
            local numbers = info.slots[slot]
            if numbers ~= nil then
                range = math.max(range, numbers[1] or 0)
                blast = math.max(blast, (numbers[3] or 0) / 2)
            end
            local covers = facts.weapon_field(type_index, slot, "coverage")
            if type(covers) == "number" then
                coverage = math.max(coverage, covers)
            end
        end
        if stockpile and interceptor then
            kind = "anti"
            -- An anti-nuke protects its coverage, not its weapon's reach.
            if coverage > 0 then
                range = coverage
            end
        elseif stockpile and not paralyzer and range >= nuke.LAUNCHER_RANGE and blast > 0 then
            kind = "launcher"
        end
    end
    if facts.menus_ready then
        kinds[type_index] = {kind = kind, range = range, blast = blast}
    end
    return kind, range, blast
end

nuke.kind_of = kind_of

local function cost(type_index)
    local info = facts.info[type_index or 0]
    return info ~= nil and math.max(0, info.cost_m) or 0
end

-- A launcher's or anti-nuke's round and its metal: the dearest entry it may build. The round is on the
-- computer-player list, not the players' menu (facts.menu_set holds both; the laptop's first launchers found
-- their menu empty).
local function round_of(type_index)
    local info = facts.info[type_index]
    local round, most = nil, 0
    for made in pairs(info ~= nil and info.menu_set or {}) do
        if round == nil or cost(made) > most then
            round, most = made, cost(made)
        end
    end
    return round, most
end

-- A round's metal: the stockpiling weapon's metalpershot, else the dearest entry on its lists.
local function round_metal(type_index)
    local most = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local metal = facts.weapon_field(type_index, slot, "metalpershot")
        if type(metal) == "number" then
            most = math.max(most, metal)
        end
    end
    if most > 0 then
        return most
    end
    local _, metal = round_of(type_index)
    return metal
end

-- How many launchers and anti-nukes the seat has started and finished.
local function started()
    local out = {launcher = 0, anti = 0, launcher_done = 0, anti_done = 0}
    for type_index, count in pairs(econ.started) do
        local kind = count > 0 and kind_of(type_index) or false
        if kind then
            out[kind] = out[kind] + count
            out[kind .. "_done"] = out[kind .. "_done"] + (econ.finished[type_index] or 0)
        end
    end
    return out
end

local function late(me)
    local placement = require("placement")
    local pressure = placement ~= nil and (placement.pressure_now or 0) or 0
    return pressure >= nuke.LATE_PRESSURE or (me.tick or 0) >= nuke.LATE_MINUTE * 1800
end

local function enemy_launcher_seen()
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 and kind_of(entry.type or 0) == "launcher" then
            return true
        end
    end
    return false
end

local function pays(me, type_index)
    local info = facts.info[type_index]
    local money = econ.money(me)
    return info ~= nil and money.m_income * nuke.PAY_SECONDS >= info.cost_m
        and money.e_income * nuke.PAY_SECONDS >= info.cost_e
end

function nuke.steer(decision, scores, me)
    if not nuke.ON or nuke.disabled or decision == nil or scores == nil or me == nil then
        return scores
    end
    if can_stockpile == nil and me.units ~= nil then
        local list = me:units()
        nuke.can_stockpile(list[1])
    end
    if can_stockpile == false then
        return scores
    end
    local options = decision.options
    local offered = false
    for at = 1, #scores do
        if scores[at] > -math.huge and kind_of(options[at]) then
            offered = true
            break
        end
    end
    if not offered then
        return scores
    end
    local have = started()
    local is_late = late(me)
    local want = {
        launcher = is_late and have.launcher < nuke.LAUNCHERS_MOST and have.launcher_done >= have.launcher,
        anti = have.anti < nuke.ANTI_MOST and have.anti_done >= have.anti
            and (enemy_launcher_seen() or (is_late and have.anti < 1)),
    }
    local best = -math.huge
    for at = 1, #scores do
        if scores[at] > best and not kind_of(options[at]) then
            best = scores[at]
        end
    end
    local out = nil
    for at = 1, #scores do
        local kind = scores[at] > -math.huge and kind_of(options[at]) or false
        if kind and want[kind] and pays(me, options[at]) then
            if out == nil then
                out = {}
                for index = 1, #scores do
                    out[index] = scores[index]
                end
            end
            out[at] = math.max(scores[at], best) + nuke.LIFT
            nuke.counts[kind == "launcher" and "launchers" or "antis"] =
                nuke.counts[kind == "launcher" and "launchers" or "antis"] + 1
        end
    end
    return out or scores
end

-- --- the stock ------------------------------------------------------------------------------------------

local stock_asked = {}

-- A launcher or anti-nuke stocks a round (unit:stockpile) when its background queue, where the engine builds a
-- stockpile, is empty; asked at most every STOCK_EVERY ticks (nuke.turn). The laptop's first launchers, left to
-- the structures task, held their aim for 70 minutes and never stocked or fired.
function nuke.stock(unit, tick)
    if not nuke.ON or nuke.disabled or not econ.is_finished(unit) then
        return
    end
    local asked = stock_asked[unit.id]
    if asked ~= nil and tick - asked < nuke.STOCK_EVERY then
        return
    end
    stock_asked[unit.id] = tick
    if unit:has_background_order() == true then
        nuke.counts.busy = nuke.counts.busy + 1
        return
    end
    if unit:stockpile(1) == true then
        nuke.counts.stocked = nuke.counts.stocked + 1
    else
        nuke.counts.refused = nuke.counts.refused + 1
    end
end

-- Whether the engine gives brains unit:stockpile, read once from a unit handle.
local can_stockpile = nil

function nuke.can_stockpile(unit)
    if can_stockpile == nil and unit ~= nil then
        local ok, method = pcall(function()
            return unit.stockpile
        end)
        can_stockpile = ok and type(method) == "function"
        if not can_stockpile then
            print("nuke: off: this engine gives brains no unit:stockpile, so a launcher could not fire")
        end
    end
    return can_stockpile == true
end

-- --- the fire --------------------------------------------------------------------------------------------

local aims = {}

local function distance2(ax, az, bx, bz)
    local dx, dz = ax - bx, az - bz
    return dx * dx + dz * dz
end

-- The metal the enemy loses with a blast of `blast` at each candidate place, the best place and its loss.
local function best_place(me, tick, lx, lz, range, blast)
    local targets, antis = {}, {}
    for _, entry in pairs(sight.memory) do
        local x, z = entry.world_x, entry.world_z
        local info = facts.info[entry.type or 0]
        if x ~= nil and z ~= nil and info ~= nil and (entry.build or 0) > 0 then
            local worth = cost(entry.type) * math.max(0.25, entry.build or 1)
            if info.mobile then
                worth = (tick - (entry.tick or -math.huge) <= nuke.FRESH) and worth * nuke.MOVER_SHARE or 0
            end
            if info.is_commander then
                worth = worth * nuke.COMMANDER_WORTH
            end
            if worth > 0 then
                targets[#targets + 1] = {x = x, z = z, worth = worth, fixed = not info.mobile}
            end
            local kind, reach = kind_of(entry.type or 0)
            if kind == "anti" and (entry.build or 0) >= 0.999 then
                antis[#antis + 1] = {x = x, z = z, reach = reach}
            end
        end
    end
    local own = {}
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        if unit.x ~= nil then
            own[#own + 1] = {x = facts.number_of(unit.x), z = facts.number_of(unit.z), worth = cost(unit.type_index)}
        end
    end
    local blast2, range2 = blast * blast, range * range
    -- Targets and own units in cells a blast wide, so each place reads only its own and the eight around it.
    local cell = math.max(1, blast)
    local function bucket(list)
        local cells = {}
        for _, item in ipairs(list) do
            local key = math.floor(item.x / cell) * 65536 + math.floor(item.z / cell)
            local into = cells[key]
            if into == nil then
                into = {}
                cells[key] = into
            end
            into[#into + 1] = item
        end
        return cells
    end
    local target_cells, own_cells = bucket(targets), bucket(own)
    local function near(cells, x, z, each)
        local gx, gz = math.floor(x / cell), math.floor(z / cell)
        for dx = -1, 1 do
            for dz = -1, 1 do
                for _, item in ipairs(cells[(gx + dx) * 65536 + gz + dz] or {}) do
                    if distance2(x, z, item.x, item.z) <= blast2 then
                        each(item)
                    end
                end
            end
        end
    end
    local best, best_loss = nil, 0
    for _, place in ipairs(targets) do
        if place.fixed and distance2(place.x, place.z, lx, lz) <= range2 then
            local loss = 0
            near(target_cells, place.x, place.z, function(other)
                loss = loss + other.worth
            end)
            near(own_cells, place.x, place.z, function(mine)
                loss = loss - nuke.OWN_COST * mine.worth
            end)
            for _, anti in ipairs(antis) do
                if distance2(place.x, place.z, anti.x, anti.z) <= anti.reach * anti.reach then
                    loss = loss * nuke.ANTI_SHARE
                    break
                end
            end
            if loss > best_loss then
                best, best_loss = place, loss
            end
        end
    end
    return best, best_loss
end

local last_turn = -math.huge
local moved = false

function nuke.turn(me, tick)
    if not nuke.ON or nuke.disabled or me == nil or tick - last_turn < nuke.FIRE_EVERY then
        return
    end
    last_turn = tick
    if not moved and tick >= stagger.FROM then
        -- Once: the next turn falls on the seat's own beat.
        moved = true
        last_turn = tick + stagger.move(tick, nuke.FIRE_EVERY) - nuke.FIRE_EVERY
    end
    local list = me:units()
    if not nuke.can_stockpile(list[1]) then
        return
    end
    for index = 1, #list do
        local unit = list[index]
        local kind, range, blast = kind_of(unit.type_index or 0)
        if kind then
            nuke.stock(unit, tick)
        end
        if kind == "launcher" and econ.is_finished(unit) and unit.x ~= nil then
            local lx, lz = facts.number_of(unit.x), facts.number_of(unit.z)
            local place, loss = best_place(me, tick, lx, lz, range, blast)
            local last = aims[unit.id]
            if place == nil or loss < nuke.WORTH * round_metal(unit.type_index) then
                nuke.counts.held = nuke.counts.held + 1
            elseif last == nil or tick - last.tick >= nuke.HOLD
                    or distance2(last.x, last.z, place.x, place.z) > blast * blast then
                local front = require("front")
                unit:attack_ground(front.point({x = place.x, z = place.z}), false)
                aims[unit.id] = {tick = tick, x = place.x, z = place.z}
                nuke.counts.aims = nuke.counts.aims + 1
            end
        end
    end
end

function nuke.fault(problem)
    if not nuke.disabled then
        nuke.disabled = true
        print("nuke: turned off: " .. tostring(problem))
    end
end

-- How many types of the game are launchers and anti-nukes, once the menus are read (for the status line).
local type_counts = nil

local function types_known()
    if type_counts == nil and facts.menus_ready then
        type_counts = {launcher = 0, anti = 0}
        for type_index in pairs(facts.info) do
            local kind = kind_of(type_index)
            if kind then
                type_counts[kind] = type_counts[kind] + 1
            end
        end
    end
    return type_counts or {launcher = 0, anti = 0}
end

function nuke.status()
    local c = nuke.counts
    local known = types_known()
    return string.format(
        "nukes types %d/%d launchers drawn %d antis drawn %d stocked %d (busy %d refused %d) aims %d held %d%s",
        known.launcher, known.anti, c.launchers, c.antis, c.stocked, c.busy, c.refused, c.aims, c.held,
        nuke.disabled and " (off)" or "")
end

return nuke
