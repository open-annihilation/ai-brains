-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The production network's rows: one row per option on the builder's
-- players' menu (game.build_menu), every value a number. The columns are
-- P07's (`data/openings/scorer.py`, `columns_of`), in P07's order, built by
-- one function per P07 column group so a group can be added or matched on
-- its own:
--
--   option numbers        unit.*        the option's own numbers (facts.lua)
--   option categories     cat.*         category words (none yet)
--   option value here     here.*, time.*
--   option damage         unit.dps, unit.dps_per_metal
--   start site            site.fit, map.start_water, map.site_known
--   option history        own.*
--   builder               builder.*
--   map wind and tide     map.wind_*, map.tidal
--   map metal             map.metal_*, map.patch_*, ...
--   map size, water and starts
--   seats and time        econ.seats, econ.time, econ.step
--   economy so far        the other econ.*
--   routes                route.* (D15's helper, decision 40): per option,
--                         whether its family reaches the nearest enemy
--                         start; per seat, the class, the reach of each
--                         family, the route ratios, the water on the land
--                         route and the two harbour distances
--
-- No column names a unit, a mod or a version, and no column is an index:
-- a type enters only through its numbers. A value is P07's input before
-- standardising: binary columns as 0 or 1, every other column as the
-- signed log sign(x) * log(1 + |x|) of its raw value.

local econ = require("econ")
local facts = require("facts")
local routes = require("routes")

local rows = {}

local number_of = facts.number_of

-- Category words the option categories group sets, one bit each: the 91
-- words P05's rules keep over every package (`data/openings/unittable.py`,
-- `category_vocabulary`), in that order. They are type tags from the
-- units' Category lines; none names a unit, a mod or a version (a test
-- checks it), and a word a mod does not use is simply never set.
rows.CATEGORY_WORDS = {
    "air", "aircons", "airfac", "antisub", "arm", "big", "bigcon", "bldg", "bomb", "building",
    "cons", "constr", "core", "ctrl_b", "ctrl_e", "ctrl_f", "ctrl_g", "ctrl_h", "ctrl_j",
    "ctrl_k", "ctrl_l", "ctrl_m", "ctrl_n", "ctrl_o", "ctrl_p", "ctrl_q", "ctrl_r", "ctrl_t",
    "ctrl_u", "ctrl_v", "ctrl_w", "ctrl_x", "ctrl_y", "defensive", "directional", "energy",
    "extractor", "factory", "fat", "flm", "hover", "jam", "kamikaze", "kbot", "kbotcons",
    "kbotfac", "lab", "lev0", "lev1", "lev2", "lev3", "lev4", "lev5", "level1", "level2",
    "level3", "lrg", "metal", "mine", "mob", "nair", "nexp", "nf", "ng", "nlnd", "nnuk",
    "notair", "notsub", "noweapon", "nshp", "nstn", "nsub", "paral", "plant", "rad", "ship",
    "shipfac", "sonar", "special", "storage", "strategic", "sub", "tank", "torp", "tport",
    "underwater", "vehcons", "vehfac", "vehicle", "vtol", "weapon",
}

