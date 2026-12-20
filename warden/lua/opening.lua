-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The opening rules (R04, from R01's study of the losses: README.md, "Why
-- it loses" and "The opening"). Each is a package option, off by default,
-- for R06's search to turn on (decision 51). The brain standard allows 16
-- options, so the rules that shape the opening are one choice, `opening`,
-- each value keeping the rules of the one before it and adding one:
--
--   free    no rule: the network's draw as the plan steers it
--   water   I12's water rule (water.lua): boats and hovercraft where land
--           units cannot reach. Version 0.5's play, the default
--   plant   and, while the seat has started no plant, on a map whose
--           starts connect by land, a plant is drawn only when it builds
--           armed ground units that reach the nearest enemy start
--   army    and, until the seat has started an army (Classic's wave size
--           of fighting units), no scout or transport is drawn (an
--           unarmed unit that moves and builds nothing), and a plant
--           draws no builder once the seat's plants have made one
--   metal   and, while the seat has one plant and a free metal spot lies
--           within a short way of its start (a quarter of the way to the
--           nearest enemy start), no second plant is drawn and extractors
--           are drawn BONUS times more often; at most until HOLD_TICKS
--   home    and, until the seat has an army (Classic's wave size of
--           fighting units, finished and alive), a build site nearer the
--           enemy's start than its own is refused (construction.lua), so
--           a builder's sites never creep toward the enemy
--   tempo   and the draw leans toward the tempo strong players keep on
--           a map like this one (R25): for the first `until_minute`
--           minutes, each option of a kind the seat lags in (extractors,
--           builders for its build power, plants, tech steps, and
--           defences for the share of its armed metal that stands) gains
--           TEMPO_WEIGHT times the deficit, and the army rule's limit of
--           one builder from the plants holds only while the seat's build
--           power is on the tempo. The tempo is learned from strong
--           players' games (train/skills/tempo.py) and the package
--           carries it as `tempotable.lua`; without it the value plays as
--           `home`
--
-- A second option, `afford_minutes` (0 is off), leaves out every option
-- that would take longer than that many minutes to afford at the seat's
-- income now: the larger of (cost - store) / income for metal and for
-- energy. When nothing on a builder's menu is that quick, the quickest
-- options stay.
--
-- Every rule moves the network's draw only. No rule leaves a choice with
-- nothing to draw: a rule that would leave out every option leaves that
-- choice alone. Everything is read from a type's numbers (facts.info), the
-- route answer (rows.lua), the seat's own units and the map's metal; no
-- name of a unit, a mod or a map.

local econ = require("econ")
local facts = require("facts")
local naval = require("naval")
local quality = require("quality")
local placement = require("placement")
local required = require("required")
local rows = require("rows")
local water = require("water")

local opening = {}

opening.VALUES = {"free", "water", "plant", "army", "metal", "home", "tempo"}
local RANK = {}
for at, name in ipairs(opening.VALUES) do
    RANK[name] = at - 1
end
-- The defaults since R04's AWS run: `home` with `afford_minutes` 3 won 33% of 299 matches against
-- hard, against 19% of 298 at `water` with 0, under one version string.
opening.DEFAULT = "home"
opening.AFFORD_DEFAULT = 3

-- The extractors' draw while a free metal spot lies near the start.
opening.BONUS = math.log(4)
-- The metal rule holds a second plant at most until this tick (minute 10).
opening.HOLD_TICKS = 18000
-- The nearest metal spots to the start that the metal rule counts.
opening.NEAR_SPOTS = 8
-- A short way from the start: this share of the way to the nearest enemy
-- start, held between NEAR_LEAST and NEAR_MOST world units.
opening.NEAR_SHARE = 0.25
opening.NEAR_LEAST = 320
opening.NEAR_MOST = 1024
-- An extractor within this many world units of a spot takes it.
local TAKEN = 48
-- The free spots are counted again every SPOT_TICKS at most.
local SPOT_TICKS = 150

opening.value = opening.DEFAULT
opening.rank = RANK[opening.DEFAULT]
opening.afford_minutes = opening.AFFORD_DEFAULT
opening.active = false
-- Fighting units that make an army (rules.attack_wave, Classic's wave).
opening.army_size = 6
-- Decisions each rule moved and sites refused, for the status lines.
-- R43 round 22 (decision 94): the builder floor. While the seat has fewer than BUILDER_FLOOR mobile builders
-- besides its commander, finished or not, a plant whose menu offers a mobile builder draws only its builders.
-- In one mod the production network ranked a plant's builders third to fifth of eight, so the commander alone
-- built the economy and the seat's metal never grew; the army rule's one-builder limit gives way to it.
-- 0 turns it off (round 21's play).
opening.BUILDER_FLOOR = 2
-- R43 round 25 (decision 97): the floor grows with the game. From BUILDER_FLOOR it rises by one every
-- BUILDER_EVERY ticks to BUILDER_MOST; below that growing floor (and at or above BUILDER_FLOOR) a plant's
-- mobile builders gain BUILDER_LIFT, without the rest being left out. One mod's computer players kept 6 to 13
-- builders by minute eight against the seat's two, and took every extractor the seat's two did not reach.
-- BUILDER_LIFT 0 plays as round 24 did.
opening.BUILDER_EVERY = 3600
opening.BUILDER_MOST = 8
opening.BUILDER_LIFT = math.log(8)
-- R43 round 23 (decision 95): the first plant. While the seat has started no plant, a plant that costs
-- PLANT_DEAR times the metal of the cheapest plant on the menu that builds armed ground units reaching the
-- enemy is left out, and from PLANT_BY on a builder that offers such a plant draws only plants. One mod's
-- commander can build a second-tier plant, two to four times a first one's metal and ten times its energy,
-- and the seat drew it first or drew no plant at all while the computer players' first wave came at minute
-- four. PLANT_DEAR stays above the spread of a game's first-tier plants. 0 turns each off.
opening.PLANT_DEAR = 1.8
opening.PLANT_BY = 2700
-- R43 round 24 (decision 96): no twin plant on an empty store. While the seat's metal store is under
-- PLANT_TWIN_BANK full, no builder starts a plant of a type the seat has already started: the plants it has
-- cannot spend more than comes in. One mod's builders drew four light plants on seven metal a second.
-- 0 turns it off (round 23's play).
opening.PLANT_TWIN_BANK = 0.5
-- R43 round 26 (decision 98): builders that build the economy. The builder floor counts and lifts only mobile
-- builders whose menu offers an extractor, a plant or a power plant, and a builder whose menu offers none of them
-- (one mod's field engineers: turrets, walls, sensors and mines) is left out of a plant's draw while the seat has
-- NARROW_MOST of them. That mod's first plant drew four field engineers, which met the floor and walled the base
-- while the seat sat on two extractors to minute nine; another seat drew 39 of them. false and 0 play as round
-- 25 did.
opening.ECONOMY_BUILDERS_ON = true
opening.NARROW_MOST = 2
-- R43 round 26 (decision 98): plants for the income. While what the seat's plants can spend (each plant's worker
-- time times the metal per build time of the mobile units it makes) is under PLANT_SPEND of the metal income and
-- the metal store is at least PLANT_SPEND_BANK full, a builder's plants gain PLANT_SPEND_LIFT in its draw. One
-- mod's plants spend four to nine metal a second each, and the seat sat on a full store for twenty minutes with
-- four plants and 70 metal a second coming in. 0 turns it off (round 25's play).
opening.PLANT_SPEND = 0.5
opening.PLANT_SPEND_BANK = 0.5
opening.PLANT_SPEND_LIFT = math.log(6)
-- R43 round 26 (decision 98): a dear plant waits for the income. Past the first plant, a plant that costs
-- PLANT_DEAR times the cheapest ground plant on the menu (round 23's dear plant) is left out while its metal is
-- more than PLANT_PACE seconds of metal income or its energy more than PLANT_PACE seconds of energy income. One
-- mod's seat started a second-tier plant, ten times a first one's energy, at minute two on 18 energy a second.
-- 0 turns it off.
opening.PLANT_PACE = 90
-- R43 round 26 (decision 98): an aircraft plant first where no ground plant reaches or fits. Where no plant on the
-- menu builds armed ground units that reach the enemy, round 23's first-plant rules read the plants that build
-- armed fliers instead, and where every first ground plant has lately found no site, PLANT_BY's rule keeps an
-- aircraft plant in the draw. One mod's ground plant is nine cells square and level, and its commander built
-- extractors for twelve minutes and never a plant. false plays as round 25 did.
opening.AIR_FIRST_ON = true
opening.counts = {plant = 0, army = 0, metal = 0, home = 0, afford = 0, tempo = 0, floor = 0, dear = 0, late = 0,
    twin = 0, narrow = 0, spend = 0, pace = 0}

-- The tempo (R25). A deficit moves its kind's mass as the strategy split
-- moves a category's (plan.lua SPLIT_WEIGHT): each option of the kind gains
-- TEMPO_WEIGHT * deficit, so a kind of mass s goes to s * exp(TEMPO_WEIGHT *
-- deficit), normalised; that is the split's TEMPO_WEIGHT * (log target -
-- log s) with the kind's target its mass times the ratio of the tempo's
-- level to the seat's.
opening.TEMPO_WEIGHT = 0.5
-- The kinds of option (train/skills/tempo.py KINDS) and those the tempo
-- steers, each by its own deficit.
opening.TEMPO_KINDS = {"economy", "extractor", "builder", "plant", "tech", "army", "defence", "other"}
opening.TEMPO_STEERED = {extractor = true, builder = true, plant = true, tech = true, defence = true}
-- R43 round 7: as the unit limit's slots fill (placement.pressure_now), the tempo's push toward more builders,
-- plants and defences fades by (1 - pressure); extractors and deeper tech keep their full weight, since a
-- slot spent on either pays more than one spent on another cheap unit.
opening.TEMPO_FADED = {builder = true, plant = true, defence = true}
-- R43 round 14: the tempo pulls toward strong players' extractor and builder counts with TEMPO_WEIGHT_EXPAND
-- (twice TEMPO_WEIGHT). Round 13's lost games had started half the built-in player's extractors by minute 20
-- (7 vs 10, 10 vs 17 and 11 vs 23 in the three mods tested), none of them lost to raids, where its won games
-- matched or passed it (19 vs 13.5 in one mod).
opening.TEMPO_WEIGHT_EXPAND = 1.0
opening.TEMPO_EXPAND = {extractor = true, builder = true}
-- The tempo's inputs (tempo.py INPUTS): the minute in six pieces, the map's
-- metal for each seat, and those six times the minute's first two pieces.
opening.TEMPO_PLACE = {"metal_per_seat", "patches_per_seat", "area_per_seat", "surface_metal", "water", "seats"}
opening.TEMPO_INPUTS = {"minute", "log_minute", "after_3", "after_8", "after_15", "after_30"}
for _, suffix in ipairs({"", "_by_minute", "_by_log_minute"}) do
    for _, name in ipairs(opening.TEMPO_PLACE) do
        opening.TEMPO_INPUTS[#opening.TEMPO_INPUTS + 1] = name .. suffix
    end
end
-- A type no build chain from a commander reaches.
opening.NO_DEPTH = 99
-- A chance is held within [CHANCE_FLOOR, 1 - CHANCE_FLOOR] before its logit
-- (tempo.py CHANCE_FLOOR).
opening.CHANCE_FLOOR = 0.02
-- The package's tempo (lua/tempotable.lua, written by tempo.py pack), or nil.
opening.tempo = nil
-- The seat's deficits on the last tick they were read, for the status line.
opening.deficits = nil

local seat_ref = nil
local own_start = nil
local other_starts = {}
local plant_builders = 0
local ground_cache = {}
local spots_tick = -1
local spots_free = 0
local army_tick = -1
local army_live = 0
local builders_tick = -1
local builders_live = 0
local narrow_live = 0
-- The tempo's caches: each type's kind before the tech step, each type's
-- depth (read once the players' menus are), and the deficits of one tick.
local tempo_fixed = {}
local tempo_depth = nil
local tempo_tick = -1

-- The package's tempo table, when it holds every target a deficit reads.
local function load_tempo()
    local ok, found = pcall(require, "tempotable")
    if not ok or type(found) ~= "table" or found.format ~= 1 or type(found.targets) ~= "table"
        or type(found.inputs) ~= "table" or type(found.hinges) ~= "table" then
        return nil
    end
    local width = #opening.TEMPO_INPUTS
    if #found.inputs ~= width or #found.hinges ~= 4 then
        return nil
    end
    for at, name in ipairs(opening.TEMPO_INPUTS) do
        if found.inputs[at] ~= name then
            return nil
        end
    end
    for _, name in ipairs({"build_power", "plants", "tech", "extractors", "defence"}) do
        local weights = found.targets[name]
        if type(weights) ~= "table" or #weights ~= width + 1 then
            return nil
        end
    end
    return found
end

-- Reads the options (choice.setup). `network` is whether the level draws
-- from the network: at any other level no rule runs.
function opening.setup(given, network, rules)
    local value = type(given) == "table" and given.opening or nil
    if type(value) ~= "string" or RANK[value] == nil then
        value = opening.DEFAULT
    end
    opening.value = value
    opening.rank = RANK[value]
    opening.tempo = nil
    opening.deficits = nil
    tempo_fixed = {}
    tempo_depth = nil
    tempo_tick = -1
    if opening.rank >= RANK.tempo then
        opening.tempo = load_tempo()
        if opening.tempo == nil and network == true then
            -- The value `tempo` steers by the table: without it the seat is
            -- not seated (required.lua), it never plays `home` instead.
            required.fail("table", "tempotable")
        end
    end
    naval.setup(opening.rank >= RANK.tempo, network)
    quality.setup(opening.rank >= RANK.tempo, network)
    local minutes = type(given) == "table" and tonumber(given.afford_minutes) or nil
    if minutes == nil then
        minutes = opening.AFFORD_DEFAULT
    end
    opening.afford_minutes = minutes > 0 and minutes or 0
    opening.active = network == true
    if type(rules) == "table" and type(rules.attack_wave) == "number" and rules.attack_wave > 0 then
        opening.army_size = rules.attack_wave
    end
    water.on = opening.rank >= RANK.water
end

-- The seat, its start and the other players' starts it knows (brain.lua,
-- on the first turn the seat owns a unit), all in whole world units.
function opening.begin(seat, start, others)
    seat_ref = seat
    own_start = start
    other_starts = {}
    for _, spot in ipairs(others or {}) do
        other_starts[#other_starts + 1] = {x = spot.x, z = spot.z}
    end
    if #other_starts == 0 and start ~= nil and game ~= nil and game.map ~= nil and type(game.map.starts) == "function" then
        -- With random starts, every start but the one this seat stands on.
        local listed = game.map:starts()
        if type(listed) == "table" then
            for _, spot in ipairs(listed) do
                local x, z = facts.number_of(spot.x), facts.number_of(spot.z)
                if (x - start.x) * (x - start.x) + (z - start.z) * (z - start.z) > 256 * 256 then
                    other_starts[#other_starts + 1] = {x = x, z = z}
                end
            end
        end
    end
end

-- The seat's start and the nearest enemy start: the route answer's when
-- it knows them, else the nearest other start, else the seat's start
-- mirrored through the map's centre.
local function starts()
    local answer = rows.route_answer
    if answer ~= nil and answer.known == 1 and answer.own_x ~= nil and answer.enemy_x ~= nil then
        return {x = answer.own_x, z = answer.own_z}, {x = answer.enemy_x, z = answer.enemy_z}
    end
    if own_start == nil then
        return nil, nil
    end
    local best, best_distance = nil, nil
    for _, spot in ipairs(other_starts) do
        local distance = (spot.x - own_start.x) * (spot.x - own_start.x) + (spot.z - own_start.z) * (spot.z - own_start.z)
        if best_distance == nil or distance < best_distance then
            best, best_distance = spot, distance
        end
    end
    if best == nil and game ~= nil and game.map ~= nil then
        local width = game.map.world_width or 0
        local height = game.map.world_height or 0
        best = {x = width - own_start.x, z = height - own_start.z}
    end
    return own_start, best
end

-- A unit that fights: armed, moves, builds nothing and is no commander.
local function fighting(info)
    return info ~= nil and info.mobile and info.dps > 0 and not info.is_builder and not info.is_commander
end

-- A scout or a transport: a unit that moves, is unarmed and builds nothing.
local function unarmed_mobile(info)
    return info ~= nil and info.mobile and info.dps <= 0 and not info.is_builder and not info.is_commander
end

-- A plant whose menu holds an armed flier (round 26).
local function air_plant(type_index)
    local info = facts.info[type_index]
    if not facts.is_plant(info) then
        return false
    end
    for _, option in ipairs(info.menu or {}) do
        local unit = facts.info[option]
        if fighting(unit) and (unit.values.canfly or 0) ~= 0 then
            return true
        end
    end
    return false
end

local function plant(info)
    return facts.is_plant(info)
end

-- A plant whose menu holds an armed unit that moves on the ground or the
-- water (not a flier, not a boat that needs water) and reaches the
-- nearest enemy start. Kept once the routes are known.
local function ground_plant(type_index)
    local cached = ground_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local found = false
    if plant(info) then
        for _, option in ipairs(info.menu or {}) do
            local unit = facts.info[option]
            if fighting(unit) and unit.values.canfly == 0 and unit.values.min_water_depth <= 0 then
                local family = rows.option_family(option)
                if family ~= "ship" and family ~= "air" and rows.option_reaches(option) == 1 then
                    found = true
                    break
                end
            end
        end
    end
    if rows.route_answer ~= nil then
        ground_cache[type_index] = found
    end
    return found
end

-- What the seat has started: plants and fighting units.
local function started_counts()
    local plants, fighters = 0, 0
    for type_index, count in pairs(econ.started) do
        if count > 0 then
            local info = facts.info[type_index]
            if plant(info) then
                plants = plants + count
            elseif fighting(info) then
                fighters = fighters + count
            end
        end
    end
    return plants, fighters
end

-- A unit the seat started (choice.started): a builder made by a plant is
-- counted for the army rule.
function opening.note_started(unit, builder)
    if builder == nil or unit == nil then
        return
    end
    local made = facts.info[unit.type_index or 0]
    local by = facts.info[builder.type_index or 0]
    if plant(by) and made ~= nil and made.mobile and made.is_builder and not made.is_commander then
        plant_builders = plant_builders + 1
    end
end

-- The seat's finished, live fighting units, counted once a tick.
local function live_army(me)
    local tick = me.tick or 0
    if army_tick == tick then
        return army_live
    end
    army_tick = tick
    local count = 0
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        if fighting(facts.info[unit.type_index or 0]) and econ.is_finished(unit) then
            count = count + 1
        end
    end
    army_live = count
    return count
end

local function distance(ax, az, bx, bz)
    return math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))
end

-- Half of a whole number, rounded toward zero.
local function toward_zero_half(value)
    local whole = math.tointeger(value) or math.floor(value)
    if whole < 0 then
        return -((-whole) // 2)
    end
    return whole // 2
end

-- Whether a type's water limits allow the depth at a cell.
local function depth_fits(map, values, cell_x, cell_z)
    local ground = map:height(cell_x, cell_z)
    if ground == nil then
        return false
    end
    local depth = (map.sea_level or 0) - ground
    return depth >= values.min_water_depth and depth <= values.max_water_depth
end

-- The extractors the seat's builders can build now.
local function extractors_on_menus(me)
    local found, seen = {}, {}
    local list = me:units()
    for index = 1, #list do
        local info = facts.info[list[index].type_index or 0]
        if info ~= nil and info.is_builder then
            for _, option in ipairs(info.menu or {}) do
                local made = facts.info[option]
                if not seen[option] and made ~= nil and made.extractor then
                    seen[option] = true
                    found[#found + 1] = option
                end
            end
        end
    end
    return found
end

-- How many of the NEAR_SPOTS metal spots nearest the start, within a short
-- way of it, hold no extractor of the seat's and could take one of the
-- extractors its builders can build (by depth; by the site check on
-- explored ground). Counted again every SPOT_TICKS at most.
function opening.free_spots_near(me)
    local tick = me.tick or 0
    if spots_tick >= 0 and tick - spots_tick < SPOT_TICKS then
        return spots_free
    end
    spots_tick = tick
    spots_free = 0
    local own, enemy = starts()
    local map = game ~= nil and game.map or nil
    local spots = seat_ref ~= nil and seat_ref.metal or nil
    if own == nil or map == nil or type(spots) ~= "table" or #spots == 0 then
        return 0
    end
    local reach = opening.NEAR_LEAST
    if enemy ~= nil then
        reach = distance(own.x, own.z, enemy.x, enemy.z) * opening.NEAR_SHARE
    end
    reach = math.max(opening.NEAR_LEAST, math.min(opening.NEAR_MOST, reach))
    local near = {}
    for _, spot in ipairs(spots) do
        local apart = distance(spot.x * 16 + 8, spot.z * 16 + 8, own.x, own.z)
        if apart <= reach then
            near[#near + 1] = {spot = spot, apart = apart}
        end
    end
    table.sort(near, function(a, b)
        if a.apart == b.apart then
            return a.spot.x * 65536 + a.spot.z < b.spot.x * 65536 + b.spot.z
        end
        return a.apart < b.apart
    end)
    local extractors = extractors_on_menus(me)
    if #extractors == 0 then
        return 0
    end
    local held = {}
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local info = facts.info[unit.type_index or 0]
        if info ~= nil and info.extractor and unit.x ~= nil then
            held[#held + 1] = {x = facts.number_of(unit.x), z = facts.number_of(unit.z)}
        end
    end
    local explored = me.explored
    for at = 1, math.min(#near, opening.NEAR_SPOTS) do
        local spot = near[at].spot
        local x, z = spot.x * 16 + 8, spot.z * 16 + 8
        local taken = false
        for _, unit in ipairs(held) do
            if distance(unit.x, unit.z, x, z) <= TAKEN then
                taken = true
                break
            end
        end
        if not taken then
            local seen = true
            if explored ~= nil then
                local gx, gz = explored:cell_of(x, z)
                local cell = gx ~= nil and explored:at(gx, gz) or nil
                seen = cell == true or (type(cell) == "number" and cell ~= 0)
            end
            for _, option in ipairs(extractors) do
                local values = facts.info[option].values
                local fits = depth_fits(map, values, spot.x, spot.z)
                if fits and seen and type(brain.site) == "function" then
                    -- The yard's corner, as place.lua finds it for a spot.
                    local cell_x = spot.x + toward_zero_half(3 - values.footprint_x)
                    local cell_z = spot.z + toward_zero_half(3 - values.footprint_z)
                    fits = brain.site(option, cell_x, cell_z, 0, "yard") == true
                end
                if fits then
                    spots_free = spots_free + 1
                    break
                end
            end
        end
    end
    return spots_free
end

-- The time to afford a type at the seat's stores and income now, in
-- seconds (math.huge when an income it needs is 0).
local function afford_seconds(info, stores)
    local worst = 0
    for _, part in ipairs({{info.cost_m, stores.metal, stores.metal_income}, {info.cost_e, stores.energy, stores.energy_income}}) do
        local short = part[1] - part[2]
        if short > 0 then
            if part[3] <= 0 then
                return math.huge
            end
            worst = math.max(worst, short / part[3])
        end
    end
    return worst
end

-- The tempo's kinds (train/skills/tempo.py `fixed_kind`), from a type's
-- numbers and its players' menu: a builder moves and builds; a plant
-- stands, builds, and its menu holds a unit that moves; the army moves and
-- is armed; a defence stands and is armed; an extractor stands and
-- extracts metal; the economy makes or stores energy or metal; the rest is
-- other. A commander is other.
local function menu_moves(info)
    for _, option in ipairs(info.menu or {}) do
        local made = facts.info[option]
        if made ~= nil and made.mobile then
            return true
        end
    end
    return false
end

local function makes_or_stores(info)
    local values = info.values
    return values.energy_make > 0 or values.wind_generator > 0 or values.tidal_generator > 0 or values.metal_make > 0
        or values.extracts_metal > 0 or (info.makes or 0) > 0 or values.energy_storage > 0
        or values.metal_storage > 0 or values.energy_use < 0
end

function opening.fixed_kind(type_index)
    local cached = tempo_fixed[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local kind = "other"
    if info ~= nil and info.values ~= nil and not info.is_commander then
        local builds = info.is_builder and info.values.worker_time > 0
        if builds and info.mobile then
            kind = "builder"
        elseif builds and menu_moves(info) then
            kind = "plant"
        elseif info.dps > 0 then
            kind = info.mobile and "army" or "defence"
        elseif not info.mobile and info.values.extracts_metal > 0 then
            kind = "extractor"
        elseif makes_or_stores(info) then
            kind = "economy"
        end
    end
    if facts.menus_ready then
        tempo_fixed[type_index] = kind
    end
    return kind
end

-- The fewest build steps from a commander to each type over the players'
-- menus (R16's tech depth), read once the menus are.
function opening.depth_of(type_index)
    if tempo_depth == nil then
        if not facts.menus_ready then
            return opening.NO_DEPTH
        end
        local depth, frontier = {}, {}
        for index = 1, facts.count or 0 do
            local info = facts.info[index]
            if info ~= nil and info.is_commander then
                depth[index] = 0
                frontier[#frontier + 1] = index
            end
        end
        local step = 0
        while #frontier > 0 do
            step = step + 1
            local reached = {}
            for _, builder in ipairs(frontier) do
                for _, made in ipairs(facts.info[builder].menu or {}) do
                    if depth[made] == nil then
                        depth[made] = step
                        reached[#reached + 1] = made
                    end
                end
            end
            frontier = reached
        end
        tempo_depth = depth
    end
    return tempo_depth[type_index] or opening.NO_DEPTH
end

-- The seat's deepest started plant (0 with none) and its tech steps: the
-- depths of plant it has started beyond the first.
local function plant_depths()
    local deepest, depths, count = 0, {}, 0
    for type_index, started in pairs(econ.started) do
        if started > 0 and opening.fixed_kind(type_index) == "plant" then
            local depth = opening.depth_of(type_index)
            if depth < opening.NO_DEPTH then
                deepest = math.max(deepest, depth)
                if not depths[depth] then
                    depths[depth] = true
                    count = count + 1
                end
            end
        end
    end
    return deepest, math.max(0, count - 1)
end

-- An option's kind for a seat whose deepest started plant has `deepest`:
-- a plant deeper than that, once the seat has one, is a tech step.
function opening.tempo_kind(type_index, deepest)
    local kind = opening.fixed_kind(type_index)
    if kind == "plant" and deepest > 0 then
        local depth = opening.depth_of(type_index)
        if depth > deepest and depth < opening.NO_DEPTH then
            return "tech"
        end
    end
    return kind
end

local function linear(weights, inputs)
    local total = weights[#inputs + 1]
    for at = 1, #inputs do
        total = total + weights[at] * inputs[at]
    end
    return total
end

local function logit(share)
    local floor = opening.CHANCE_FLOOR
    local held = math.max(floor, math.min(1 - floor, share))
    return math.log(held / (1 - held))
end

local function capped(value, cap)
    return math.max(-cap, math.min(cap, value))
end

-- The tempo's inputs for a minute and a map (tempo.py `inputs_of`): the
-- map's raw numbers as facts.lua reads them, water in percent.
function opening.tempo_inputs(model, levels)
    local minute = math.max(0, math.min(levels.minute, model.until_minute))
    local time = {minute / 10, math.log(1 + minute)}
    for _, hinge in ipairs(model.hinges) do
        time[#time + 1] = math.max(0, minute - hinge) / 10
    end
    local seats = math.max(1, levels.seats)
    local place = {
        math.log(1 + math.max(0, levels.metal_total) / seats),
        math.log(1 + math.max(0, levels.metal_patches) / seats),
        math.log(1 + math.max(0, levels.map_area) / seats),
        math.log(1 + math.max(0, levels.surface_metal)),
        levels.water_share / 100,
        math.log(seats),
    }
    local inputs = {}
    for _, value in ipairs(time) do
        inputs[#inputs + 1] = value
    end
    for _, scale in ipairs({1, time[1], time[2]}) do
        for _, value in ipairs(place) do
            inputs[#inputs + 1] = value * scale
        end
    end
    return inputs
end

-- The deficits for the levels the tempo reads: `levels` holds the minute,
-- the map's metal_total, metal_patches, map_area, surface_metal,
-- water_share and seats, and the seat's build_power, plants, tech_steps,
-- extractors, mobile_metal and standing_metal. Each is held within the
-- table's cap; positive is behind the tempo. Nil past the table's last
-- minute.
function opening.tempo_deficits(model, levels)
    if math.max(0, levels.minute) >= model.until_minute then
        return nil
    end
    local inputs = opening.tempo_inputs(model, levels)
    local targets, cap, smooth = model.targets, model.cap, model.smooth_metal
    local armed = levels.mobile_metal + levels.standing_metal
    local share = (levels.standing_metal + smooth) / (armed + 2 * smooth)
    local function lag(target, level)
        return capped(linear(target, inputs) - math.log(1 + math.max(0, level)), cap)
    end
    return {
        extractor = lag(targets.extractors, levels.extractors),
        builder = lag(targets.build_power, levels.build_power),
        plant = lag(targets.plants, levels.plants),
        tech = lag(targets.tech, levels.tech_steps),
        defence = capped(linear(targets.defence, inputs) - logit(share), cap),
    }
end

-- The seat's levels as the tempo reads them: P07's estimate (econ.lua),
-- as the archive's rows hold it, the defences finished times their cost,
-- and the map's facts (facts.lua) as the rows' map columns hold them.
function opening.tempo_levels(me)
    local tally = econ.tally(me)
    local standing = 0
    for type_index, finished in pairs(econ.finished) do
        if finished > 0 and opening.fixed_kind(type_index) == "defence" then
            standing = standing + finished * (facts.info[type_index].cost_m or 0)
        end
    end
    local deepest, steps = plant_depths()
    local map = facts.map or {}
    return {
        minute = (me.tick or 0) / 1800,
        metal_total = map.metal_total or 0,
        metal_patches = map.metal_patches or 0,
        map_area = map.map_area or 0,
        surface_metal = map.surface_metal or 0,
        water_share = map.water_share or 0,
        seats = map.seats or 0,
        build_power = tally.worker_power or 0,
        plants = tally.n_plants or 0,
        tech_steps = steps,
        extractors = tally.n_extractors or 0,
        deepest = deepest,
        mobile_metal = tally.armed_mobile_metal or 0,
        standing_metal = standing,
    }
end

-- This tick's deficits (read once a tick), or nil when the tempo is off,
-- the package carries no table or the game is past its last minute.
local function tempo_now(me)
    if opening.tempo == nil or opening.rank < RANK.tempo then
        return nil
    end
    local tick = me.tick or 0
    if tempo_tick ~= tick then
        tempo_tick = tick
        local levels = opening.tempo_levels(me)
        local found = opening.tempo_deficits(opening.tempo, levels)
        if found ~= nil then
            found.deepest = levels.deepest
        end
        opening.deficits = found
    end
    return opening.deficits
end

-- The draw's scores with every rule the options turn on applied (a new
-- list), or the same list.
-- A mobile builder whose menu offers an extractor, a plant or a power plant (round 26), kept once the menus are.
local economy_cache = {}

local function economy_builder(type_index)
    local cached = economy_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local found = false
    for _, option in ipairs(info ~= nil and info.menu or {}) do
        local made = facts.info[option]
        if made ~= nil and (made.extractor or made.generator or plant(made)) then
            found = true
            break
        end
    end
    if facts.menus_ready then
        economy_cache[type_index] = found
    end
    return found
end

-- A mobile builder besides the commanders that the builder floor counts: under ECONOMY_BUILDERS_ON, one that
-- builds the economy.
local function floor_builder(type_index)
    local info = facts.info[type_index]
    return info ~= nil and info.mobile and info.is_builder and not info.is_commander
        and (not opening.ECONOMY_BUILDERS_ON or economy_builder(type_index))
end

-- A narrow builder: a mobile builder whose menu offers something, none of it the economy.
local function narrow_builder(type_index)
    local info = facts.info[type_index]
    return info ~= nil and info.mobile and info.is_builder and not info.is_commander and #(info.menu or {}) > 0
        and not economy_builder(type_index)
end

-- The seat's floor builders (and its narrow builders, in narrow_live), finished or not, counted once a tick.
local function live_builders(me)
    local tick = me.tick or 0
    if builders_tick == tick then
        return builders_live
    end
    builders_tick = tick
    local count, narrow = 0, 0
    local list = me:units()
    for index = 1, #list do
        local type_index = list[index].type_index or 0
        if floor_builder(type_index) then
            count = count + 1
        elseif narrow_builder(type_index) then
            narrow = narrow + 1
        end
    end
    builders_live = count
    narrow_live = narrow
    return count
end

-- What a plant type spends a second at most: its worker time times the mean metal per build time of the
-- mobile units on its menu (round 26), kept once the menus are.
local spend_cache = {}

local function plant_spend(type_index)
    local cached = spend_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local total, made_count = 0, 0
    for _, option in ipairs(info ~= nil and info.menu or {}) do
        local made = facts.info[option]
        if made ~= nil and made.mobile and (made.values.build_time or 0) > 0 then
            total = total + math.max(0, made.cost_m or 0) / made.values.build_time
            made_count = made_count + 1
        end
    end
    local found = made_count > 0 and math.max(0, info.values.worker_time or 0) * total / made_count or 0
    if facts.menus_ready then
        spend_cache[type_index] = found
    end
    return found
end

-- What the seat's plants, finished or not, spend a second at most.
local function plants_spend(me)
    local total = 0
    local list = me:units()
    for index = 1, #list do
        local type_index = list[index].type_index or 0
        if plant(facts.info[type_index]) then
            total = total + plant_spend(type_index)
        end
    end
    return total
end

function opening.steer(decision, scores, me)
    if not opening.active or decision == nil or scores == nil then
        return scores
    end
    if opening.rank < RANK.plant and opening.afford_minutes <= 0 then
        return scores
    end
    local out = nil
    local function current()
        return out or scores
    end
    -- One rule's change: `left_out` (options to leave out) and `lifted`
    -- (options to draw more often). A change that would leave nothing to
    -- draw is not made.
    local function apply(rule, left_out, lifted)
        local from = current()
        local kept = false
        for at = 1, #from do
            if not left_out[at] and from[at] > -math.huge then
                kept = true
                break
            end
        end
        if not kept then
            return
        end
        local moved = false
        local next_scores = {}
        for at = 1, #from do
            local value = from[at]
            if left_out[at] and value > -math.huge then
                value = -math.huge
                moved = true
            elseif lifted ~= nil and lifted[at] and value > -math.huge then
                value = value + opening.BONUS
                moved = true
            end
            next_scores[at] = value
        end
        if moved then
            out = next_scores
            opening.counts[rule] = opening.counts[rule] + 1
        end
    end
    local options = decision.options
    local count = #scores
    -- The tempo first: it moves scores, and the rules below leave options
    -- out of what it moved.
    local deficits = tempo_now(me)
    if deficits ~= nil then
        local moved = false
        local next_scores = {}
        for at = 1, count do
            local value = scores[at]
            if value > -math.huge then
                local kind = opening.tempo_kind(options[at], deficits.deepest)
                local deficit = opening.TEMPO_STEERED[kind] and deficits[kind] or 0
                if deficit ~= 0 and opening.TEMPO_FADED[kind] then
                    deficit = deficit * (1 - (placement.pressure_now or 0))
                end
                if deficit ~= 0 then
                    local weight = opening.TEMPO_EXPAND[kind] and opening.TEMPO_WEIGHT_EXPAND or opening.TEMPO_WEIGHT
                    value = value + weight * deficit
                    moved = true
                end
            end
            next_scores[at] = value
        end
        if moved then
            out = next_scores
            opening.counts.tempo = opening.counts.tempo + 1
        end
    end
    -- The builder floor, before the rules below may leave builders out: below BUILDER_FLOOR only builders,
    -- below the growing floor builders lifted.
    if opening.BUILDER_FLOOR > 0 and opening.rank >= RANK.plant and plant(facts.info[decision.builder_type or 0]) then
        local builders = live_builders(me)
        local growing = math.min(opening.BUILDER_MOST,
            opening.BUILDER_FLOOR + (me.tick or 0) // math.max(1, opening.BUILDER_EVERY))
        if builders < opening.BUILDER_FLOOR or (opening.BUILDER_LIFT > 0 and builders < growing) then
            local left_out, offers = {}, false
            for at = 1, count do
                if floor_builder(options[at]) then
                    offers = true
                else
                    left_out[at] = true
                end
            end
            if offers and builders < opening.BUILDER_FLOOR then
                apply("floor", left_out, nil)
            elseif offers then
                local from = current()
                local next_scores = {}
                for at = 1, count do
                    next_scores[at] = from[at]
                    if not left_out[at] and from[at] > -math.huge then
                        next_scores[at] = from[at] + opening.BUILDER_LIFT
                    end
                end
                out = next_scores
                opening.counts.floor = opening.counts.floor + 1
            end
        end
    end
    -- R43 round 26: no more narrow builders past NARROW_MOST.
    if opening.NARROW_MOST > 0 and opening.rank >= RANK.plant and plant(facts.info[decision.builder_type or 0]) then
        live_builders(me)
        if narrow_live >= opening.NARROW_MOST then
            local left_out, any = {}, false
            for at = 1, count do
                if narrow_builder(options[at]) then
                    left_out[at] = true
                    any = true
                end
            end
            if any then
                apply("narrow", left_out, nil)
            end
        end
    end
    local plants, fighters = 0, 0
    if opening.rank >= RANK.plant then
        plants, fighters = started_counts()
    end
    -- The first plant builds an army that walks to the enemy.
    local answer = rows.route_answer
    if opening.rank >= RANK.plant and plants == 0 and answer ~= nil and answer.known == 1 then
        local reach = answer.reach or {}
        if (reach.land or 0) == 1 or (reach.steep or 0) == 1 then
            -- R43 round 26: a ground plant that lately found no site, or a dear one, offers nothing (AIR_FIRST_ON).
            local unplaced, cheapest = nil, nil
            if opening.AIR_FIRST_ON then
                unplaced = decision.builder ~= nil and require("choice").unplaced_of(decision.builder, me.tick or 0) or nil
                for at = 1, count do
                    local info = facts.info[options[at]]
                    if plant(info) and ground_plant(options[at]) then
                        cheapest = math.min(cheapest or math.huge, info.cost_m or 0)
                    end
                end
            end
            local left_out, offers = {}, false
            for at = 1, count do
                local info = facts.info[options[at]]
                if plant(info) then
                    if ground_plant(options[at]) and (unplaced == nil or unplaced[options[at]] == nil)
                        and (cheapest == nil or opening.PLANT_DEAR <= 0
                            or (info.cost_m or 0) < opening.PLANT_DEAR * cheapest) then
                        offers = true
                    else
                        left_out[at] = true
                    end
                end
            end
            if offers then
                apply("plant", left_out, nil)
            end
        end
    end
    -- R43 round 23: no dear first plant, and a plant by PLANT_BY.
    if opening.rank >= RANK.plant and plants == 0 then
        local first_plant = ground_plant
        local cheapest = nil
        for at = 1, count do
            local info = facts.info[options[at]]
            if plant(info) and ground_plant(options[at]) then
                local metal = info.cost_m or 0
                cheapest = cheapest == nil and metal or math.min(cheapest, metal)
            end
        end
        -- R43 round 26: where no ground plant reaches, an aircraft plant.
        if cheapest == nil and opening.AIR_FIRST_ON then
            first_plant = air_plant
            for at = 1, count do
                local info = facts.info[options[at]]
                if air_plant(options[at]) then
                    cheapest = math.min(cheapest or math.huge, info.cost_m or 0)
                end
            end
        end
        if cheapest ~= nil then
            if opening.PLANT_DEAR > 0 then
                local left_out = {}
                for at = 1, count do
                    local info = facts.info[options[at]]
                    if plant(info) and (info.cost_m or 0) >= opening.PLANT_DEAR * cheapest then
                        left_out[at] = true
                    end
                end
                apply("dear", left_out, nil)
            end
            -- Only while a plant on the menu has found a site for this builder lately, or not been tried:
            -- where no plant fits near the builder, the rule would leave it nothing for the rest of the game.
            if opening.PLANT_BY > 0 and (me.tick or 0) >= opening.PLANT_BY then
                local unplaced = decision.builder ~= nil and require("choice").unplaced_of(decision.builder, me.tick or 0)
                    or nil
                local left_out, placeable = {}, false
                for at = 1, count do
                    local info = facts.info[options[at]]
                    if not plant(info) then
                        left_out[at] = true
                    elseif first_plant(options[at]) and (info.cost_m or 0) < opening.PLANT_DEAR * cheapest
                        and (unplaced == nil or unplaced[options[at]] == nil) then
                        -- Only a first ground plant counts: a shipyard on a land map or a dear plant never fits
                        -- the rule, and counting one kept the rule on with nothing it could place.
                        placeable = true
                    end
                end
                -- R43 round 26: where no first ground plant finds a site, an aircraft plant.
                if not placeable and opening.AIR_FIRST_ON and first_plant == ground_plant then
                    for at = 1, count do
                        local info = facts.info[options[at]]
                        if air_plant(options[at]) and (info.cost_m or 0) < opening.PLANT_DEAR * cheapest
                            and (unplaced == nil or unplaced[options[at]] == nil) then
                            placeable = true
                        end
                    end
                end
                if placeable then
                    apply("late", left_out, nil)
                end
            end
        end
    end
    -- R43 round 26: past the first plant, a dear plant waits for the income.
    if opening.PLANT_PACE > 0 and opening.PLANT_DEAR > 0 and opening.rank >= RANK.plant and plants > 0 then
        local cheapest = nil
        for at = 1, count do
            local info = facts.info[options[at]]
            if plant(info) and ground_plant(options[at]) then
                cheapest = math.min(cheapest or math.huge, info.cost_m or 0)
            end
        end
        if cheapest ~= nil then
            local money = econ.real(me)
            local metal_limit = opening.PLANT_PACE * math.max(0, money.m_income)
            local energy_limit = opening.PLANT_PACE * math.max(0, money.e_income)
            local left_out = {}
            for at = 1, count do
                local info = facts.info[options[at]]
                if plant(info) and (info.cost_m or 0) >= opening.PLANT_DEAR * cheapest
                    and ((info.cost_m or 0) > metal_limit or (info.cost_e or 0) > energy_limit) then
                    left_out[at] = true
                end
            end
            apply("pace", left_out, nil)
        end
    end
    -- R43 round 24: no twin plant while the metal store is low.
    if opening.PLANT_TWIN_BANK > 0 and opening.rank >= RANK.plant and plants > 0 then
        local money = econ.real(me)
        if money.m_store > 0 and money.m_bank < opening.PLANT_TWIN_BANK * money.m_store then
            local left_out = {}
            for at = 1, count do
                if plant(facts.info[options[at]]) and (econ.started[options[at]] or 0) > 0 then
                    left_out[at] = true
                end
            end
            apply("twin", left_out, nil)
        end
    end
    -- R43 round 26: plants for the income.
    if opening.PLANT_SPEND > 0 and opening.rank >= RANK.plant and plants > 0 then
        local offers = false
        for at = 1, count do
            if plant_spend(options[at]) > 0 and current()[at] > -math.huge then
                offers = true
                break
            end
        end
        if offers then
            local money = econ.real(me)
            if money.m_store > 0 and money.m_bank >= opening.PLANT_SPEND_BANK * money.m_store
                and plants_spend(me) < opening.PLANT_SPEND * money.m_income then
                -- The plant that spends most gains the full lift, another by its share of that.
                local from = current()
                local best = 0
                for at = 1, count do
                    if from[at] > -math.huge then
                        best = math.max(best, plant_spend(options[at]))
                    end
                end
                local next_scores = {}
                for at = 1, count do
                    next_scores[at] = from[at]
                    local spend = plant_spend(options[at])
                    if from[at] > -math.huge and spend > 0 then
                        next_scores[at] = from[at] + opening.PLANT_SPEND_LIFT + math.log(spend / best)
                    end
                end
                out = next_scores
                opening.counts.spend = opening.counts.spend + 1
            end
        end
    end
    -- Fighting units before scouts, transports and more builders. Under
    -- `tempo`, more builders while the seat's build power lags the tempo.
    if opening.rank >= RANK.army and fighters < opening.army_size then
        local from_plant = plant(facts.info[decision.builder_type or 0])
        local builder_limit = from_plant and plant_builders >= 1 and not (deficits ~= nil and deficits.builder > 0)
        local left_out = {}
        for at = 1, count do
            local info = facts.info[options[at]]
            if unarmed_mobile(info) then
                left_out[at] = true
            elseif builder_limit and info ~= nil and info.mobile and info.is_builder
                and not info.is_commander then
                left_out[at] = true
            end
        end
        apply("army", left_out, nil)
    end
    -- Near metal before a second plant.
    if opening.rank >= RANK.metal and plants == 1 and (me.tick or 0) < opening.HOLD_TICKS then
        local offers = false
        for at = 1, count do
            local info = facts.info[options[at]]
            if plant(info) or (info ~= nil and info.extractor) then
                offers = true
                break
            end
        end
        if offers and opening.free_spots_near(me) > 0 then
            local left_out, lifted = {}, {}
            for at = 1, count do
                local info = facts.info[options[at]]
                if plant(info) then
                    left_out[at] = true
                elseif info ~= nil and info.extractor then
                    lifted[at] = true
                end
            end
            apply("metal", left_out, lifted)
        end
    end
    -- Nothing that takes too long to afford.
    if opening.afford_minutes > 0 then
        local stores = {
            metal = facts.number_of(me.metal),
            energy = facts.number_of(me.energy),
            metal_income = facts.number_of(me.metal_produced),
            energy_income = facts.number_of(me.energy_produced),
        }
        local limit = opening.afford_minutes * 60
        local from = current()
        local seconds, quickest = {}, math.huge
        for at = 1, count do
            local info = facts.info[options[at]]
            local wait = info ~= nil and afford_seconds(info, stores) or 0
            seconds[at] = wait
            if from[at] > -math.huge and wait < quickest then
                quickest = wait
            end
        end
        local bound = math.max(limit, quickest)
        local left_out = {}
        for at = 1, count do
            if seconds[at] > bound then
                left_out[at] = true
            end
        end
        apply("afford", left_out, nil)
    end
    return out or scores
end

-- Whether a build site is refused (the `home` rule): the seat has no army
-- yet and the site, in 16.16 world units, is nearer the enemy start than
-- its own.
function opening.site_refused(me, site, type_index)
    if not opening.active or opening.rank < RANK.home or site == nil then
        return false
    end
    -- R43 round 7: an extractor goes where the metal is, forward or not (out-expanded losses: 6 extractors at
    -- minute 20 against 17).
    local info = type_index ~= nil and facts.info[type_index] or nil
    if info ~= nil and info.extractor then
        return false
    end
    if live_army(me) >= opening.army_size then
        return false
    end
    local own, enemy = starts()
    if own == nil or enemy == nil then
        return false
    end
    local x, z = site.x / 65536, site.z / 65536
    if distance(x, z, enemy.x, enemy.z) < distance(x, z, own.x, own.z) then
        opening.counts.home = opening.counts.home + 1
        return true
    end
    return false
end

-- One status-line part. Under `tempo` it ends with the decisions the tempo
-- moved and the last deficits read (none past its last minute, or with no
-- table).
function opening.status()
    local counts = opening.counts
    local text = string.format(
        "opening %s afford %s moved plant %d army %d metal %d floor %d dear %d late %d twin %d narrow %d spend %d pace %d afford %d refused home %d",
        opening.active and opening.value or "-", opening.afford_minutes > 0 and tostring(opening.afford_minutes) or "off",
        counts.plant, counts.army, counts.metal, counts.floor, counts.dear, counts.late, counts.twin, counts.narrow,
        counts.spend, counts.pace, counts.afford, counts.home)
    if opening.active and opening.rank >= RANK.tempo then
        local found = opening.deficits
        if opening.tempo == nil then
            text = text .. " tempo none"
        elseif found == nil then
            text = text .. string.format(" tempo %d", counts.tempo)
        else
            text = text .. string.format(" tempo %d extractor %.2f builder %.2f plant %.2f tech %.2f defence %.2f",
                counts.tempo, found.extractor, found.builder, found.plant, found.tech, found.defence)
        end
    end
    return text
end

return opening
