-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 7's ship-quality steer (data/openings/r43naval.py). Players buy many cheap boats, but from minute
-- 20 most of their naval metal goes into the dearest ships they can build: the table holds, by the map's
-- water share and the minute, the metal-weighted mean metal of the armed ships they picked. The seat's own
-- finished armed ships are weighed the same way; while they fall short of the target (deficit, at most CAP in
-- log metal), and the seat has a plant that builds armed ships:
--   an armed ship option gains WEIGHT * deficit * (its log metal - the mean of the ships offered);
--   a plant whose armed ships cost more, by STEP, than any the seat's plants build gains WEIGHT * deficit;
--   a builder that moves and can build such a plant gains WEIGHT * deficit, while none is started.
-- Everything is read from a type's numbers and the seat's own units; no name of a unit, a mod or a map.

local econ = require("econ")
local facts = require("facts")
local required = require("required")
local rows = require("rows")

local naval = {}

naval.WEIGHT = 1.0
naval.CAP = math.log(4)
naval.STEP = 1.5
naval.on = false
naval.steered = 0

local model = nil

-- The package's ship table (lua/navaltable.lua, written by r43naval.py pack), when it holds a row per water
-- band and a cell per minute.
local function load_table()
    local ok, found = pcall(require, "navaltable")
    if not ok or type(found) ~= "table" or type(found.water_bands) ~= "table" or type(found.minutes) ~= "table"
        or type(found.log_metal) ~= "table" or #found.log_metal ~= #found.water_bands then
        return nil
    end
    return found
end

-- Called from opening.setup: the steer runs with opening `tempo`, and at that value a seat without the table
-- is not seated (required.lua), it never plays without the steer.
function naval.setup(on, network)
    naval.on = on == true
    naval.steered = 0
    model = nil
    if naval.on then
        model = load_table()
        if model == nil and network == true then
            required.fail("table", "navaltable")
        end
    end
end

local ship_cache, yard_cache = {}, {}

local function armed_ship(type_index)
    local found = ship_cache[type_index]
    if found == nil then
        local info = facts.info[type_index]
        found = info ~= nil and info.mobile and info.dps > 0 and not info.is_builder and not info.is_commander
            and rows.option_family(type_index) == "ship"
        ship_cache[type_index] = found
    end
    return found
end

-- The dearest armed ship a plant builds (0 for none).
local function yard_best(type_index)
    local found = yard_cache[type_index]
    if found == nil then
        found = 0
        local info = facts.info[type_index]
        if info ~= nil and info.is_builder and not info.mobile then
            for _, made in ipairs(info.menu or {}) do
                if armed_ship(made) then
                    found = math.max(found, facts.info[made].cost_m)
                end
            end
        end
        yard_cache[type_index] = found
    end
    return found
end

local function target(model_, minute)
    local map = facts.map
    local water = map ~= nil and map.water_share or 0
    local row = nil
    for at, low in ipairs(model_.water_bands) do
        if water >= low then
            row = at
        end
    end
    local col = 1
    for at, low in ipairs(model_.minutes) do
        if minute >= low then
            col = at
        end
    end
    local cells = row ~= nil and model_.log_metal[row] or nil
    if cells == nil then
        return nil
    end
    for at = col, 1, -1 do
        if cells[at] ~= nil then
            return cells[at]
        end
    end
    return nil
end

function naval.steer(decision, scores, me)
    if decision == nil or scores == nil or me == nil then
        return scores
    end
    local model_ = model
    if not naval.on or model_ == nil then
        return scores
    end
    local goal = target(model_, (me.tick or 0) / 1800)
    if goal == nil then
        return scores
    end
    local metal, squares, best_yard = 0, 0, 0
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        if econ.is_finished(unit) then
            local type_index = unit.type_index or 0
            if armed_ship(type_index) then
                local cost = math.max(1, facts.info[type_index].cost_m)
                metal = metal + cost
                squares = squares + cost * cost
            else
                best_yard = math.max(best_yard, yard_best(type_index))
            end
        end
    end
    if best_yard <= 0 then
        return scores
    end
    local own = metal > 0 and math.log(squares / metal) or 0
    local deficit = math.min(naval.CAP, goal - own)
    if deficit <= 0 then
        return scores
    end
    local better = best_yard * naval.STEP
    local started_better = false
    for type_index, count in pairs(econ.started) do
        if count > 0 and yard_best(type_index) > better then
            started_better = true
            break
        end
    end
    local options = decision.options
    local logs, sum, n = {}, 0, 0
    for at = 1, #scores do
        if scores[at] > -math.huge and armed_ship(options[at]) then
            logs[at] = math.log(math.max(1, facts.info[options[at]].cost_m))
            sum, n = sum + logs[at], n + 1
        end
    end
    local out, moved = nil, false
    local function shift(at, amount)
        if out == nil then
            out = {}
            for index = 1, #scores do
                out[index] = scores[index]
            end
        end
        out[at] = out[at] + amount
        moved = true
    end
    local mean = n > 0 and sum / n or 0
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local option = options[at]
            local info = facts.info[option]
            if logs[at] ~= nil and n > 1 then
                shift(at, naval.WEIGHT * deficit * (logs[at] - mean))
            elseif yard_best(option) > better then
                shift(at, naval.WEIGHT * deficit)
            elseif not started_better and info ~= nil and info.mobile and info.is_builder and not info.is_commander then
                for _, made in ipairs(info.menu or {}) do
                    if yard_best(made) > better then
                        shift(at, naval.WEIGHT * deficit)
                        break
                    end
                end
            end
        end
    end
    if moved then
        naval.steered = naval.steered + 1
        return out
    end
    return scores
end

return naval