local DYNAMIC = {
    "here.energy",
    "here.wind",
    "here.tide",
    "here.metal",
    "here.energy_per_metal",
    "here.energy_per_energy",
    "here.metal_per_metal",
    "here.metal_per_energy",
    "here.energy_gain",
    "here.metal_gain",
    "time.build",
    "time.afford_metal",
    "time.afford_energy",
    "time.ready",
    "unit.dps",
    "unit.dps_per_metal",
    "site.fit",
    "own.started",
    "own.finished",
    "own.share",
    "own.same_as_builder_last",
    "own.same_as_player_last",
    "route.reaches",
}
local BUILDER = {
    "builder.worker_time",
    "builder.bmcode",
    "builder.canfly",
    "builder.canhover",
    "builder.commander",
    "builder.builds_count",
    "builder.build_cost_metal",
}
local MAP = {
    "map.wind_min",
    "map.wind_max",
    "map.wind_mean",
    "map.tidal",
    "map.gravity",
    "map.water_share",
    "map.map_area",
    "map.lava",
    "map.water_damage",
    "map.metal_patches",
    "map.metal_total",
    "map.patch_median",
    "map.patch_max",
    "map.surface_metal",
    "map.no_patches",
    "map.start_mean",
    "map.start_min",
    "map.metal_dist_mean",
    "map.metal_dist_min",
    "map.nearest_other_start",
    "map.start_metal",
    "map.start_energy",
    "map.start_water",
    "map.site_known",
}
local ECON = {
    "econ.seats",
    "econ.time",
    "econ.step",
    "econ.e_income",
    "econ.e_drain",
    "econ.m_income",
    "econ.e_bank",
    "econ.m_bank",
    "econ.e_store",
    "econ.m_store",
    "econ.e_short",
    "econ.m_short",
    "econ.e_spent",
    "econ.m_spent",
    "econ.worker_power",
    "econ.plant_power",
    "econ.n_plants",
    "econ.n_mobile_builders",
    "econ.n_generators",
    "econ.n_extractors",
    "econ.n_armed_mobile",
    "econ.armed_mobile_metal",
    "econ.n_armed_static",
    "econ.n_in_progress",
    "econ.builder_builds",
}
-- The seat's routes to its nearest enemy start (`group_routes`).
local ROUTE = {
    "route.known",
    "route.class_land",
    "route.class_islands",
    "route.class_sea",
    "route.class_steep",
    "route.class_air",
    "route.land",
    "route.steep",
    "route.hover",
    "route.amphibious",
    "route.sea_shared",
    "route.land_ratio",
    "route.sea_ratio",
    "route.water",
    "route.harbour",
    "route.harbour_found",
    "route.enemy_harbour",
    "route.enemy_harbour_found",
    "route.harbours_close",
}
-- Both harbours within this many cells, on one body, set `route.harbours_close`:
-- the second step in what players spent on armed ships by harbour distance
-- (40% of their metal within 14 cells, 22% at 15 to 24; the first step, any
-- harbour within the 48-cell search against none, is `route.sea_shared`;
-- `data/openings/README.md`, "Water maps"). The trainer takes the same
-- number (`wholetrain.py --cut`).
rows.HARBOUR_CUT = 14
-- A harbour past the 48-cell search reads as this distance, its bit 0.
rows.NO_HARBOUR = 64

