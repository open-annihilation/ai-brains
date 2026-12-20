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
-- R43 round 22 (decision 94): no power plant while the energy store is full. In one mod a power plant costs as
-- much metal as an extractor, and the production network, trained where power is cheap, drew one after another
-- with the store full and income to spare, starving the seat of metal. While the store is at least
-- POWER_FULL_SHARE full and income covers the drain, a power plant (facts.info generator) is left out of the
-- draw, unless nothing else would be left. Measurement switch: false plays as round 21 did.
maker.POWER_FULL_ON = true
maker.POWER_FULL_SHARE = 0.9
-- R43 round 23 (decision 95): no store while its store has room. A building that only stores energy or
-- metal is left out while each store it adds to is under STORE_ROOM_SHARE full, unless nothing else would be
-- left. One mod's commander drew four energy stores in its first two minutes, a third of its metal, with the
-- store a quarter full. Measurement switch: false plays as round 22 did.
maker.STORE_ROOM_ON = true
maker.STORE_ROOM_SHARE = 0.9
-- R43 round 25 (decision 97): extractors while metal is short. While the metal store is under
-- METAL_SHORT_SHARE full and the energy store at least METAL_SHORT_ENERGY full, an extractor option gains
-- METAL_SHORT_BONUS in the draw. In one mod an extractor is the only way to make metal, and the seat sat with an
-- empty metal store and a full energy store from minute three to minute twelve, six extractors against the
-- computer players' ten. 0 turns it off (round 24's play).
maker.METAL_SHORT_SHARE = 0.25
maker.METAL_SHORT_ENERGY = 0.8
maker.METAL_SHORT_BONUS = math.log(6)
-- R43 round 26 (decision 98): power for the metal. The power rule's drain counts what building takes: a power
-- plant is held only while income covers the standing drain and the metal income spent at the energy per metal
-- of the seat's last NEED_WINDOW ticks of building. One mod's seat held its power with the store full and 82
-- energy a second against a standing drain near none, then spent 216 a second as its extractors came in and sat
-- on an empty energy store for six minutes. false plays as round 25 did.
maker.POWER_NEED_ON = true
maker.NEED_WINDOW = 1800
-- R43 round 26 (decision 98): power while energy is short. While the energy store is under ENERGY_SHORT_SHARE
-- full and the metal store at least ENERGY_SHORT_METAL full, a power plant gains ENERGY_SHORT_BONUS in the draw
-- (round 25's extractor rule, the other way round). 0 turns it off.
maker.ENERGY_SHORT_SHARE = 0.25
maker.ENERGY_SHORT_METAL = 0.25
maker.ENERGY_SHORT_BONUS = math.log(6)
-- R43 round 26 (decision 98): nothing energy-dear while energy is short. While the energy store is under
-- ENERGY_SHORT_SHARE full, an option whose energy is more than ENERGY_DEAR_SECONDS of energy income is left out,
-- unless nothing else would be left. One mod's second-tier aircraft cost sixteen to twenty-four times their
-- metal in energy, and the seat drew gunships and fighters on 50 energy a second with an empty store for ten
-- minutes. 0 turns it off.
maker.ENERGY_DEAR_SECONDS = 60
maker.counts = {short = 0, outdone = 0, slots = 0, power = 0, store = 0, lifted = 0, need = 0, powered = 0,
    dear = 0}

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

-- The energy the seat's building took for each metal over the last NEED_WINDOW ticks (round 26): samples of
-- what it has spent, one every NEED_WINDOW / 4 ticks, the oldest within the window against now.
local spent_samples = {}

local function energy_per_metal(me, money)
    local tick = me.tick or 0
    local last = spent_samples[#spent_samples]
    if last == nil or tick - last.tick >= maker.NEED_WINDOW // 4 then
        spent_samples[#spent_samples + 1] = {tick = tick, e = money.e_spent, m = money.m_spent}
    end
    while #spent_samples > 1 and tick - spent_samples[2].tick >= maker.NEED_WINDOW do
        table.remove(spent_samples, 1)
    end
    local first = spent_samples[1]
    local metal = money.m_spent - first.m
    if metal <= 0 then
        return 0
    end
    return math.max(0, money.e_spent - first.e) / metal
end

-- The power rule (POWER_FULL_ON): `scores` with every power plant left out while the store is full and
-- income covers the drain, or `scores` itself. Under POWER_NEED_ON the drain counts building's.
local function hold_power(decision, scores, me)
    if not maker.POWER_FULL_ON then
        return scores
    end
    local money = econ.real(me)
    local drain = money.e_drain
    if maker.POWER_NEED_ON then
        drain = drain + money.m_income * energy_per_metal(me, money)
    end
    if money.e_store <= 0 or money.e_bank < maker.POWER_FULL_SHARE * money.e_store
        or money.e_income < drain then
        if maker.POWER_NEED_ON and money.e_income >= money.e_drain and money.e_store > 0
            and money.e_bank >= maker.POWER_FULL_SHARE * money.e_store then
            maker.counts.need = maker.counts.need + 1
        end
        return scores
    end
    local options = decision.options
    local held = nil
    local kept = false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local info = facts.info[options[at]]
            if info ~= nil and info.generator and not info.mobile then
                held = held or {}
                held[at] = true
            else
                kept = true
            end
        end
    end
    if held == nil or not kept then
        return scores
    end
    local out = {}
    for at = 1, #scores do
        out[at] = held[at] and -math.huge or scores[at]
    end
    maker.counts.power = maker.counts.power + 1
    return out
end

-- A building that only stores: no weapon, builds nothing, makes or extracts nothing, does not move.
local function store_only(info)
    if info == nil or info.mobile or info.is_builder or info.generator or info.extractor or info.maker
        or (info.dps or 0) > 0 then
        return false
    end
    local values = info.values
    return (values.energy_storage or 0) > 0 or (values.metal_storage or 0) > 0
end

-- The store rule (STORE_ROOM_ON): `scores` with every store left out while the stores it adds to have room.
local function hold_stores(decision, scores, me)
    if not maker.STORE_ROOM_ON then
        return scores
    end
    local money = econ.real(me)
    local energy_room = money.e_store > 0 and money.e_bank < maker.STORE_ROOM_SHARE * money.e_store
    local metal_room = money.m_store > 0 and money.m_bank < maker.STORE_ROOM_SHARE * money.m_store
    local options = decision.options
    local held = nil
    local kept = false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local info = facts.info[options[at]]
            local values = info ~= nil and info.values or nil
            if store_only(info) and ((values.energy_storage or 0) <= 0 or energy_room)
                and ((values.metal_storage or 0) <= 0 or metal_room) then
                held = held or {}
                held[at] = true
            else
                kept = true
            end
        end
    end
    if held == nil or not kept then
        return scores
    end
    local out = {}
    for at = 1, #scores do
        out[at] = held[at] and -math.huge or scores[at]
    end
    maker.counts.store = maker.counts.store + 1
    return out
end

-- The extractor rule (METAL_SHORT_BONUS): `scores` with every extractor lifted while metal is short and energy
-- is not, or `scores` itself.
local function lift_extractors(decision, scores, me)
    if maker.METAL_SHORT_BONUS <= 0 then
        return scores
    end
    local money = econ.real(me)
    if money.m_store <= 0 or money.e_store <= 0 or money.m_bank >= maker.METAL_SHORT_SHARE * money.m_store
        or money.e_bank < maker.METAL_SHORT_ENERGY * money.e_store then
        return scores
    end
    local options = decision.options
    local out = nil
    for at = 1, #scores do
        local info = facts.info[options[at]]
        if scores[at] > -math.huge and info ~= nil and info.extractor and not info.mobile then
            out = out or {table.unpack(scores)}
            out[at] = scores[at] + maker.METAL_SHORT_BONUS
        end
    end
    if out == nil then
        return scores
    end
    maker.counts.lifted = maker.counts.lifted + 1
    return out
end

-- The energy rule (ENERGY_SHORT_BONUS): `scores` with every power plant lifted while energy is short and metal
-- is not, or `scores` itself.
local function lift_power(decision, scores, me)
    if maker.ENERGY_SHORT_BONUS <= 0 then
        return scores
    end
    local money = econ.real(me)
    if money.m_store <= 0 or money.e_store <= 0 or money.e_bank >= maker.ENERGY_SHORT_SHARE * money.e_store
        or money.m_bank < maker.ENERGY_SHORT_METAL * money.m_store then
        return scores
    end
    local options = decision.options
    local out = nil
    for at = 1, #scores do
        local info = facts.info[options[at]]
        if scores[at] > -math.huge and info ~= nil and info.generator and not info.mobile then
            out = out or {table.unpack(scores)}
            out[at] = scores[at] + maker.ENERGY_SHORT_BONUS
        end
    end
    if out == nil then
        return scores
    end
    maker.counts.powered = maker.counts.powered + 1
    return out
end

-- The energy-dear rule (ENERGY_DEAR_SECONDS): `scores` with every option that costs more than that much energy
-- income left out while energy is short, or `scores` itself.
local function hold_dear(decision, scores, me)
    if maker.ENERGY_DEAR_SECONDS <= 0 then
        return scores
    end
    local money = econ.real(me)
    if money.e_store <= 0 or money.e_bank >= maker.ENERGY_SHORT_SHARE * money.e_store then
        return scores
    end
    local limit = maker.ENERGY_DEAR_SECONDS * math.max(0, money.e_income)
    local options = decision.options
    local held = nil
    local kept = false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local info = facts.info[options[at]]
            if info ~= nil and (info.cost_e or 0) > limit then
                held = held or {}
                held[at] = true
            else
                kept = true
            end
        end
    end
    if held == nil or not kept then
        return scores
    end
    local out = {}
    for at = 1, #scores do
        out[at] = held[at] and -math.huge or scores[at]
    end
    maker.counts.dear = maker.counts.dear + 1
    return out
end

function maker.steer(decision, scores, me)
    if decision == nil or scores == nil or me == nil then
        return scores
    end
    scores = hold_dear(decision, scores, me)
    scores = hold_power(decision, scores, me)
    scores = hold_stores(decision, scores, me)
    scores = lift_extractors(decision, scores, me)
    scores = lift_power(decision, scores, me)
    if not maker.ON then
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
    return string.format(
        "makers short %d outdone %d slots %d power held %d need %d stores held %d extractors lifted %d power lifted %d dear %d",
        maker.counts.short, maker.counts.outdone, maker.counts.slots, maker.counts.power, maker.counts.need,
        maker.counts.store, maker.counts.lifted, maker.counts.powered, maker.counts.dear)
end

return maker
