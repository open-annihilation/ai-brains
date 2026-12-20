-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The seat's economy so far and its own build history, as the production
-- rows read them (`data/openings/decisions.py`, ECON_COLUMNS).
--
-- The stores, income, drain, store sizes, shortfalls and spending are
-- P07's estimate, made from the builds the seat started and finished: the
-- stores start at the starting resources, take in each finished unit's
-- output on this map (and its upkeep out), pay each build at its builder's
-- nominal rate, and count what an empty store could not pay. A replay seat
-- reads its player's stores only every few seconds and no spending at all,
-- so the estimate is what makes a replay seat and a live seat read the same
-- numbers. As in P07, a finished unit's output and storage stay in the
-- estimate when it dies: the archive's builds say nothing of deaths, and
-- the network learned from those rows.
--
-- The unit counts (plants, builders, generators, extractors, armed units)
-- and the work rates are the builds the seat finished, dead or alive, as
-- P07 counts them; the commander's work rate is counted from the start.
-- Builds in progress are counted as P07 counts them (econ.in_progress).

local facts = require("facts")

local econ = {}

local number_of = facts.number_of

-- P07's work rate for a build with no builder and no commander to take it
-- from (decisions.py DEFAULT_WORKER), and its starting resources when the
-- seat reads none.
local DEFAULT_WORKER = 100
local DEFAULT_START = 1000

-- How many of each type the seat started and finished, every build
-- started, the last build of the seat and of each builder, and each
-- builder's count of builds.
econ.started = {}
econ.finished = {}
econ.step = 0
econ.player_last = -1
econ.builder_last = {}
econ.builder_builds = {}

-- Units the seat started with. A replay seat's commander reads as
-- unfinished until its first full unit record, about tick 1,005, so these
-- count as finished from the start.
local start_units = {}
local commander_worker = nil
-- Builds started and not yet finished or lost, by unit id: what they spend
-- a tick at their builder's nominal rate, from when, and for how long.
local open = {}
-- Units whose output the estimate holds, by unit id, with their type.
local producing = {}

-- P07's estimate (decisions.py `integrate`).
local state = {
    ready = false,
    last = 0,
    e_bank = 0,
    m_bank = 0,
    e_cap = 0,
    m_cap = 0,
    rate_e = 0,
    rate_m = 0,
    drain = 0,
    maker_m = 0,
    maker_drain = 0,
    e_short = 0,
    m_short = 0,
    e_spent = 0,
    m_spent = 0,
}

function econ.is_start_unit(unit)
    return start_units[unit.id] == true
end

-- Whether a unit is finished, counting the units the seat started with.
function econ.is_finished(unit)
    return unit.finished == true or start_units[unit.id] == true
end

-- A unit's output enters the estimate (sign 1) or leaves it (sign -1).
local function produce(type_index, sign)
    local info = facts.info[type_index]
    if info == nil or facts.map == nil then
        return
    end
    local energy, _, _, metal = facts.output_here(type_index)
    local use = math.max(0, info.values.energy_use)
    state.rate_e = state.rate_e + sign * energy
    if info.maker then
        state.maker_m = state.maker_m + sign * metal
        state.maker_drain = state.maker_drain + sign * use
    else
        state.rate_m = state.rate_m + sign * metal
        state.drain = state.drain + sign * use
    end
    state.e_cap = state.e_cap + sign * info.values.energy_storage
    state.m_cap = state.m_cap + sign * info.values.metal_storage
end

local function maker_share()
    if state.maker_drain <= 0 or state.e_bank > 0 then
        return 1
    end
    return math.max(0, math.min(1, (state.rate_e - state.drain) / state.maker_drain))
end

-- What the open builds spend a tick at a tick.
local function spending_at(tick)
    local metal, energy = 0, 0
    for _, build in pairs(open) do
        if tick >= build.start and tick < build.start + build.nominal then
            metal = metal + build.rate_m
            energy = energy + build.rate_e
        end
    end
    return metal, energy
end

-- Brings the estimate to a tick, a stretch at a time between the nominal
-- ends of the open builds.
local function integrate(tick)
    if not state.ready or tick <= state.last then
        return
    end
    while state.last < tick do
        local stop = tick
        for _, build in pairs(open) do
            local ends = build.start + build.nominal
            if ends > state.last and ends < stop then
                stop = ends
            end
        end
        local ticks = stop - state.last
        local seconds = ticks / 30
        local share = maker_share()
        local spend_m, spend_e = spending_at(state.last)
        state.e_bank = state.e_bank + (state.rate_e - state.drain - state.maker_drain * share) * seconds - spend_e * ticks
        state.m_bank = state.m_bank + (state.rate_m + state.maker_m * share) * seconds - spend_m * ticks
        if state.e_bank < 0 then
            state.e_short = state.e_short - state.e_bank
            state.e_bank = 0
        end
        if state.m_bank < 0 then
            state.m_short = state.m_short - state.m_bank
            state.m_bank = 0
        end
        state.e_bank = math.min(state.e_bank, state.e_cap)
        state.m_bank = math.min(state.m_bank, state.m_cap)
        state.e_spent = state.e_spent + spend_e * ticks
        state.m_spent = state.m_spent + spend_m * ticks
        state.last = stop
    end