local function static_columns()
    local names = {}
    for _, key in ipairs(facts.UNIT_KEYS) do
        names[#names + 1] = "unit." .. key
    end
    for _, slot in ipairs(facts.WEAPON_SLOTS) do
        for _, key in ipairs(facts.WEAPON_KEYS) do
            names[#names + 1] = "unit." .. slot .. "_" .. key
        end
    end
    for _, word in ipairs(rows.CATEGORY_WORDS) do
        names[#names + 1] = "cat." .. word
    end
    -- R43's weapon facts (data/openings/r43rows.py, WEAPON_COLUMNS).
    for _, key in ipairs(facts.WEAPON_FLAGS) do
        names[#names + 1] = "weapon." .. key
    end
    for _, role in ipairs(facts.TARGET_ROLES) do
        names[#names + 1] = "weapon.dps_" .. role
    end
    return names
end

-- R43's forces (r43rows.py, FORCE_COLUMNS): the enemy's and the seat's own
-- finished units in the roles army, air, ship and defence, and the mean
-- metal of a unit of each fighting role.
local FORCE_ROLES = {"army", "air", "ship", "defence"}
local FIGHTING = {"army", "air", "ship"}
local FORCE = {}
for _, side in ipairs({"enemy", "own"}) do
    for _, role in ipairs(FORCE_ROLES) do
        FORCE[#FORCE + 1] = "force." .. side .. "_" .. role
    end
    for _, role in ipairs(FIGHTING) do
        FORCE[#FORCE + 1] = "force." .. side .. "_" .. role .. "_metal"
    end
end
rows.FORCE = FORCE

-- The three parts of a row, and every column in order.
rows.STATIC = static_columns()
rows.DYNAMIC = DYNAMIC
rows.CONTEXT = {}
for _, part in ipairs({BUILDER, MAP, ECON, ROUTE, FORCE}) do
    for _, name in ipairs(part) do
        rows.CONTEXT[#rows.CONTEXT + 1] = name
    end
end
rows.COLUMNS = {}
for _, part in ipairs({rows.STATIC, rows.DYNAMIC, rows.CONTEXT}) do
    for _, name in ipairs(part) do
        rows.COLUMNS[#rows.COLUMNS + 1] = name
    end
end

-- P07's binary columns (scorer.BINARY_NAMES and BINARY_PREFIXES): kept
-- as 0 or 1. Every other column is signed-log scaled.
local BINARY = {
    ["unit.builder"] = true,
    ["unit.canmove"] = true,
    ["unit.canfly"] = true,
    ["unit.canhover"] = true,
    ["unit.commander"] = true,
    ["unit.candgun"] = true,
    ["unit.downloadable"] = true,
    ["builder.canfly"] = true,
    ["builder.canhover"] = true,
    ["builder.commander"] = true,
    ["map.lava"] = true,
    ["map.water_damage"] = true,
    ["map.no_patches"] = true,
    ["map.site_known"] = true,
    ["own.same_as_builder_last"] = true,
    ["own.same_as_player_last"] = true,
    ["route.reaches"] = true,
    ["route.known"] = true,
    ["route.class_land"] = true,
    ["route.class_islands"] = true,
    ["route.class_sea"] = true,
    ["route.class_steep"] = true,
    ["route.class_air"] = true,
    ["route.land"] = true,
    ["route.steep"] = true,
    ["route.hover"] = true,
    ["route.amphibious"] = true,
    ["route.sea_shared"] = true,
    ["route.harbour_found"] = true,
    ["route.enemy_harbour_found"] = true,
    ["route.harbours_close"] = true,
}

for _, key in ipairs(facts.WEAPON_FLAGS) do
    BINARY["weapon." .. key] = true
end

function rows.binary(name)
    return BINARY[name] == true or string.sub(name, 1, 4) == "cat."
end

local function slog(value)
    if value > 0 then
        return math.log(1 + value)
    elseif value < 0 then
        return -math.log(1 - value)
    end
    return 0
end

local function scaled(name, value)
    if rows.binary(name) then
        return value ~= 0 and 1 or 0
    end
    return slog(value)
end

-- The column groups, in P07's names. Each returns name -> raw value.

local function group_option_numbers(type_index)
    local out = {}
    local numbers = facts.unit_numbers(type_index)
    for at = 1, #numbers do
        out[rows.STATIC[at]] = numbers[at]
    end
    return out
end

local function group_option_categories(type_index)
    local out = {}
    local held = facts.info[type_index].words
    for _, word in ipairs(rows.CATEGORY_WORDS) do
        out["cat." .. word] = held[word] and 1 or 0
    end
    return out
end

local function group_option_weapons(type_index)
    local out = {}
    local values = facts.weapon_facts(type_index)
    local at = 0
    for _, key in ipairs(facts.WEAPON_FLAGS) do
        at = at + 1
        out["weapon." .. key] = values[at]
    end
    for _, role in ipairs(facts.TARGET_ROLES) do
        at = at + 1
        out["weapon.dps_" .. role] = values[at]
    end
    return out
end

-- The enemy picture plan.lua made last (every 300 ticks): its counts by
-- role (projected when the enemy network is on, else seen) and its
-- remembered fighting units' mean metal.
local enemy_picture = nil

function rows.set_enemy_picture(picture)
    enemy_picture = picture
end

local function group_forces(me)
    local enemy = require("enemy")
    local out = {}
    local counts = enemy_picture ~= nil and enemy_picture.counts or nil
    local means = enemy_picture ~= nil and enemy_picture.mean_metal or nil
    for _, role in ipairs(FORCE_ROLES) do
        local at = enemy.ROLE_INDEX[role]
        out["force.enemy_" .. role] = counts ~= nil and math.max(0, counts[at] or 0) or 0
    end
    for _, role in ipairs(FIGHTING) do
        out["force.enemy_" .. role .. "_metal"] = means ~= nil and (means[role] or 0) or 0
    end
    local own, metal = {}, {}
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        if econ.is_finished(unit) then
            local role = enemy.role_of(unit.type_index or 0)
            if role ~= nil then
                own[role] = (own[role] or 0) + 1
                metal[role] = (metal[role] or 0) + math.max(0, facts.info[unit.type_index].cost_m)
            end
        end
    end
    for _, role in ipairs(FORCE_ROLES) do
        out["force.own_" .. role] = own[role] or 0
    end
    for _, role in ipairs(FIGHTING) do
        out["force.own_" .. role .. "_metal"] = (own[role] or 0) > 0 and metal[role] / own[role] or 0
    end
    return out
end

local function group_value_here(type_index, builder_info, money)
    local info = facts.info[type_index]
    local energy, wind, tide, metal = facts.output_here(type_index)
    local cost_m = info.cost_m
    local cost_e = info.cost_e
    local m_income = math.max(0.1, money.m_income)
    local e_net = math.max(0.1, money.e_income - money.e_drain)
    local build = info.values.build_time / math.max(1, builder_info.values.worker_time)
    local afford_m = math.max(0, cost_m - money.m_bank) / m_income
    local afford_e = math.max(0, cost_e - money.e_bank) / e_net
    return {
        ["here.energy"] = energy,
        ["here.wind"] = wind,
        ["here.tide"] = tide,
        ["here.metal"] = metal,
        ["here.energy_per_metal"] = energy / math.max(1, cost_m),
        ["here.energy_per_energy"] = energy / math.max(1, cost_e),
        ["here.metal_per_metal"] = metal / math.max(1, cost_m),
        ["here.metal_per_energy"] = metal / math.max(1, cost_e),
        ["here.energy_gain"] = energy / (money.e_income + 1),
        ["here.metal_gain"] = metal / m_income,
        ["time.build"] = build,
        ["time.afford_metal"] = afford_m,
        ["time.afford_energy"] = afford_e,
        ["time.ready"] = math.max(build, afford_m, afford_e),
    }
end

local function group_option_damage(type_index)
    local info = facts.info[type_index]
    return {
        ["unit.dps"] = info.dps,
        ["unit.dps_per_metal"] = info.dps / math.max(1, info.cost_m),
    }
end

local function group_start_site_option(type_index)
    return {["site.fit"] = facts.site_fit(type_index)}
end

local function group_start_site_map()
    local map = facts.map
    return {
        ["map.start_water"] = map.start_water,
        ["map.site_known"] = map.site_known and 1 or 0,
    }
end

-- The route helper's answer for this seat (routes.lua, run from match
-- start by brain.lua), or nil until it is ready. A seat whose enemy start
-- is unknown gets `known` 0 and every route column 0.
rows.route_answer = nil

function rows.set_routes(answer)
    rows.route_answer = answer
end

-- A network pick waits for the routes this long at most (brain.lua starts
-- the helper at match start); past it, or when the helper is not running,
-- the rows read the routes as unknown.
rows.ROUTE_WAIT_TICKS = 150
rows.routes_running = false

function rows.routes_settled(tick)
    return rows.route_answer ~= nil or not rows.routes_running or (tick or 0) >= rows.ROUTE_WAIT_TICKS
end

-- Each type's own family from its movement numbers (routes.family_of),
-- air for a type that flies and moves, none for a building.
local family_cache = {}

local function option_family(type_index)
    local cached = family_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local values = facts.info[type_index].values
    local family = "none"
    if values.canmove ~= 0 then
        if values.canfly ~= 0 then
            family = "air"
        else
            family = routes.family_of(values) or "none"
        end
    end
    family_cache[type_index] = family
    return family
end
rows.option_family = option_family

local function known_answer()
    local answer = rows.route_answer
    if answer == nil or answer.known ~= 1 then
        return nil
    end
    return answer
end

local function option_reaches(type_index)
    local answer = known_answer()
    if answer == nil then
        return 0
    end
    local family = option_family(type_index)
    if family == "air" then
        return 1
    elseif family == "ship" then
        return answer.sea_shared or 0
    elseif family == "land" or family == "steep" or family == "hover" or family == "amphibious" then
        return (answer.reach or {})[family] or 0
    end
    return 0
end

rows.option_reaches = option_reaches

local function group_option_routes(type_index)
    return {["route.reaches"] = option_reaches(type_index)}
end

local function group_routes()
    local out = {}
    for _, name in ipairs(ROUTE) do
        out[name] = 0
    end
    local answer = known_answer()
    if answer == nil then
        return out
    end
    local class = answer.class
    if class == "land-sea" then
        -- The harbour distances carry the water (D15 review 3).
        class = "land"
    end
    local reach = answer.reach or {}
    local harbour = answer.harbour or -1
    local enemy = answer.enemy_harbour or -1
    local shared = answer.sea_shared or 0
    out["route.known"] = 1
    if out["route.class_" .. tostring(class)] ~= nil then
        out["route.class_" .. tostring(class)] = 1
    end
    out["route.land"] = reach.land or 0
    out["route.steep"] = reach.steep or 0
    out["route.hover"] = reach.hover or 0
    out["route.amphibious"] = reach.amphibious or 0
    out["route.sea_shared"] = shared
    out["route.land_ratio"] = answer.land_ratio or 0
    out["route.sea_ratio"] = answer.sea_ratio or 0
    out["route.water"] = answer.water or 0
    out["route.harbour"] = harbour >= 0 and harbour or rows.NO_HARBOUR
    out["route.harbour_found"] = harbour >= 0 and 1 or 0
    out["route.enemy_harbour"] = enemy >= 0 and enemy or rows.NO_HARBOUR
    out["route.enemy_harbour_found"] = enemy >= 0 and 1 or 0
    local near = shared == 1 and harbour >= 0 and enemy >= 0 and harbour <= rows.HARBOUR_CUT and enemy <= rows.HARBOUR_CUT
    out["route.harbours_close"] = near and 1 or 0
    return out
end

-- The seat's route columns, scaled as a row's (binary or signed log), in
-- ROUTE's order: the strategy network takes them too (strategy.lua).
function rows.route_values()
    local values = group_routes()
    local out = {}
    for at, name in ipairs(ROUTE) do
        out[at] = scaled(name, values[name])
    end
    return out
end

local function group_option_history(type_index, builder_id)
    local started = econ.started[type_index] or 0
    return {
        ["own.started"] = started,
        ["own.finished"] = econ.finished[type_index] or 0,
        ["own.share"] = started / (econ.step + 1),
        ["own.same_as_builder_last"] = econ.builder_last[builder_id] == type_index and 1 or 0,
        ["own.same_as_player_last"] = econ.player_last == type_index and 1 or 0,
    }
end

local function group_builder(builder_info)
    local values = builder_info.values
    return {
        ["builder.worker_time"] = values.worker_time,
        ["builder.bmcode"] = values.bmcode,
        ["builder.canfly"] = values.canfly,
        ["builder.canhover"] = values.canhover,
        ["builder.commander"] = values.commander,
        ["builder.builds_count"] = values.builds_count,
        ["builder.build_cost_metal"] = values.build_cost_metal,
    }
end

local function group_map_wind_and_tide()
    local map = facts.map
    return {
        ["map.wind_min"] = map.wind_min,
        ["map.wind_max"] = map.wind_max,
        ["map.wind_mean"] = map.wind_mean,
        ["map.tidal"] = map.tidal,
    }
end

local function group_map_metal()
    local map = facts.map
    return {
        ["map.metal_patches"] = map.metal_patches,
        ["map.metal_total"] = map.metal_total,
        ["map.patch_median"] = map.patch_median,
        ["map.patch_max"] = map.patch_max,
        ["map.surface_metal"] = map.surface_metal,
        ["map.no_patches"] = map.no_patches,
        ["map.metal_dist_mean"] = map.metal_dist_mean,
        ["map.metal_dist_min"] = map.metal_dist_min,
    }
end

-- Gravity, lava and water damage are on the brain's map from engine ticket
-- F24 on; before it they read 0.
local function group_map_size_water_and_starts()
    local map = facts.map
    return {
        ["map.gravity"] = map.gravity or 0,
        ["map.water_share"] = map.water_share,
        ["map.map_area"] = map.map_area,
        ["map.lava"] = map.lava or 0,
        ["map.water_damage"] = map.water_damage or 0,
        ["map.start_mean"] = map.start_mean,
        ["map.start_min"] = map.start_min,
        ["map.nearest_other_start"] = map.nearest_other_start,
        ["map.start_metal"] = map.start_metal,
        ["map.start_energy"] = map.start_energy,
    }
end

local function group_seats_and_time(me)
    return {
        ["econ.seats"] = facts.map.seats or 0,
        ["econ.time"] = (me.tick or 0) / 30,
        ["econ.step"] = econ.step,
    }
end

-- `money` is the economy estimate (econ.money), which the value-here group
-- reads too.
local function group_economy_so_far(money, tally, builder_id, in_progress)
    return {
        ["econ.e_income"] = money.e_income,
        ["econ.e_drain"] = money.e_drain,
        ["econ.m_income"] = money.m_income,
        ["econ.e_bank"] = money.e_bank,
        ["econ.m_bank"] = money.m_bank,
        ["econ.e_store"] = money.e_store,
        ["econ.m_store"] = money.m_store,
        ["econ.e_short"] = money.e_short,
        ["econ.m_short"] = money.m_short,
        ["econ.e_spent"] = money.e_spent,
        ["econ.m_spent"] = money.m_spent,
        ["econ.worker_power"] = tally.worker_power,
        ["econ.plant_power"] = tally.plant_power,
        ["econ.n_plants"] = tally.n_plants,
        ["econ.n_mobile_builders"] = tally.n_mobile_builders,
        ["econ.n_generators"] = tally.n_generators,
        ["econ.n_extractors"] = tally.n_extractors,
        ["econ.n_armed_mobile"] = tally.n_armed_mobile,
        ["econ.armed_mobile_metal"] = tally.armed_mobile_metal,
        ["econ.n_armed_static"] = tally.n_armed_static,
        ["econ.n_in_progress"] = in_progress,
        ["econ.builder_builds"] = econ.builder_builds[builder_id] or 0,
    }
end

local function place(into, names, values)
    for at = 1, #names do
        local value = values[names[at]]
        if value == nil then
            error("rows: column " .. names[at] .. " has no value")
        end
        into[at] = scaled(names[at], value)
    end
end

local function merge(target, source)
    for name, value in pairs(source) do
        target[name] = value
    end
end

-- The static part of one type's row (option numbers and categories),
-- scaled, computed once per type.
local static_cache = {}

function rows.static_of(type_index)
    local cached = static_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local values = group_option_numbers(type_index)
    merge(values, group_option_categories(type_index))
    merge(values, group_option_weapons(type_index))
    cached = {}
    place(cached, rows.STATIC, values)
    static_cache[type_index] = cached
    return cached
end

-- The static columns counted from the players' menus. The engine gives the
-- menus from the first turn only (`game.build_menu` is an empty list in
-- `start`), so a row made in `start` takes these four columns when the
-- menus are read (rows.menus_loaded).
rows.MENU_COLUMNS = {}
for at, name in ipairs(rows.STATIC) do
    if name == "unit.built_by_count" or name == "unit.built_by_mobile_count"
        or name == "unit.built_by_plant_count" or name == "unit.builds_count" then
        rows.MENU_COLUMNS[#rows.MENU_COLUMNS + 1] = at
    end
end

function rows.menus_loaded()
    for type_index, cached in pairs(static_cache) do
        local values = facts.info[type_index].values
        for _, column in ipairs(rows.MENU_COLUMNS) do
            local name = rows.STATIC[column]
            cached[column] = scaled(name, values[string.sub(name, 6)])
        end
    end
end

-- The map's own columns, scaled, for the record's match line.
function rows.map_values()
    local values = group_map_wind_and_tide()
    merge(values, group_map_metal())
    merge(values, group_map_size_water_and_starts())
    merge(values, group_start_site_map())
    local out = {}
    place(out, MAP, values)
    return out, MAP
end

-- One production decision: the builder's menu, each option's dynamic
-- columns, and the context every row shares. `chosen` is the type built,
-- when it is known. The history and the economy are those before the build
-- (a replay seat records its decision before it counts the build). Returns
-- nil for a builder with an empty menu.
function rows.decide(me, builder, chosen)
    local builder_type = builder.type_index
    local builder_info = builder_type ~= nil and facts.info[builder_type] or nil
    if builder_info == nil or facts.map == nil then
        return nil
    end
    local menu = builder_info.menu
    local count = #menu
    if count == 0 then
        return nil
    end
    local builder_id = builder.id
    local tally = econ.tally(me)
    local in_progress = tally.n_in_progress
    local money = econ.money(me)
    local context_values = group_builder(builder_info)
    merge(context_values, group_map_wind_and_tide())
    merge(context_values, group_map_metal())
    merge(context_values, group_map_size_water_and_starts())
    merge(context_values, group_start_site_map())
    merge(context_values, group_seats_and_time(me))
    merge(context_values, group_economy_so_far(money, tally, builder_id, in_progress))
    merge(context_values, group_routes())
    merge(context_values, group_forces(me))
    local context = {}
    place(context, rows.CONTEXT, context_values)
    -- Dynamic columns, feature-major: column f of option r is at
    -- (f - 1) * count + r, the layout of a {features, options, 1} tensor.
    local dynamic = {}
    local columns = #DYNAMIC
    local chosen_row = -1
    for row = 1, count do
        local type_index = menu[row]
        if type_index == chosen and chosen_row < 0 then
            chosen_row = row - 1
        end
        local values = group_value_here(type_index, builder_info, money)
        merge(values, group_option_damage(type_index))
        merge(values, group_start_site_option(type_index))
        merge(values, group_option_history(type_index, builder_id))
        merge(values, group_option_routes(type_index))
        for column = 1, columns do
            local name = DYNAMIC[column]
            local value = values[name]
            if value == nil then
                error("rows: column " .. name .. " has no value")
            end
            dynamic[(column - 1) * count + row] = scaled(name, value)
        end
    end
    return {
        builder = builder,
        builder_type = builder_type,
        options = menu,
        count = count,
        dynamic = dynamic,
        context = context,
        chosen_row = chosen_row,
        tick = me.tick or 0,
    }
end

-- The row of an option type, or -1 when it is not on the menu.
function rows.row_of(decision, type_index)
    for row = 1, decision.count do
        if decision.options[row] == type_index then
            return row - 1
        end
    end
    return -1
end

-- A value as the network takes it: (x - mean) * scale, held within
-- plus or minus the scaler's clip when it has one. The network was trained
-- on values held the same way (`data/openings/scorer.py`, `fit_scaler`), so
-- a lobby or a mod that moves a column past what training saw reaches the
-- network at the edge of that range, never past the integer network's input.
local function standard(value, mean, scale, clip)
    local out = (value - mean) * scale
    if clip ~= nil then
        if out > clip then
            return clip
        elseif out < -clip then
            return -clip
        end
    end
    return out
end

-- The network's input index of a full column (set by rows.use_columns, below).
local place_of

-- Each type's static columns standardised with the network's scaler,
-- computed once per type.
local standard_static = {}

local function static_standardised(type_index, scaler)
    local cached = standard_static[type_index]
    if cached ~= nil then
        return cached
    end
    local static = rows.static_of(type_index)
    local mean, scale, clip = scaler.mean, scaler.scale, scaler.clip
    cached = {}
    for column = 1, #static do
        local out = place_of(column)
        if out ~= nil then
            cached[column] = standard(static[column], mean[out], scale[out], clip)
        end
    end
    standard_static[type_index] = cached
    return cached
end

-- How many options the builder's players' menu holds (0 for none): the
-- slots its rows take in a network run.
function rows.menu_count(builder)
    local builder_type = builder.type_index
    local info = builder_type ~= nil and facts.info[builder_type] or nil
    if info == nil or facts.map == nil then
        return 0
    end
    return #info.menu
end

-- Writes `used` of the decision's rows, from row `first`, into `values` at
-- slots `slot` onward of a run of `slots`, feature-major.
-- The columns a network takes, from the scaler's length (net.lua): every
-- column of rows.COLUMNS (R43's network); without R43's `weapon.*` and
-- `force.*` columns (a network trained on the route columns, brain 0.5's
-- whole set); or without those and the `route.*` columns too (P07's 262,
-- version 0.4's), always in the same order. `out_of[c]` is column c's place
-- in the network's input, nil when left out.
local out_of = nil
local full_of = nil
local out_count = nil
local LEFT_OUT = {
    {},
    {"weapon.", "force."},
    {"weapon.", "force.", "route."},
}

local function left_out(name, prefixes)
    for _, prefix in ipairs(prefixes) do
        if string.sub(name, 1, #prefix) == prefix then
            return true
        end
    end
    return false
end

function rows.use_columns(count)
    for _, prefixes in ipairs(LEFT_OUT) do
        local map, back, n = {}, {}, 0
        for at, name in ipairs(rows.COLUMNS) do
            if not left_out(name, prefixes) then
                n = n + 1
                map[at] = n
                back[n] = at
            end
        end
        if n == count then
            if #prefixes == 0 then
                out_of, full_of, out_count = nil, nil, nil
            else
                out_of, full_of, out_count = map, back, n
            end
            return true
        end
    end
    return false
end

-- The network's input index of full column `at`, or nil when left out.
place_of = function(at)
    if out_of == nil then
        return at
    end
    return out_of[at]
end

-- The full column of the network's input index `at`.
function rows.full_column(at)
    if full_of == nil then
        return at
    end
    return full_of[at]
end

-- Writes `used` of the decision's rows, from row `first`, into `values` at
-- slots `slot` onward of a run of `slots`, feature-major, in the columns
-- the network takes.
local function fill(values, decision, slots, slot, first, used, scaler)
    local static_count = #rows.STATIC
    local dynamic_count = #DYNAMIC
    local context_count = #rows.CONTEXT
    local mean = scaler ~= nil and scaler.mean or nil
    local scale = scaler ~= nil and scaler.scale or nil
    local clip = scaler ~= nil and scaler.clip or nil
    local when = scaler ~= nil and scaler.when or nil
    local context = {}
    for column = 1, context_count do
        local value = decision.context[column]
        local out = place_of(static_count + dynamic_count + column)
        if scaler ~= nil and out ~= nil then
            value = standard(value, mean[out], scale[out], clip)
            -- A column the scaler zeroes where a flag is set (net.lua checks
            -- both are context columns): the commander's own price.
            local flag = when ~= nil and when[out] or nil
            if flag ~= nil and decision.context[rows.full_column(flag) - static_count - dynamic_count] ~= 0 then
                value = 0
            end
        end
        context[column] = value
    end
    for offset = 0, used - 1 do
        local row = first + offset
        local at_slot = slot + offset
        local static
        if scaler ~= nil then
            static = static_standardised(decision.options[row], scaler)
        else
            static = rows.static_of(decision.options[row])
        end
        -- The static columns come first; a network without R43's weapon
        -- facts leaves them out.
        for column = 1, static_count do
            local out = place_of(column)
            if out ~= nil then
                values[(out - 1) * slots + at_slot] = static[column]
            end
        end
        for column = 1, dynamic_count do
            local out = place_of(static_count + column)
            if out ~= nil then
                local value = decision.dynamic[(column - 1) * decision.count + row]
                if scaler ~= nil then
                    value = standard(value, mean[out], scale[out], clip)
                end
                values[(out - 1) * slots + at_slot] = value
            end
        end
        for column = 1, context_count do
            local out = place_of(static_count + dynamic_count + column)
            if out ~= nil then
                values[(out - 1) * slots + at_slot] = context[column]
            end
        end
    end
end

-- Slots from `used + 1` on repeat the first slot: their scores are never
-- read, and the network was converted on rows laid out the same way
-- (`data/openings/brainnet.py`).
local function pad(values, slots, used, features)
    for column = 1, features do
        local base = (column - 1) * slots
        local value = values[base + 1]
        for slot = used + 1, slots do
            values[base + slot] = value
        end
    end
end

local function feature_count()
    return out_count or (#rows.STATIC + #DYNAMIC + #rows.CONTEXT)
end

-- Every column of `slots` rows from row `first` (1 when left out),
-- feature-major, for the network, standardised with `scaler` when given.
function rows.full(decision, slots, first, scaler)
    first = first or 1
    local features = feature_count()
    local values = {}
    local used = math.max(1, math.min(decision.count - first + 1, slots))
    fill(values, decision, slots, 1, first, used, scaler)
    pad(values, slots, used, features)
    return values, features
end

-- Several decisions' rows side by side in one run of `slots`: each
-- decision's whole menu, one after another, in order. The network scores
-- each slot alone (a 1x1 convolution), so every decision gets exactly the
-- scores its rows would get in a run of their own. Returns the values, the
-- feature count, and each decision's first slot. The menus must fit.
function rows.pack(decisions, slots, scaler)
    local features = feature_count()
    local values = {}
    local starts = {}
    local slot = 1
    for at, decision in ipairs(decisions) do
        if slot + decision.count - 1 > slots then
            error("rows: " .. #decisions .. " menus do not fit in " .. slots .. " slots")
        end
        starts[at] = slot
        fill(values, decision, slots, slot, 1, decision.count, scaler)
        slot = slot + decision.count
    end
    pad(values, slots, math.max(1, slot - 1), features)
    return values, features, starts
end

return rows
