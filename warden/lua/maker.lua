-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- R43 round 9: metal makers only where they pay. The maintainer: "Why are we making metal makers at all on
-- metal maps?" Round 7's seat finished 20 to 300 metal makers a match against the built-in player's 0 to 23,
-- and strong players pick one about every eight extractors (1 to 2.5% of their picks): the seat makes 30 to 40%
-- more energy for its metal than the built-in player, and the production network draws makers as players do
-- when their energy is spare. A maker turns energy into metal, so it pays only when the energy would be wasted:
--   - a maker option is left out of the draw unless the seat's income over its drain is at least the maker's
--     use (round 9 also asked for a store SPARE_SHARE full; NEED_FULL brings that back);
--   - on a map whose surface holds metal (an extractor draws from any ground), a maker is left out while the
--     draw offers an extractor that makes as much metal on this map (facts.output_here) as the maker does.
-- Everything is read from the types' numbers, the map's and the seat's own economy.

local econ = require("econ")
local facts = require("facts")

local maker = {}

maker.SPARE_SHARE = 0.8
-- Measurement switch (the round 9 split in one mod): false plays as round 8 did.
maker.ON = true
-- R43 round 13: from PRESSURE_OFF of the unit limit's pressure a slot is worth more than the metal a maker
-- turns out (round 11's base draws at the 250 limit: 11 makers against the built-in player's 3).
maker.PRESSURE_OFF = 0.5
maker.NEED_FULL = false
maker.counts = {short = 0, outdone = 0, slots = 0}

local function is_maker(info)
    return info ~= nil and info.maker and not info.mobile and (info.values.energy_use or 0) > 0
end

local function metal_of(type_index)
    local _, _, _, metal = facts.output_here(type_index)
    return metal or 0
end

-- R43 round 11: what an extractor draws from bare ground, off any patch (facts.output_here counts a patch under
-- it). Round 10 compared makers with an extractor on a patch, so on any map with a trace of surface metal
-- every maker was outdone (one mod: 25,000 vetoes a game, its economy out-grown in 9 of 26 losses).
local function bare_metal_of(type_index)
    local info = facts.info[type_index]
    local map = facts.map
    if info == nil or map == nil then
        return 0
    end
    local values = info.values
    local cells = math.max(0, values.footprint_x or 0) * math.max(0, values.footprint_z or 0)
    return (values.extracts_metal or 0) * cells * (map.surface_metal or 0)
end

function maker.steer(decision, scores, me)
    if not maker.ON or decision == nil or scores == nil or me == nil then
        return scores
    end
    local options = decision.options
    local any = false
    for at = 1, #scores do
        if scores[at] > -math.huge and is_maker(facts.info[options[at]]) then
            any = true
            break
        end
    end
    if not any then
        return scores
    end
    local money = econ.money(me)
    local surplus = money.e_income - money.e_drain
    local full = money.e_store > 0 and money.e_bank >= maker.SPARE_SHARE * money.e_store
    local map = facts.map
    local best_extractor = 0
    if map ~= nil and (map.surface_metal or 0) > 0 then
        for at = 1, #scores do
            local info = facts.info[options[at]]
            if scores[at] > -math.huge and info ~= nil and info.extractor and not info.mobile then
                best_extractor = math.max(best_extractor, bare_metal_of(options[at]))
            end
        end
    end
    local out = nil
    for at = 1, #scores do
        local info = facts.info[options[at]]
        if scores[at] > -math.huge and is_maker(info) then
            local reason = nil
            local placement = require("placement")
            local pressure = placement ~= nil and (placement.pressure_now or 0) or 0
            -- R43 round 10: the round 9 split in one mod won 64% with the rule off against 55% with it on; the
            -- store need not be full, only the energy over the drain must run the maker.
            if pressure >= maker.PRESSURE_OFF then
                reason = "slots"
            elseif surplus < info.values.energy_use or (maker.NEED_FULL and not full) then
                reason = "short"
            elseif best_extractor > 0 and best_extractor >= metal_of(options[at]) then
                reason = "outdone"
            end
            if reason ~= nil then
                if out == nil then
                    out = {}
                    for index = 1, #scores do
                        out[index] = scores[index]
                    end
                end
                out[at] = -math.huge
                maker.counts[reason] = maker.counts[reason] + 1
            end
        end
    end
    return out or scores
end

function maker.spare(me, info)
    if not maker.ON then
        return true
    end
    local money = econ.money(me)
    local full = money.e_store > 0 and money.e_bank >= maker.SPARE_SHARE * money.e_store
    return (full or not maker.NEED_FULL) and money.e_income - money.e_drain >= (info.values.energy_use or 0)
end

function maker.status()
    return string.format("makers short %d outdone %d slots %d", maker.counts.short, maker.counts.outdone,
        maker.counts.slots)
end

return maker