end

-- A unit the seat starts with: finished from the start, its output in the
-- estimate, and never a build.
function econ.add_start_unit(me, unit)
    integrate(me.tick or 0)
    start_units[unit.id] = true
    local info = facts.info[unit.type_index or 0]
    if info ~= nil and info.is_commander and commander_worker == nil then
        commander_worker = info.values.worker_time
    end
    if unit.type_index ~= nil and producing[unit.id] == nil then
        producing[unit.id] = unit.type_index
        produce(unit.type_index, 1)
    end
end

-- The seat's starting units and resources, on the first turn it owns a
-- unit. A replay seat reads no stores yet then, so it starts at 1,000, as
-- P07 does without the map's own numbers.
function econ.start(me, list, tick)
    local energy = number_of(me.energy)
    local metal = number_of(me.metal)
    state.e_bank = energy > 0 and energy or DEFAULT_START
    state.m_bank = metal > 0 and metal or DEFAULT_START
    state.e_cap = state.e_bank
    state.m_cap = state.m_bank
    state.last = tick
    state.ready = true
    for index = 1, #list do
        econ.add_start_unit(me, list[index])
    end
end

-- A build the seat started: its type, the new unit, and the builder (nil
-- when the seat could not tell). It spends its cost evenly over its build
-- time at the builder's work rate, as P07's estimate does: the commander's
-- rate when there is no builder, else 100.
-- Builds in progress, as P07 counts them (decisions.py, `player_decisions`):
-- a build counts, and spends, from its start until it finishes. One that
-- never finishes (its unit died unfinished) is abandoned: P07 stops it when
-- its builder starts another build or a later build takes its unit's slot,
-- so it keeps counting and spending until then; when its builder had
-- already moved on before the death, what it spent since is given back.
econ.in_progress = 0

local function end_abandoned(builder_id, slot)
    for id, build in pairs(open) do
        if build.abandoned and ((builder_id ~= nil and build.builder == builder_id) or (slot ~= nil and build.slot == slot)) then
            open[id] = nil
            econ.in_progress = econ.in_progress - 1
        end
    end
end

-- Before a build of the seat's is counted: the abandoned builds it ends stop
-- first, as P07 handles every stop at or before a build's start.
function econ.before_build(me, unit, builder)
    integrate(me.tick or 0)
    end_abandoned(builder ~= nil and builder.id or nil, unit.slot)
end

function econ.started_build(me, type_index, unit, builder)
    local tick = me.tick or 0
    integrate(tick)
    end_abandoned(builder ~= nil and builder.id or nil, unit.slot)
    econ.in_progress = econ.in_progress + 1
    if builder ~= nil then
        for _, build in pairs(open) do
            if build.builder == builder.id and build.moved == nil then
                build.moved = tick
            end
        end
    end
    econ.started[type_index] = (econ.started[type_index] or 0) + 1
    econ.step = econ.step + 1
    econ.player_last = type_index
    local work = 0
    if builder ~= nil then
        local builder_id = builder.id
        econ.builder_last[builder_id] = type_index
        econ.builder_builds[builder_id] = (econ.builder_builds[builder_id] or 0) + 1
        local builder_info = facts.info[builder.type_index or 0]
        if builder_info ~= nil then
            work = builder_info.values.worker_time
        end
    end
    if work <= 0 then
        work = commander_worker or 0
    end
    if work <= 0 then
        work = DEFAULT_WORKER
    end
    local info = facts.info[type_index]
    if info == nil then
        return
    end
    local nominal = math.max(1, info.values.build_time / work * 30)
    open[unit.id] = {
        type_index = type_index,
        start = tick,
        nominal = nominal,
        rate_m = info.cost_m / nominal,
        rate_e = info.cost_e / nominal,
        builder = builder ~= nil and builder.id or nil,
        slot = unit.slot,
    }
end

-- The finished builds counted as P07 counts them (decisions.py, `finish`),
-- kept as builds finish.
local built = {
    worker_power = 0,
    plant_power = 0,
    n_plants = 0,
    n_mobile_builders = 0,
    n_generators = 0,
    n_extractors = 0,
    n_armed_mobile = 0,
    armed_mobile_metal = 0,
    n_armed_static = 0,
}

local function count_finished(info)
    local values = info.values
    if info.is_builder and info.mobile and not info.is_commander then
        built.worker_power = built.worker_power + values.worker_time
        built.n_mobile_builders = built.n_mobile_builders + 1
    end
    if facts.is_plant(info) then
        built.plant_power = built.plant_power + values.worker_time
        built.n_plants = built.n_plants + 1
    end
    if info.generator then
        built.n_generators = built.n_generators + 1
    end
    if info.extractor then
        built.n_extractors = built.n_extractors + 1
    end
    if info.dps > 0 and info.mobile then
        built.n_armed_mobile = built.n_armed_mobile + 1
        built.armed_mobile_metal = built.armed_mobile_metal + info.cost_m
    elseif info.dps > 0 then
        built.n_armed_static = built.n_armed_static + 1
    end
