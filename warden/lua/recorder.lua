-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- What the brain writes with brain.record (README.md, "The record"). Every
-- line carries `kind`:
--
--   1  match       once, on the first turn the seat owns a unit: each
--                  type's static row (`catalog`), the map's columns, what
--                  the seat could not read, and the terrain grids;
--   2  production  every production decision: the options, their dynamic
--                  columns, the shared context, and the option taken;
--   3  state       every 300 ticks: the economy estimate, the economy as
--                  the seat reads it, the seat's own units, the enemy
--                  units it remembers and radar contacts; every 900 ticks
--                  the grids as well;
--   4  link        on a replay seat, when a build finishes: the unit that
--                  finished it, as the recording names it;
--   5  army        at level `record` on a match seat with networks, one
--                  army network run in
--                  army.RECORD_EVERY: the squad's three inputs as the
--                  network read them and what it chose (army.lua).
--
-- A production line holds the option types as rows of the match line's
-- catalog, so a row's static columns are written once per match.

local econ = require("econ")
local facts = require("facts")
local rows = require("rows")
local sight = require("sight")

local recorder = {}

recorder.on = false
recorder.decisions = 0
recorder.misses = 0
recorder.states = 0

recorder.STATE_ECONOMY = {
    "time",
    "e_bank",
    "m_bank",
    "e_store",
    "m_store",
    "e_income",
    "m_income",
    "e_spent",
    "m_spent",
    "e_short",
    "m_short",
    "units",
    "builds_started",
    "enemies_remembered",
    "contacts",
}
-- The economy the seat reads, beside the estimate in `economy`. Order is
-- stores, storage, income, demand and what was paid. A replay seat reads
-- what the engine gives it: until F23, spending stays 0 there.
recorder.ECONOMY_READ = {
    "e_bank",
    "m_bank",
    "e_store",
    "m_store",
    "e_income",
    "m_income",
    "e_requested",
    "m_requested",
    "e_spent",
    "m_spent",
}
recorder.OWN_FIELDS = {"x", "z", "health", "build", "type", "idle", "moving"}
recorder.ENEMY_FIELDS = {"x", "z", "health", "build", "type", "age"}
recorder.CONTACT_FIELDS = {"x", "z", "air"}
-- The seat's own units, the enemies it sees and its radar contacts are in
-- the unit sets above, so their grid layers are left out.
recorder.GRID_LAYERS = {"sight", "explored", "allies", "reclaim_metal", "reclaim_energy"}
recorder.GRID_SIZE = 16
-- The grids are the largest part of a state line: every third state.
recorder.GRID_EVERY = 900
recorder.TERRAIN_LAYERS = {"water", "height", "metal", "geo"}
recorder.TERRAIN_SIZE = 64
recorder.JOIN = {
    "builder_slot",
    "builder_type",
    "chosen_type",
    "created_slot",
    "builder_inferred",
    "source",
    "starts_known",
    "order_tick",
}
recorder.KNOWN = {"starts_known"}
recorder.LINK = {"created_slot", "builder_slot", "builder_type", "unit_type"}
-- 1 is not used (it was an opening book, which a brain no longer reads).
recorder.SOURCES = {network = 2, classic = 3, recorded = 4}

local number_of = facts.number_of

local function slog(value)
    if value > 0 then
        return math.log(1 + value)
    elseif value < 0 then
        return -math.log(1 - value)
    end
    return 0
end

local function clamp(value, low, high)
    if value < low then
        return low
    end
    if value > high then
        return high
    end
    return value
end

-- The movement class of the seat's commander, for a passability layer.
local function commander_class(me)
    local list = me:units()
    for index = 1, #list do
        local info = facts.info[list[index].type_index or 0]
        if info ~= nil and info.is_commander then
            local class = units[info.index].movementclass
            if type(class) == "string" and class ~= "" then
                for _, listed in ipairs(game.map:classes()) do
                    if string.upper(listed.name) == string.upper(class) then
                        return listed.name
                    end
                end
            end
        end
    end
    return nil
end

-- The catalog's values, laid out in `start` (where the allowance is large)
-- and finished on the first turn, when the menus are known.
local catalog_values = nil

local function lay_out_catalog()
    local types = facts.count
    local static_count = #rows.STATIC
    catalog_values = {}
    for row = 1, types do
        local static = rows.static_of(row)
        for column = 1, static_count do
            catalog_values[(column - 1) * types + row] = static[column]
        end
    end
