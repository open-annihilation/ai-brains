-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The recorder as a replay seat (--replay-brain): it watches a recorded
-- player and records each build that player started as a production
-- decision, with the rows the brain would have scored and the option the
-- player took. Classic's tasks do not run: a replay seat's orders are all
-- refused.
--
-- onUnitCreated tells the seat the type its player started. A recording
-- does not say which unit started it until the build finishes, so a replay
-- seat's onUnitCreated has no builder. The seat takes the nearest finished
-- unit of the player whose menu holds the type, or, for a mobile unit, the
-- finished plant whose spot it appeared on. (P07 starts from the recorded
-- builder link and corrects it; the seat cannot read that link until the
-- finish.) The units the seat started with count as finished: its
-- commander reads as unfinished until its first full unit record, and a
-- commander the playback creates again before the player's first build
-- (under a new unit id) is still a starting unit, as is a unit the
-- recording creates complete (a build it never showed). Every
-- build the player started counts in the history, with a builder or not.
-- When the build finishes, onUnitFinished names the recorded builder; the
-- seat records that link as a line of its own and counts how often the two
-- agree.

local econ = require("econ")
local facts = require("facts")
local recorder = require("recorder")
local rows = require("rows")

local shadow = {}

-- A plant's spot: a mobile unit within this many world units of a plant
-- was built there.
local PLANT_SPOT = 64

shadow.decisions = 0
shadow.no_builder = 0
-- Commanders the playback created again before the player's first build.
shadow.restarted = 0
-- Units the recording created complete.
shadow.complete = 0
shadow.agree = 0
shadow.disagree = 0

-- Unit id -> builder id the seat took, until the recording names one.
local taken = {}

local function position_of(unit)
    local x = unit.x
    local z = unit.z
    if x == nil or z == nil then
        return nil
    end
    return facts.number_of(x), facts.number_of(z)
end

function shadow.builder_of(me, unit, type_index)
    local info = facts.info[type_index]
    local ux, uz = position_of(unit)
    if info == nil or ux == nil then
        return nil
    end
    local plant, plant_distance = nil, nil
    local mobile, mobile_distance = nil, nil
    local list = me:units()
    for index = 1, #list do
        local candidate = list[index]
        if candidate ~= unit and econ.is_finished(candidate) then
            local candidate_info = facts.info[candidate.type_index or 0]
            if candidate_info ~= nil and candidate_info.menu_set[type_index] then
                local cx, cz = position_of(candidate)
                if cx ~= nil then
                    local dx = cx - ux
                    local dz = cz - uz
                    local distance = dx * dx + dz * dz
                    if candidate_info.mobile then
                        if mobile_distance == nil or distance < mobile_distance then
                            mobile, mobile_distance = candidate, distance
                        end
                    elseif plant_distance == nil or distance < plant_distance then
                        plant, plant_distance = candidate, distance
                    end
                end
            end
        end
    end
    if info.mobile and plant ~= nil and plant_distance <= PLANT_SPOT * PLANT_SPOT then
        return plant
    end
    if mobile ~= nil then
        return mobile
    end
    return plant
end

-- The recorded player started a unit.
function shadow.created(me, unit)
    local type_index = unit.type_index
    if type_index == nil or type_index == 0 or facts.info[type_index] == nil then
        return
    end
    if econ.is_start_unit(unit) then
        return
    end
    if unit.finished == true then
        -- The recording created the unit complete: a full unit record
        -- brought the playback up to a unit whose build it never showed.
        -- No build of the player's was seen to start, so it is no decision
        -- and no step of the history (P07 has none either); from here it
        -- counts as a unit the seat started with.
        econ.add_start_unit(me, unit)
        shadow.complete = shadow.complete + 1
        return
    end
    local builder = shadow.builder_of(me, unit, type_index)
    if builder == nil and econ.step == 0 and facts.info[type_index].is_commander then
        -- Playback can create a player's commander again in its first
        -- ticks, under a new unit id, after the seat's first turn: it is
        -- still the unit the player started with, not a build.
        econ.add_start_unit(me, unit)
        shadow.restarted = shadow.restarted + 1
        return
    end
    econ.before_build(me, unit, builder)
    if builder == nil then
        -- A unit given or captured, or a build no unit of the player could
        -- have started. It still counts as a build the player started.
        shadow.no_builder = shadow.no_builder + 1
    else
        local decision = rows.decide(me, builder, type_index)
        if decision ~= nil then
            recorder.decision(decision, type_index, "recorded", unit, true)
            shadow.decisions = shadow.decisions + 1
        end
        taken[unit.id] = builder.id
    end
    econ.started_build(me, type_index, unit, builder)
end

-- The recording names the builder when the build finishes.
function shadow.finished(unit, builder)
    local id = unit.id
    local guess = taken[id]
    taken[id] = nil
    if builder == nil then
        return
    end
    recorder.link(unit, builder)
    if guess == nil then
        return
    end
    if builder.id == guess then
        shadow.agree = shadow.agree + 1
    else
        shadow.disagree = shadow.disagree + 1
    end
end

return shadow