end

econ.count_finished = count_finished

-- A build finished: what its nominal rate left of its cost is paid now
-- (P07's FINISH), and its output enters the estimate.
function econ.finished_build(me, unit)
    local build = open[unit.id]
    if build == nil then
        return
    end
    local tick = me.tick or 0
    integrate(tick)
    open[unit.id] = nil
    econ.in_progress = econ.in_progress - 1
    econ.finished[build.type_index] = (econ.finished[build.type_index] or 0) + 1
    local info = facts.info[build.type_index]
    local elapsed = math.max(0, tick - build.start)
    local rest_m = math.max(0, info.cost_m - build.rate_m * elapsed)
    local rest_e = math.max(0, info.cost_e - build.rate_e * elapsed)
    state.m_bank = state.m_bank - rest_m
    state.e_bank = state.e_bank - rest_e
    state.m_spent = state.m_spent + rest_m
    state.e_spent = state.e_spent + rest_e
    if state.m_bank < 0 then
        state.m_short = state.m_short - state.m_bank
        state.m_bank = 0
    end
    if state.e_bank < 0 then
        state.e_short = state.e_short - state.e_bank
        state.e_bank = 0
    end
    producing[unit.id] = build.type_index
    produce(build.type_index, 1)
    count_finished(info)
end

-- A unit of the seat's died: a build in progress stops spending there, as
-- P07 stops an abandoned build. A finished unit's output stays in the
-- estimate, except a starting unit's before the seat's first build: there
-- the playback is creating its commander again under a new id
-- (shadow.lua), and the new unit brings the output back.
function econ.destroyed(me, unit)
    local id = unit.id
    if start_units[id] and econ.step == 0 and producing[id] ~= nil then
        integrate(me.tick or 0)
        produce(producing[id], -1)
        producing[id] = nil
        return
    end
    local build = open[id]
    if build == nil or build.abandoned then
        return
    end
    local tick = me.tick or 0
    integrate(tick)
    if build.moved == nil then
        build.abandoned = true
        return
    end
    -- P07 stopped it when its builder moved on: give back what it spent
    -- since.
    local spent_until = math.min(tick, build.start + build.nominal)
    local extra = math.max(0, spent_until - math.max(build.moved, build.start))
    state.m_spent = state.m_spent - build.rate_m * extra
    state.e_spent = state.e_spent - build.rate_e * extra
    state.m_bank = math.min(state.m_cap, state.m_bank + build.rate_m * extra)
    state.e_bank = math.min(state.e_cap, state.e_bank + build.rate_e * extra)
    open[id] = nil
    econ.in_progress = econ.in_progress - 1
end

-- The estimate now, as the economy-so-far columns read it.
function econ.money(me)
    integrate(me.tick or 0)
    local share = maker_share()
    return {
        e_income = state.rate_e,
        e_drain = state.drain + state.maker_drain * share,
        m_income = state.rate_m + state.maker_m * share,
        e_bank = state.e_bank,
        m_bank = state.m_bank,
        e_store = state.e_cap,
        m_store = state.m_cap,
        e_short = state.e_short,
        m_short = state.m_short,
        e_spent = state.e_spent,
        m_spent = state.m_spent,
    }
end


-- R43 round 26 (decision 98): the seat's real stores, storage and income as the brain API gives them this
-- turn, each read from the estimate above where the API gives none. Rounds 22 to 26's economy rules read these:
-- the estimate drifts from the store by a third or more within ten minutes in one mod.
function econ.real(me)
    local money = econ.money(me)
    local function read(value, fallback)
        if value == nil then
            return fallback
        end
        return facts.number_of(value)
    end
    return {
        e_bank = read(me.energy, money.e_bank),
        m_bank = read(me.metal, money.m_bank),
        e_store = read(me.energy_storage, money.e_store),
        m_store = read(me.metal_storage, money.m_store),
        e_income = read(me.energy_produced, money.e_income),
        m_income = read(me.metal_produced, money.m_income),
        e_drain = money.e_drain,
        e_spent = money.e_spent,
        m_spent = money.m_spent,
    }
end

-- The counts the economy-so-far columns read, once a tick at most.
local tally_tick = -1
local tally = nil

function econ.tally(me)
    local tick = me.tick or 0
    if tally ~= nil and tally_tick == tick then
        return tally
    end
    local counts = {}
    for key, value in pairs(built) do
        counts[key] = value
    end
    counts.worker_power = counts.worker_power + (commander_worker or 0)
    counts.n_in_progress = econ.in_progress
    tally = counts
    tally_tick = tick
    return counts
end

return econ