end

-- In `start`: every type's static row, all but the menu columns.
function recorder.prepare()
    if recorder.on then
        lay_out_catalog()
    end
end

function recorder.match(me)
    if not recorder.on then
        return
    end
    local types = facts.count
    local static_count = #rows.STATIC
    if catalog_values == nil then
        lay_out_catalog()
    else
        for _, column in ipairs(rows.MENU_COLUMNS) do
            for row = 1, types do
                catalog_values[(column - 1) * types + row] = rows.static_of(row)[column]
            end
        end
    end
    local catalog = brain.tensor(catalog_values, {static_count, types, 1})
    catalog_values = nil
    local map_values = rows.map_values()
    local layers = {}
    for at, name in ipairs(recorder.TERRAIN_LAYERS) do
        layers[at] = name
    end
    local class = commander_class(me)
    if class ~= nil then
        layers[#layers + 1] = "passable:" .. class
    end
    local features = {
        kind = brain.tensor({1}),
        catalog = catalog,
        map = brain.tensor(map_values),
        known = brain.tensor({facts.map.starts_known and 1 or 0}),
    }
    local terrain = brain.grid(layers, recorder.TERRAIN_SIZE)
    if terrain ~= nil then
        features.terrain = terrain
    end
    brain.record({features = features, decision = -1})
end

-- One production decision. `source` is how the option was chosen;
-- `created` the unit started for it. In a match the decision's rows are
-- the order's, and `at_start` the same builder's rows when the build
-- started (written beside them); a replay seat has the start's only.
-- `steer` (a `record` seat drawing from the network) is each option's
-- steered score less the network's own (choice.lua).
function recorder.decision(decision, chosen_type, source, created, inferred, at_start, steer)
    if not recorder.on or decision == nil then
        return
    end
    local count = decision.count
    local option_types = {}
    for row = 1, count do
        option_types[row] = decision.options[row]
    end
    local row = rows.row_of(decision, chosen_type)
    if row < 0 then
        recorder.misses = recorder.misses + 1
    end
    local builder = decision.builder
    local join = {
        (builder.slot or 0) / 1024,
        decision.builder_type,
        chosen_type or 0,
        created ~= nil and (created.slot or 0) / 1024 or 0,
        inferred and 1 or 0,
        recorder.SOURCES[source] or 0,
        facts.map.starts_known and 1 or 0,
        (decision.tick or 0) / 1024,
    }
    local features = {
        kind = brain.tensor({2}),
        option_types = brain.tensor(option_types),
        options = brain.tensor(decision.dynamic, {#rows.DYNAMIC, count, 1}),
        context = brain.tensor(decision.context),
        join = brain.tensor(join),
    }
    if at_start ~= nil and at_start.count == count then
        features.options_start = brain.tensor(at_start.dynamic, {#rows.DYNAMIC, count, 1})
        features.context_start = brain.tensor(at_start.context)
    end
    if steer ~= nil and #steer == count then
        features.steer = brain.tensor(steer)
    end
    brain.record({features = features, decision = row})
    recorder.decisions = recorder.decisions + 1
end

-- The unit that finished a build, as a replay seat's recording names it.
function recorder.link(unit, builder)
    if not recorder.on then
        return
    end
    brain.record({
        features = {
            kind = brain.tensor({4}),
            link = brain.tensor({
                (unit.slot or 0) / 1024,
                (builder.slot or 0) / 1024,
                builder.type_index or 0,
                unit.type_index or 0,
            }),
        },
        decision = -1,
    })
end

local function economy_values(me, contacts)
    local money = econ.money(me)
    local values = {
        time = (me.tick or 0) / 30,
        e_bank = money.e_bank,
        m_bank = money.m_bank,
        e_store = money.e_store,
        m_store = money.m_store,
        e_income = money.e_income,
        m_income = money.m_income,
        e_spent = money.e_spent,
        m_spent = money.m_spent,
        e_short = money.e_short,
        m_short = money.m_short,
        units = me:unit_count(),
        builds_started = econ.step,
        enemies_remembered = sight.count(),
        contacts = contacts,
    }
    local out = {}
    for at, name in ipairs(recorder.STATE_ECONOMY) do
        out[at] = slog(values[name])
    end
    return out
end

-- Stores, storage, income, demand and spending, as the brain API gives
-- them on this turn. Nil fields (an engine before 0.8.7 has no spending)
-- read 0. On a replay seat the same fields are what playback has filled:
-- until F23, spending stays 0 and the stores are sampled.
local function economy_read_values(me)
    local values = {
        e_bank = number_of(me.energy),
        m_bank = number_of(me.metal),
        e_store = number_of(me.energy_storage),
        m_store = number_of(me.metal_storage),
        e_income = number_of(me.energy_produced),
        m_income = number_of(me.metal_produced),
        e_requested = number_of(me.energy_requested),
        m_requested = number_of(me.metal_requested),
        e_spent = number_of(me.energy_spent),
        m_spent = number_of(me.metal_spent),
    }
    local out = {}
    for at, name in ipairs(recorder.ECONOMY_READ) do
        out[at] = slog(values[name])
    end
    return out
end

local function enemy_tensor(tick)
    local list = sight.sorted()
    local count = clamp(#list, 1, 1024)
    local fields = #recorder.ENEMY_FIELDS
    local values = {}
    for at = 1, fields * count do
        values[at] = 0
    end
    for row = 1, math.min(#list, count) do
        local entry = list[row]
        local age = (tick - entry.tick) / 1800
        local numbers = {
            entry.x,
            entry.z,
            entry.health,
            entry.build,
            entry.type,
            clamp(age, 0, 30000),
        }
        for column = 1, fields do
            values[(column - 1) * count + row] = numbers[column]
        end
    end
    return brain.tensor(values, {fields, count, 1})
end

-- A replay seat's unit set reads `build` 0 for its starting commander
-- until the recording's first full unit record (about tick 1,000; engine
-- ticket F23), where a live seat reads 1. Its starting units' rows are
-- written as built.
local BUILD_FIELD = 0
for at, name in ipairs(recorder.OWN_FIELDS) do
    if name == "build" then
        BUILD_FIELD = at
    end
end

local function starting_units_built(set, handles, limit)
    local rows_to_fix = nil
    for row = 1, #handles do
        local handle = handles[row]
        if handle and econ.is_start_unit(handle)
            and set:get((BUILD_FIELD - 1) * limit + row):raw() < 65536 then
            rows_to_fix = rows_to_fix or {}
            rows_to_fix[#rows_to_fix + 1] = row
        end
    end
    if rows_to_fix == nil then
        return set
    end
    local values = set:totable()
    local numbers = {}
    for at = 1, #values do
        numbers[at] = values[at]:raw() / 65536
    end
    for _, row in ipairs(rows_to_fix) do
        numbers[(BUILD_FIELD - 1) * limit + row] = 1
    end
    return brain.tensor(numbers, {#recorder.OWN_FIELDS, limit, 1})
end

-- The state line's `economy` and `economy_read`, for the army network
-- (army.lua), which reads them as the record holds them.
function recorder.economy_values(me, _tick)
    local radar = me.radar
    return economy_values(me, type(radar) == "table" and #radar or 0)
end

recorder.economy_read_values = function(me)
    return economy_read_values(me)
end

function recorder.state(me, tick)
    if not recorder.on then
        return
    end
    local radar = me.radar
    local contact_count = type(radar) == "table" and #radar or 0
    local own_count = clamp(me:unit_count(), 1, 1024)
    local own, own_handles = brain.unit_set({who = "own", fields = recorder.OWN_FIELDS, limit = own_count})
    if own ~= nil and me.replay == true then
        own = starting_units_built(own, own_handles, own_count)
    end
    local contacts = brain.unit_set({
        who = "contacts",
        fields = recorder.CONTACT_FIELDS,
        limit = clamp(contact_count, 1, 256),
    })
    local features = {
        kind = brain.tensor({3}),
        economy = brain.tensor(economy_values(me, contact_count)),
        economy_read = brain.tensor(economy_read_values(me)),
        enemies = enemy_tensor(tick),
    }
    if own ~= nil then
        features.own = own
    end
    if contacts ~= nil then
        features.contacts = contacts
    end
    if tick % recorder.GRID_EVERY == 0 then
        local grid = brain.grid(recorder.GRID_LAYERS, recorder.GRID_SIZE)
        if grid ~= nil then
            features.grid = grid
        end
    end
    brain.record({features = features, decision = -1})
    recorder.states = recorder.states + 1
end

return recorder
