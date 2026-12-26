-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Defences and walls, placed where they count, and how many of them (R21;
-- README.md, "Defences and walls, placed where they count"). Brain 0.12's
-- seat held three quarters of its units as buildings, mostly cheap towers
-- (decision 71): its defences were 44% of its armed metal where strong
-- players keep 18% (R25's measure), and Classic's site search (place.lua) drops them on a
-- build grid round the builder. The rules here are three values of R12's
-- option `defence`, each keeping the rules of the one before it (the
-- ladder is defend.lua's: none, share, limit, sites, then R12's predict,
-- prepare and punish):
--
--   share  the share of the metal it has spent on defences and fighting
--          units that went to defences, and the share of its units that
--          are defences, follow what strong players keep on a map like
--          this one, learned from the archive
--          (train/skills/sites/siteshare.py): by the minute, the map's
--          numbers and the enemy's force the seat has seen. A defence on
--          the menu gains `SHARE_WEIGHT` times the mean of the two
--          deficits on its score, as the strategy split moves a category
--          (plan.lua): the network still picks the unit
--   limit  as the seat's units near the match's unit limit
--          (`game.unit_limit`), a pick that competes for army slots (a
--          defence, a wall or a fighting unit) is weighed by what it adds
--          per slot, its metal's worth: cheap towers and walls give way to
--          units that carry more metal into the slot
--   sites  a defence or a wall is placed by the site network
--          (`nets/sites.oann`, train/skills/sites): candidates are drawn
--          from the clouds the trainer drew its negatives from (round the
--          seat's start and its structures; round its defences for a wall),
--          each is a row of numbers (relief, the lane between the starts,
--          its width, cover by the seat's own defences, spacing; row), the
--          network scores them and a site is drawn from its softmax. And
--          walls, found by their numbers (cheap, armoured, unarmed, cannot
--          move), take a share of the draw while the seat has fewer of them
--          than strong players keep for its defences
--
-- With R12's `prepare` rule the defences it wants at the hold point are
-- sited by the same network, from a cloud round the hold point.
--
-- Nothing here names a unit, a mod or a map. A type is its numbers, a site
-- is its row, the targets come from `lua/placementtable.lua` (derived from
-- the recordings, so the committed package has none: `share` and the wall
-- rule then play as `limit`) and the network from `nets/sites.oann`. The
-- rules act at a network level only; a fault turns them off for the rest
-- of the match (printed once).

local enemy = require("enemy")
local stagger = require("stagger")
local facts = require("facts")
local required = require("required")
local rng = require("rng")
local routes = require("routes")
local rows = require("rows")
local sight = require("sight")
local defend = require("defend")

local placement = {}

local RANK = defend.RANK
placement.value = defend.DEFAULT
placement.rank = 0
placement.active = false
placement.disabled = false

-- A game minute in ticks.
local MINUTE = 1800

-- The site rows (train/skills/sites/siterows.py, the same formulas).
placement.CELL = 16
placement.NAMES = {
    "relief", "lower", "along", "off", "width", "route",
    "cover_n", "cover_metal", "from_start", "turret_gap", "crowd",
    "reach", "metal", "armour", "armed", "minute",
}
placement.COUNT = #placement.NAMES
placement.ROWS = 32
placement.RING = {
    {128, 0}, {91, 91}, {0, 128}, {-91, 91}, {-128, 0}, {-91, -91}, {0, -128}, {91, -91},
    {256, 0}, {181, 181}, {0, 256}, {-181, 181}, {-256, 0}, {-181, -181}, {0, -256}, {181, -181},
}
placement.RELIEF_SCALE = 32
placement.RELIEF_CAP = 2
placement.WIDTH_STEPS = 32
placement.WIDTH_SCALE = 1040
placement.OFF_UNIT = 32
placement.OFF_SCALE = 8
placement.COVER_CAP = 10
placement.COVER_METAL = 5
placement.START_SCALE = 2048
placement.START_CAP = 3
placement.GAP_SCALE = 256
placement.GAP_CAP = 4
placement.CROWD_RADIUS = 160
placement.CROWD_CAP = 8
placement.REACH_SCALE = 12
placement.METAL_SCALE = 12
placement.ARMOUR_SCALE = 8
placement.MINUTE_CAP = 60

-- The clouds the candidates come from.
placement.POOL_SHARE = 0.5
placement.NEAR_RADIUS = 512
placement.WALL_NEAR_LEAST = 32
placement.WALL_NEAR_MOST = 320
placement.POOL_LEAST = 1200
placement.POOL_MOST = 3200
placement.POOL_ROUTE = 0.5
placement.CLEAR = 32
-- Rounds of drawing before a cloud is given up on, and the legal candidates
-- a pick may fill the network's rows with.
placement.ROUNDS = 6
-- How many drawn sites are tried against the site check (16 each) and the
-- commander's and opening rules before the pick falls back to Classic's
-- search.
placement.TRIES = 6
-- The softmax temperature a site is drawn at: the network's own chances.
placement.TEMPERATURE = 1.0

-- The share rule: a defence's score gains SHARE_WEIGHT * deficit, held
-- within plus or minus SHARE_CAP (the logit of the share strong players keep
-- less the logit of the share the seat keeps); the seat's share is smoothed
-- by SMOOTH metal each way. The strategy split's weight (0.5, plan.lua) moves
-- the draw's odds half way to the target; a cumulative share chased that way
-- settles about two thirds of the way from where the network draws it (0.5
-- to about 0.41 with a target of 0.25), so the weight here is 1: the defences'
-- odds are scaled by the target's over the seat's. Once the mean deficit
-- is at or below minus SHARE_STOP (the seat's odds of a defence are e^0.2,
-- 1.2 times, the learned share's; e^0.7 before R43 round 32) no defence is
-- drawn at all, and a builder with no other option waits: the weighting
-- alone left the seat's share at 0.48 of its spending against strong
-- players' 0.23.
placement.SHARE_WEIGHT = 1.0
placement.SHARE_CAP = 2
placement.SHARE_STOP = 0.2
placement.SMOOTH = 100
placement.CHANCE_FLOOR = 0.02
-- The wall rule: with at least WALL_TURRETS of its own defences started, a
-- wall on the menu takes WALL_SHARE of the draw while the seat has started
-- fewer walls than the table keeps for its defences.
placement.WALL_TURRETS = 3
placement.WALL_SHARE = 0.2
-- R43 round 24 (decision 96): the walls' cap. Once the seat has started WALL_CAP times the walls strong players
-- keep for its defences, and at least WALL_LEAST, walls and fillers (placement.is_filler) are left out of the draw, unless nothing else would be
-- left. The lift above only ever added walls: in one mod, where a wall costs 20 metal, the production network
-- drew 106 in fourteen minutes, more metal than its army had. 0 turns it off (round 23's play).
placement.WALL_CAP = 2
placement.WALL_LEAST = 4
-- The lane's corridor (siterows.py `corridor`, the same numbers): past
-- BASE_EXEMPT world units along the lane from the seat's start and up to
-- CLEAR_SPAN of its length, the whole open width of a choke (at most
-- CHOKE_WIDTH, and CHOKE_MARGIN either side) and else CORRIDOR_HALF either
-- side of the lane is kept clear of the seat's structures that Classic's
-- search sites, so its units can leave the base (decision 71's watch of The
-- Pass). CLEAR_TRIES draws of Classic's search are made before a pick is
-- left with no site.
placement.BASE_EXEMPT = 768
placement.CLEAR_SPAN = 0.6
placement.CHOKE_WIDTH = 512
placement.CHOKE_MARGIN = 32
placement.CORRIDOR_HALF = 128
placement.CLEAR_TRIES = 6
-- The unit limit rule (maintainer, 2026-12-16: in half of the base game's
-- Lava Alley matches the seat sat at the limit's 250 units for the rest of
-- the match, 160 to 215 of them buildings, and could build no unit). A slot
-- is worth what its unit adds:
--   - from START of the limit's slots held, up to the limit, a pick that
--     competes for army slots gains WEIGHT * pressure * (the log of its
--     worth less the draw's mean), the worth being its metal, a twentieth of
--     it for what cannot fire, and, for a structure, shared by the structures
--     of its type the seat already has (a tower beside towers, a radar where
--     radar stands: worth / (1 + owned / REDUNDANT));
--   - the structures that only add to what stands (defences, walls, radars
--     and the like: kind `defence`, `wall` and `static`) may hold at most
--     STATIC_CAP of the slots: past it each such pick loses CAP_PENALTY, over
--     a ramp of CAP_RAMP of the slots, so the rest of the limit is left for
--     the army and the economy;
--   - with the seat within RECLAIM_FROM of the limit and its army under
--     ARMY_FLOOR of the slots, idle builders reclaim the least worth of those
--     structures (`placement.reclaim`; their worth, a type's count shared, is
--     up to three times as much beside the lane), so the plants can build
--     again; the builder is left to it (`construction` does not give it a
--     pick while it holds the order) for up to RECLAIM_GIVE_UP ticks.
placement.LIMIT_START = 0.3
placement.LIMIT_WEIGHT = 2.0
placement.UNARMED_WORTH = 0.05
placement.REDUNDANT = 6
placement.STATIC_CAP = 0.4
placement.CAP_RAMP = 0.1
placement.CAP_PENALTY = 4
placement.RECLAIM_FROM = 0.92
placement.ARMY_FLOOR = 0.3
placement.POWER_CAP = 0.15
placement.PLANT_CAP = 0.08
placement.WORKER_CAP = 0.08
placement.RECLAIM_KEEP_POWER = 24
placement.RECLAIM_EVERY = 150
placement.RECLAIM_PHASE = 11
placement.RECLAIM_BATCH = 3
placement.RECLAIM_KEEP = 6
placement.RECLAIM_REST = 900
placement.RECLAIM_GIVE_UP = 3600
placement.RECLAIM_LANE = 2
-- R43 round 6: near the limit a power structure (generator, converter, store) is weighed by what it makes per
-- slot on this map (facts.output_here: energy and metal, the energy at the package's best converter's rate)
-- against the best power option on the same menu: each below it shifts LIMIT_WEIGHT * pressure * log(its
-- output / the best's), its output held at OUTPUT_FLOOR of the best at least.
placement.OUTPUT_FLOOR = 0.05
placement.ENERGY_PER_METAL_DEFAULT = 60
-- Sensors (radar and sonar towers) are worth what they add: a sensor type is drawn only while fewer than
-- SENSOR_COVER of the seat's structures are inside the range of the sensors it has, and then by the share
-- not covered. Classic's search may not site a structure with DENSE_MAX or more of the seat's structures
-- within DENSE_RADIUS (shoulder to shoulder blocks leave no way out).
placement.SENSOR_COVER = 0.8
placement.SENSOR_FLOOR = 0.05
placement.SENSOR_LEAST = 8
placement.DENSE_RADIUS = 80
placement.DENSE_MAX = 5
placement.RECLAIM_LANE_SCALE = 512

placement.TRACE = false

placement.counts = {share = 0, walls = 0, limit = 0, output = 0, sites = 0, sited = 0, fallback = 0, refused = 0, hold = 0,
    cleared = 0, capped = 0, vetoed = 0, sensors = 0, reclaimed = 0, dense = 0, stopped = 0, wall_cap = 0}
placement.level = nil

local table_cache = nil
local table_loaded = false
local net_cache = nil
local net_loaded = false

local state = nil
local scan_cache = {tick = -1}
local type_kinds = {}
local wall_numbers = nil

local function distance(ax, az, bx, bz)
    return math.sqrt((ax - bx) * (ax - bx) + (az - bz) * (az - bz))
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

-- --- the package's table and network ---------------------------------------------------------------

-- The learned table (lua/placementtable.lua, written by siteshare.py pack):
-- the share's and the walls' weights, when it holds every input it reads.
-- Every value past `none` reads it: a package without it (or with one that
-- lacks an input) raises (required.lua, decision 83) instead of playing the
-- unit limit's rules alone.
local function load_table()
    if table_loaded then
        return table_cache
    end
    table_loaded = true
    local ok, found = pcall(require, "placementtable")
    if not ok or type(found) ~= "table" then
        required.fail("table", "placementtable")
    end
    if found.format ~= 1 or type(found.share) ~= "table"
        or type(found.share_inputs) ~= "table" or type(found.walls) ~= "table" or type(found.wall_inputs) ~= "table"
        or type(found.hinges) ~= "table" or #found.hinges ~= 4
        or #found.share ~= #found.share_inputs + 1 or #found.walls ~= #found.wall_inputs + 1 then
        error("learned: lua/placementtable.lua is not the table siteshare.py writes (format 1 with the share's and the walls' "
            .. "weights and inputs, and four hinges); the package cannot play defence " .. placement.value, 0)
    end
    table_cache = found
    return found
end

-- The site network (nets/sites.oann): the value `sites` and past it choose a
-- defence's or a wall's site with it. A package without it raises
-- (required.lua) instead of playing Classic's site search.
local function load_net()
    if net_loaded then
        return net_cache
    end
    net_loaded = true
    local ok, net = pcall(brain.network, "sites")
    if not ok or net == nil then
        required.fail("network", "sites")
    end
    net_cache = net
    return net_cache
end

-- --- options ---------------------------------------------------------------------------------------

function placement.reset()
    table_cache, table_loaded, net_cache, net_loaded = nil, false, nil, false
    state = nil
    scan_cache = {tick = -1}
    type_kinds = {}
    wall_numbers = nil
    placement.seen_state = nil
    placement.units_now = nil
    placement.pressure_now = nil
end

-- Reads the options (plan.setup), after defend.setup has read `defence`.
-- `network` is whether the level draws from the network: at any other level
-- no rule runs.
function placement.setup(options, network)
    placement.reset()
    placement.value = defend.value
    placement.rank = defend.rank
    placement.active = network == true and placement.rank >= RANK.share
    placement.disabled = false
    placement.counts = {share = 0, walls = 0, limit = 0, output = 0, sites = 0, sited = 0, fallback = 0, refused = 0, hold = 0,
        cleared = 0, capped = 0, vetoed = 0, sensors = 0, reclaimed = 0, dense = 0, stopped = 0, wall_cap = 0}
    placement.level = nil
    placement.resting = {}
    placement.reclaimers = {}
    -- What the value reads is loaded when the seat starts, so a package that
    -- lacks it is refused there and never plays without it.
    if placement.active then
        load_table()
        if placement.rank >= RANK.sites then
            load_net()
        end
    end
end

function placement.share_on()
    return placement.active and not placement.disabled and placement.rank >= RANK.share
end

function placement.limit_on()
    return placement.active and not placement.disabled and placement.rank >= RANK.limit
end

function placement.sites_on()
    return placement.active and not placement.disabled and placement.rank >= RANK.sites
end

-- Tests give the module a table and a network of their own, and read and
-- set its match state.
function placement.use_table(model)
    table_cache, table_loaded = model, true
end

function placement.use_net(net)
    net_cache, net_loaded = net, true
end

function placement.state_for_tests()
    if state == nil then
        state = {own = {x = 0, z = 0}, others = {}, lane = nil, asked = true}
    end
    return state
end

function placement.fault(problem)
    if not placement.disabled then
        placement.disabled = true
        print("placement: turned off: " .. tostring(problem))
    end
end

-- --- a type's kind, from its numbers ---------------------------------------------------------------

-- The longest range among a type's armed weapons (R16's reach), 0 for a
-- type that cannot fire.
function placement.reach_of(info)
    local reach = 0
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local values = info.slots ~= nil and info.slots[slot] or nil
        if values ~= nil and (values[1] or 0) > 0 and values[1] <= 32766 and ((values[4] or 0) > 0 or (values[10] or 0) > 0) then
            reach = math.max(reach, values[1])
        end
    end
    return reach
end

-- A wall's two limits, from the structures players can build (R16's rule,
-- kinds.py): cheap is the lower quartile of their metal and armoured ten
-- times the median of their health per metal. Read once the menus are.
local function wall_limits()
    if wall_numbers ~= nil then
        return wall_numbers
    end
    if not facts.menus_ready then
        return nil
    end
    local built = {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info ~= nil and info.is_builder then
            for _, made in ipairs(info.menu or {}) do
                built[made] = true
            end
        end
    end
    local metals, ratios = {}, {}
    for index in pairs(built) do
        local info = facts.info[index]
        if info ~= nil and not info.mobile and info.cost_m > 0 then
            metals[#metals + 1] = info.cost_m
            ratios[#ratios + 1] = info.values.max_damage / info.cost_m
        end
    end
    table.sort(metals)
    table.sort(ratios)
    local count = #metals
    if count == 0 then
        wall_numbers = {metal = 0, armour = math.huge, built = built}
        return wall_numbers
    end
    local median
    if count % 2 == 1 then
        median = ratios[(count + 1) // 2]
    else
        median = (ratios[count // 2] + ratios[count // 2 + 1]) / 2
    end
    wall_numbers = {metal = metals[math.min(count, math.floor(0.25 * count) + 1)], armour = 10 * median, built = built}
    return wall_numbers
end

-- "defence" (armed, cannot move), "wall" (cheap, armoured and unarmed, a
-- structure that makes, stores, builds and senses nothing), "static" (any
-- other structure that adds only to what stands: it senses, or does
-- nothing a seat's income, builders or army depend on), "army" (an armed
-- unit that moves and builds nothing) or nil.
function placement.kind_of(type_index)
    local cached = type_kinds[type_index]
    if cached ~= nil then
        return cached or nil
    end
    local info = facts.info[type_index]
    local found = false
    if info ~= nil then
        local role = enemy.role_of(type_index)
        local values = info.values
        -- R43 round 9: a radar or sonar tower makes as much energy as it uses (3.1c's radar: 5 and 5), which
        -- the roles read as economy; it is a sensor, a structure that only adds to what stands.
        local net_energy = (values.energy_make or 0) - math.max(0, values.energy_use or 0)
        if placement.SENSOR_R9 and role == "economy" and not info.mobile and info.dps <= 0 and net_energy <= 1
            and placement.sensor_range(info) >= enemy.SENSOR_DISTANCE and (values.extracts_metal or 0) <= 0
            and (info.makes or 0) <= 0 and (values.wind_generator or 0) <= 0 and (values.tidal_generator or 0) <= 0
            and (values.energy_storage or 0) < enemy.STORAGE and (values.metal_storage or 0) < enemy.STORAGE then
            role = "intel"
        end
        if role == "defence" then
            found = "defence"
        elseif info.mobile and not info.is_commander and not info.is_builder and placement.reach_of(info) > 0 then
            found = "army"
        elseif role == "other" and not info.mobile and info.cost_m > 0 and not info.is_builder then
            local limits = wall_limits()
            if limits ~= nil and limits.built[type_index] and info.cost_m <= limits.metal
                and info.values.max_damage >= limits.armour * info.cost_m then
                found = "wall"
            else
                found = "static"
            end
        elseif role == "intel" and not info.mobile and info.cost_m > 0 then
            found = "static"
        elseif role == "economy" and not info.mobile and not info.extractor and not info.is_builder and info.cost_m > 0 then
            -- Generators, converters and stores: what the seat needs of them is its economy's; a field of them
            -- is slots (an extractor stands where the metal is, and is no kind).
            found = "power"
        elseif role == "factory" and not info.mobile and info.cost_m > 0 then
            -- Plants and the builders that move: what leaving the defences out of a draw would otherwise
            -- fill the slots with.
            found = "plant"
        elseif role == "builder" and info.mobile and not info.is_commander then
            found = "worker"
        end
    end
    if facts.menus_ready then
        type_kinds[type_index] = found
    end
    return found or nil
end

function placement.is_defence(type_index)
    return placement.kind_of(type_index) == "defence"
end

function placement.is_wall(type_index)
    return placement.kind_of(type_index) == "wall"
end

-- The numbers of the type being placed (siterows.Kind.numbers).
function placement.kind_numbers(type_index)
    local info = facts.info[type_index]
    if info == nil then
        return 0, 0, 0, 0
    end
    local reach = placement.reach_of(info)
    local metal = math.max(0, info.cost_m)
    local health = math.max(0, info.values.max_damage)
    return math.log(1 + reach, 2) / placement.REACH_SCALE,
        math.log(1 + metal, 2) / placement.METAL_SCALE,
        math.log(1 + health / math.max(1, metal), 2) / placement.ARMOUR_SCALE,
        reach > 0 and 1 or 0
end

-- --- what the seat has now -------------------------------------------------------------------------

-- The seat's own units read once a tick: its structures (places, with the
-- defences' reach and metal), the metal of its finished defences and
-- fighting units, and its counts of started defences and walls (econ.lua).
-- How far a sensor type sees (radar or sonar), 0 for any other structure.
function placement.sensor_range(info)
    local values = info.values or {}
    return math.max(values.radar_distance or 0, values.sonar_distance or 0)
end

-- The share of the seat's structures inside the range of a sensor it has finished; 0 with none, or with fewer
-- than SENSOR_LEAST structures (there is nothing to cover yet).
function placement.sensor_cover(scan)
    local structures, sensors = scan.structures, scan.sensors
    if #sensors == 0 or #structures < placement.SENSOR_LEAST then
        return 0
    end
    local covered = 0
    for _, at in ipairs(structures) do
        for _, sensor in ipairs(sensors) do
            if distance(at[1], at[2], sensor[1], sensor[2]) <= sensor[3] then
                covered = covered + 1
                break
            end
        end
    end
    return covered / #structures
end

-- R43 round 9: a sensor's site must add cover: it is refused when fewer than SENSOR_ADD_LEAST of the seat's
-- structures, or fewer than SENSOR_ADD_SHARE of those no sensor covers, would come inside its range.
-- Measurement switch (the round 9 split in one mod): false plays round 8's sensor rules.
placement.SENSOR_R9 = true
placement.SENSOR_ADD_LEAST = 2
placement.SENSOR_ADD_SHARE = 0.1
placement.counts_sensor_refused = 0

function placement.sensor_site_refused(me, site, type_index)
    local info = facts.info[type_index]
    local range = info ~= nil and not info.mobile and placement.sensor_range(info) or 0
    if not placement.SENSOR_R9 or range <= 0 or site == nil or placement.kind_of(type_index) ~= "static" then
        return false
    end
    local scan = placement.scan(me, me.tick or 0)
    -- A site is in 16.16 world units, as opening.site_refused reads it.
    local sx, sz = site.x / 65536, site.z / 65536
    local uncovered, added = 0, 0
    for _, at in ipairs(scan.structures) do
        local seen = false
        for _, sensor in ipairs(scan.sensors) do
            if distance(at[1], at[2], sensor[1], sensor[2]) <= sensor[3] then
                seen = true
                break
            end
        end
        if not seen then
            uncovered = uncovered + 1
            if distance(at[1], at[2], sx, sz) <= range then
                added = added + 1
            end
        end
    end
    if added >= placement.SENSOR_ADD_LEAST and added >= placement.SENSOR_ADD_SHARE * uncovered then
        return false
    end
    placement.counts_sensor_refused = placement.counts_sensor_refused + 1
    return true
end

function placement.scan(me, tick)
    if scan_cache.tick == tick and scan_cache.me == me then
        return scan_cache
    end
    local structures, defences, standing, mobile, count = {}, {}, 0, 0, 0
    local by_type, statics, army, builders, held = {}, 0, 0, {}, {}
    local power, plants, workers = 0, 0, 0
    local sensors = {}
    local list = me:units()
    for index = 1, #list do
        local unit = list[index]
        local type_index = unit.type_index or 0
        local info = facts.info[type_index]
        if info ~= nil and unit.x ~= nil then
            count = count + 1
            by_type[type_index] = (by_type[type_index] or 0) + 1
            local x, z = facts.number_of(unit.x), facts.number_of(unit.z)
            local done = unit.finished == true or unit.finished == 1
            if not info.mobile then
                structures[#structures + 1] = {x, z}
                local kind = placement.kind_of(type_index)
                if kind == "defence" then
                    defences[#defences + 1] = {x, z, placement.reach_of(info), info.cost_m}
                    if done then
                        standing = standing + info.cost_m
                    end
                end
                if kind == "defence" or kind == "wall" or kind == "static" then
                    statics = statics + 1
                end
                if kind == "power" then
                    power = power + 1
                end
                if kind == "plant" then
                    plants = plants + 1
                end
                -- R43 round 9: a sensor being built covers as one standing does, so that builders do not start
                -- one after another before the first is up (round 8: 40 a match in one mod, each in 18 others' range).
                if kind == "static" and (done or placement.SENSOR_R9) then
                    local range = placement.sensor_range(info)
                    if range > 0 then
                        sensors[#sensors + 1] = {x, z, range}
                    end
                end
                if done and (kind == "defence" or kind == "wall" or kind == "static" or kind == "power") then
                    held[#held + 1] = {unit = unit, type_index = type_index, x = x, z = z, kind = kind}
                end
            elseif placement.kind_of(type_index) == "army" then
                army = army + 1
                if done then
                    mobile = mobile + info.cost_m
                end
            elseif placement.kind_of(type_index) == "worker" then
                workers = workers + 1
                if info.is_builder and not info.is_commander and done and (info.values.worker_time or 0) > 0 then
                    builders[#builders + 1] = {unit = unit, x = x, z = z}
                end
            elseif info.is_builder and not info.is_commander and done and (info.values.worker_time or 0) > 0 then
                builders[#builders + 1] = {unit = unit, x = x, z = z}
            end
        end
    end
    scan_cache = {tick = tick, me = me, structures = structures, defences = defences, standing = standing,
        mobile = mobile, units = count, by_type = by_type, statics = statics, power = power, plants = plants, workers = workers, army = army,
        builders = builders,
        held = held, sensors = sensors}
    return scan_cache
end

-- The metal of the enemy's finished fighting units the seat remembers: what
-- it has seen and not seen die (the archive's measure is the same, from the
-- moment the seat's sight reaches a unit).
function placement.seen_metal(tick)
    local cached = placement.seen_state
    if tick ~= nil and cached ~= nil and cached.tick == tick then
        return cached.metal
    end
    local metal = 0
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 then
            local role = enemy.role_of(entry.type)
            if role == "army" or role == "air" or role == "ship" then
                local info = facts.info[entry.type]
                if info ~= nil then
                    metal = metal + math.max(0, info.cost_m)
                end
            end
        end
    end
    if tick ~= nil then
        placement.seen_state = {tick = tick, metal = metal}
    end
    return metal
end

-- --- the learned targets ---------------------------------------------------------------------------

local function logit(share)
    local held = clamp(share, placement.CHANCE_FLOOR, 1 - placement.CHANCE_FLOOR)
    return math.log(held / (1 - held))
end

-- The minute in six pieces, held at the table's last minute
-- (siteshare.py `time_inputs`).
local function time_pieces(model, minute)
    local held = clamp(minute, 0, model.until_minute)
    local out = {held / 10, math.log(1 + held)}
    for _, hinge in ipairs(model.hinges) do
        out[#out + 1] = math.max(0, held - hinge) / 10
    end
    return out
end

-- The map's metal for each seat (siteshare.py `map_inputs`): the raw numbers
-- as facts.lua reads them, water in percent.
local MAP_NAMES = {"metal_per_seat", "patches_per_seat", "area_per_seat", "surface_metal", "water", "seats"}

local function map_pieces(map)
    local seats = math.max(1, map.seats or 0)
    return {
        math.log(1 + math.max(0, map.metal_total or 0) / seats),
        math.log(1 + math.max(0, map.metal_patches or 0) / seats),
        math.log(1 + math.max(0, map.map_area or 0) / seats),
        math.log(1 + math.max(0, map.surface_metal or 0)),
        (map.water_share or 0) / 100,
        math.log(seats),
    }
end

local function linear(weights, inputs)
    local total = weights[#inputs + 1]
    for at = 1, #inputs do
        total = total + weights[at] * inputs[at]
    end
    return total
end

-- Every number the share can read, by name (siteshare.py `named_inputs`):
-- the minute in six pieces, the map's, the map's times the minute's first
-- two pieces, and the force the seat has seen against its own.
function placement.named_inputs(model, minute, map, seen, mobile)
    local time = time_pieces(model, minute)
    local values = {minute = time[1], log_minute = time[2]}
    for at, hinge in ipairs(model.hinges) do
        values["after_" .. hinge] = time[2 + at]
    end
    local place = map_pieces(map)
    for at, name in ipairs(MAP_NAMES) do
        values[name] = place[at]
        values[name .. "_by_minute"] = place[at] * time[1]
        values[name .. "_by_log_minute"] = place[at] * time[2]
    end
    values.seen = math.log(1 + math.max(0, seen) / 100)
    values.seen_ratio = math.log((math.max(0, seen) + 100) / (math.max(0, mobile) + 100))
    return values
end

-- The inputs the table names, in its order.
function placement.share_inputs(model, minute, map, seen, mobile)
    local values = placement.named_inputs(model, minute, map, seen, mobile)
    local inputs = {}
    for at, name in ipairs(model.share_inputs) do
        local value = values[name]
        if value == nil then
            error("the share table reads an input this brain does not make: " .. tostring(name))
        end
        inputs[at] = value
    end
    return inputs
end

-- The share of the metal spent on defences and fighting units that strong
-- players put into defences in a state like this one.
function placement.target_share(model, minute, map, seen, mobile)
    local inputs = placement.share_inputs(model, minute, map, seen, mobile)
    local value = linear(model.share, inputs)
    return 1 / (1 + math.exp(-value))
end

-- The share of its units that strong players hold as defences in a state
-- like this one (siteshare.py's `count`), or nil when the table has none.
function placement.target_count(model, minute, map, seen, mobile)
    if type(model.count) ~= "table" then
        return nil
    end
    local inputs = placement.share_inputs(model, minute, map, seen, mobile)
    local value = linear(model.count, inputs)
    return 1 / (1 + math.exp(-value))
end

-- The walls strong players keep for their defences: the table's weights on
-- the log of the defences started and the minute's pieces.
function placement.wall_inputs(model, minute, defences_started)
    local time = time_pieces(model, minute)
    local inputs = {math.log(1 + math.max(0, defences_started))}
    for _, value in ipairs(time) do
        inputs[#inputs + 1] = value
    end
    return inputs
end

function placement.target_walls(model, minute, defences_started)
    local value = linear(model.walls, placement.wall_inputs(model, minute, defences_started))
    return math.max(0, math.exp(value) - 1)
end

-- Builds started by type (econ.lua), summed over the types of a kind.
-- A filler for the walls' cap: a wall, or a structure that only adds to what stands, with no role but "other",
-- as cheap as a wall may be. One mod's walls hold ten times their metal in health where 3.1c's hold hundreds,
-- so they read as such structures, not as walls.
function placement.is_filler(type_index)
    local kind = placement.kind_of(type_index)
    if kind == "wall" then
        return true
    end
    if kind ~= "static" or enemy.role_of(type_index) ~= "other" then
        return false
    end
    local limits = wall_limits()
    local info = facts.info[type_index]
    return limits ~= nil and info ~= nil and info.cost_m <= limits.metal
end

local function started_fillers()
    local econ = require("econ")
    local total = 0
    for type_index, count in pairs(econ.started) do
        if count > 0 and placement.is_filler(type_index) then
            total = total + count
        end
    end
    return total
end

local function started_of(kind)
    local econ = require("econ")
    local total = 0
    for type_index, count in pairs(econ.started) do
        if count > 0 and placement.kind_of(type_index) == kind then
            total = total + count
        end
    end
    return total
end

-- The metal the seat has spent so far on defences and on fighting units,
-- by the builds it has started (econ.lua), as the archive's series count
-- them (siteextract.py `started_defence` and `started_army`).
function placement.spent()
    local econ = require("econ")
    local defences, army = 0, 0
    for type_index, count in pairs(econ.started) do
        if count > 0 then
            local kind = placement.kind_of(type_index)
            if kind == "defence" then
                defences = defences + count * facts.info[type_index].cost_m
            elseif kind == "army" then
                army = army + count * facts.info[type_index].cost_m
            end
        end
    end
    return defences, army
end

-- --- steering the draw -----------------------------------------------------------------------------

-- The defence kinds' lift: the options of `kind` together take `share` of
-- the draw while they hold less (a new list of the offsets), as defend.lua
-- lifts defences. Returns nil when nothing moves.
local function lift_kind(options, scores, kind, share)
    local best = -math.huge
    for at = 1, #scores do
        if scores[at] > best then
            best = scores[at]
        end
    end
    if best == -math.huge then
        return nil
    end
    local total, mass, any = 0, 0, false
    for at = 1, #scores do
        if scores[at] > -math.huge then
            local weight = math.exp(scores[at] - best)
            total = total + weight
            if placement.kind_of(options[at]) == kind then
                mass = mass + weight
                any = true
            end
        end
    end
    if not any or total <= 0 then
        return nil
    end
    local held = mass / total
    if held >= share or held <= 0 then
        return nil
    end
    return math.log(share / (1 - share)) - math.log(held / (1 - held))
end

-- The match's unit limit (`game.unit_limit`, nil outside a match); a test
-- sets `placement.limit_override` (false for none).
placement.limit_override = nil

function placement.unit_limit()
    if placement.limit_override ~= nil then
        return placement.limit_override or nil
    end
    return game ~= nil and game.unit_limit or nil
end

-- The unit limit's pressure: 0 below LIMIT_START of the slots held, 1 at
-- the limit.
function placement.pressure(count, limit)
    if type(limit) ~= "number" or limit <= 0 then
        return 0
    end
    return clamp((count / limit - placement.LIMIT_START) / (1 - placement.LIMIT_START), 0, 1)
end

-- Energy for one metal at the package's best converter: the least energy use per metal made among the
-- structures that make metal from energy, read once from their numbers.
local energy_per_metal = nil

function placement.energy_per_metal()
    if energy_per_metal == nil then
        energy_per_metal = placement.ENERGY_PER_METAL_DEFAULT
        for index = 1, facts.count or 0 do
            local info = facts.info[index]
            local values = info ~= nil and info.values or nil
            local made = values ~= nil and ((values.metal_make or 0) + (info.makes or 0)) or 0
            if values ~= nil and not info.mobile and made > 0 and (values.energy_use or 0) > 0
                and (values.extracts_metal or 0) == 0 then
                energy_per_metal = math.min(energy_per_metal, values.energy_use / made)
            end
        end
    end
    return energy_per_metal
end

-- What a power structure makes on this map, in metal a second.
function placement.output_of(type_index)
    local energy, _, _, metal = facts.output_here(type_index)
    -- R43 round 9: a converter's metal is paid for with energy, at the best converter's rate nothing is
    -- left over (round 6 counted the metal alone, worth three solar plants).
    local info = facts.info[type_index]
    local burns = 0
    if info ~= nil and info.maker and (info.values.energy_use or 0) > 0 then
        burns = info.values.energy_use / placement.energy_per_metal()
    elseif info ~= nil and (info.values.energy_use or 0) > 0 then
        -- Energy a structure uses comes off what it makes (a radar tower nets nothing).
        energy = energy - info.values.energy_use
    end
    return math.max(0, math.max(0, metal) + math.max(0, energy) / placement.energy_per_metal() - burns)
end

-- What a pick adds per unit slot: its metal, a twentieth of it for what
-- cannot fire, and for a structure shared by the `owned` of its type.
function placement.worth(type_index, owned)
    local info = facts.info[type_index]
    if info == nil then
        return 1
    end
    local worth = math.max(1, info.cost_m)
    if placement.reach_of(info) <= 0 then
        worth = math.max(1, worth * placement.UNARMED_WORTH)
    end
    -- A structure that only adds to what stands is worth less for each of its type the seat has.
    if (not info.mobile or placement.kind_of(type_index) == "worker") and owned ~= nil and owned > 0 then
        worth = math.max(1, worth / (1 + owned / placement.REDUNDANT))
    end
    return worth
end

local function steer_scores(decision, scores, me)
    local tick = me.tick or 0
    local options = decision.options
    local count = #scores
    local out = nil
    local function shift(at, amount)
        if out == nil then
            out = {}
            for index = 1, count do
                out[index] = scores[index]
            end
        end
        out[at] = out[at] + amount
    end
    local model = load_table()
    local minute = tick / MINUTE
    local seen_scan = placement.scan(me, tick)
    -- The seat's share and the rules that act on it.
    if model ~= nil and placement.share_on() then
        local spent_defence, spent_army = placement.spent()
        local mobile = seen_scan.mobile
        local seat_share = (spent_defence + placement.SMOOTH) / (spent_defence + spent_army + 2 * placement.SMOOTH)
        local seen_force = placement.seen_metal(tick)
        local target = placement.target_share(model, minute, facts.map or {}, seen_force, mobile)
        -- Each share is read once there is something to read it from (the share of nothing says nothing); the
        -- deficit is the mean of those read: the metal's, and the units the defences take (it is what the limit fills).
        local deficits = {}
        if spent_defence + spent_army >= (model.least_armed or 0) then
            deficits[#deficits + 1] = clamp(logit(target) - logit(seat_share), -placement.SHARE_CAP, placement.SHARE_CAP)
        end
        local count_target = placement.target_count(model, minute, facts.map or {}, seen_force, mobile)
        local count_share = nil
        if count_target ~= nil then
            local k = model.count_smooth or 10
            count_share = (#seen_scan.defences + k) / (seen_scan.units + 2 * k)
            if seen_scan.units >= (model.least_units or 0) then
                deficits[#deficits + 1] = clamp(logit(count_target) - logit(count_share), -placement.SHARE_CAP,
                    placement.SHARE_CAP)
            end
        end
        local deficit = 0
        for _, one in ipairs(deficits) do
            deficit = deficit + one / #deficits
        end
        placement.level = {share = seat_share, target = target, count = count_share, count_target = count_target,
            deficit = deficit}
        -- While R12's prepare rule is building the hold point's defences,
        -- its lift is the draw's (defend.lua).
        if not defend.building_now(me) then
            local moved, stopped = false, false
            for at = 1, count do
                if scores[at] > -math.huge and placement.is_defence(options[at]) then
                    shift(at, placement.SHARE_WEIGHT * deficit)
                    -- Far over its share (its odds at least e^SHARE_STOP the learned share's): no more defences
                    -- are drawn until the army has caught up.
                    if deficit <= -placement.SHARE_STOP then
                        out[at] = -math.huge
                        stopped = true
                    end
                    moved = true
                end
            end
            if moved then
                placement.counts.share = placement.counts.share + 1
            end
            if stopped then
                placement.counts.stopped = placement.counts.stopped + 1
            end
        end
        -- Walls: a share of the draw while the seat has fewer than strong
        -- players keep for its defences, and none past the walls' cap.
        if placement.sites_on() then
            local turrets = started_of("defence")
            local wanted = 0
            if turrets >= placement.WALL_TURRETS then
                wanted = placement.target_walls(model, minute, turrets)
            end
            if placement.WALL_CAP > 0
                and started_fillers() >= math.max(placement.WALL_LEAST, placement.WALL_CAP * wanted) then
                local from = out or scores
                local capped, kept = {}, false
                for at = 1, count do
                    if from[at] > -math.huge then
                        if placement.is_filler(options[at]) then
                            capped[at] = true
                        else
                            kept = true
                        end
                    end
                end
                if kept and next(capped) ~= nil then
                    local next_scores = {}
                    for at = 1, count do
                        next_scores[at] = capped[at] and -math.huge or from[at]
                    end
                    out = next_scores
                    placement.counts.wall_cap = placement.counts.wall_cap + 1
                end
            end
            if turrets >= placement.WALL_TURRETS then
                if started_of("wall") < wanted then
                    local lifted = out or scores
                    local offset = lift_kind(options, lifted, "wall", placement.WALL_SHARE)
                    if offset ~= nil then
                        for at = 1, count do
                            if lifted[at] > -math.huge and placement.is_wall(options[at]) then
                                shift(at, offset)
                            end
                        end
                        placement.counts.walls = placement.counts.walls + 1
                    end
                end
            end
        end
    end
    -- The unit limit: what a pick adds per slot.
    if placement.limit_on() then
        local limit = placement.unit_limit()
        local pressure = placement.pressure(seen_scan.units, limit)
        placement.pressure_now = pressure
        placement.units_now = {units = seen_scan.units, limit = limit}
        if pressure > 0 then
            local current = out or scores
            local outputs, best_output = {}, 0
            for at = 1, count do
                if current[at] > -math.huge and placement.kind_of(options[at]) == "power" then
                    outputs[at] = placement.output_of(options[at])
                    best_output = math.max(best_output, outputs[at])
                end
            end
            if best_output > 0 then
                local moved = false
                for at, made in pairs(outputs) do
                    if made < best_output then
                        local kept = math.max(made, placement.OUTPUT_FLOOR * best_output)
                        shift(at, placement.LIMIT_WEIGHT * pressure * math.log(kept / best_output))
                        moved = true
                    end
                end
                if moved then
                    placement.counts.output = (placement.counts.output or 0) + 1
                end
            end
        end
        if pressure > 0 then
            local current = out or scores
            local best = -math.huge
            for at = 1, count do
                if current[at] > best then
                    best = current[at]
                end
            end
            local weights, logs, total, mean = {}, {}, 0, 0
            for at = 1, count do
                if current[at] > -math.huge and placement.kind_of(options[at]) ~= nil then
                    weights[at] = math.exp(current[at] - best)
                    logs[at] = math.log(placement.worth(options[at], seen_scan.by_type[options[at]]))
                    total = total + weights[at]
                    mean = mean + weights[at] * logs[at]
                end
            end
            if total > 0 then
                mean = mean / total
                -- What the moved options hold together is kept: what the
                -- dear ones gain the cheap ones give.
                local shifts, after = {}, 0
                for at, weight in pairs(weights) do
                    shifts[at] = placement.LIMIT_WEIGHT * pressure * (logs[at] - mean)
                    after = after + weight * math.exp(shifts[at])
                end
                local keep = math.log(after / total)
                for at, amount in pairs(shifts) do
                    shift(at, amount - keep)
                end
                placement.counts.limit = placement.counts.limit + 1
            end
        end
        -- A sensor is worth what it adds: the share of the seat's structures no sensor of its own sees. Once
        -- SENSOR_COVER of them are seen, no more are drawn.
        do
            local cover = placement.sensor_cover(seen_scan)
            if cover > 0 then
                local moved, closed = false, false
                for at = 1, count do
                    local info = facts.info[options[at]]
                    if scores[at] > -math.huge and info ~= nil and placement.kind_of(options[at]) == "static"
                        and placement.sensor_range(info) > 0 then
                        shift(at, math.log(math.max(placement.SENSOR_FLOOR, 1 - cover)))
                        moved = true
                        if cover >= placement.SENSOR_COVER then
                            out[at] = -math.huge
                            closed = true
                        end
                    end
                end
                if moved then
                    placement.counts.sensors = placement.counts.sensors + 1
                end
                if closed then
                    placement.counts.vetoed = placement.counts.vetoed + 1
                end
            end
        end
        -- The structures that only add to what stands may hold at most STATIC_CAP of the slots.
        if type(limit) == "number" and limit > 0 then
            local over = clamp((seen_scan.statics - placement.STATIC_CAP * limit) / (placement.CAP_RAMP * limit), 0, 1)
            if over > 0 then
                local moved = false
                for at = 1, count do
                    local kind = placement.kind_of(options[at])
                    if scores[at] > -math.huge and (kind == "defence" or kind == "wall" or kind == "static") then
                        shift(at, -placement.CAP_PENALTY * over)
                        moved = true
                    end
                end
                if moved then
                    placement.counts.capped = placement.counts.capped + 1
                end
            end
            for _, cap in ipairs({{"power", seen_scan.power, placement.POWER_CAP}, {"plant", seen_scan.plants, placement.PLANT_CAP},
                {"worker", seen_scan.workers, placement.WORKER_CAP}}) do
                local over_kind = clamp((cap[2] - cap[3] * limit) / (placement.CAP_RAMP * limit), 0, 1)
                if over_kind > 0 then
                    local moved = false
                    for at = 1, count do
                        if scores[at] > -math.huge and placement.kind_of(options[at]) == cap[1] then
                            shift(at, -placement.CAP_PENALTY * over_kind)
                            moved = true
                        end
                    end
                    if moved then
                        placement.counts.capped = placement.counts.capped + 1
                    end
                end
            end
            -- The army's slots are kept: while the seat's units and the army it still lacks of ARMY_FLOOR of the
            -- slots fill the limit, no defence, wall, static, power or plant structure and no builder unit is drawn (a builder waits, and
            -- its factories and extractors go on).
            if seen_scan.army < placement.ARMY_FLOOR * limit
                and seen_scan.units + (placement.ARMY_FLOOR * limit - seen_scan.army) >= limit then
                local moved = false
                for at = 1, count do
                    local kind = placement.kind_of(options[at])
                    if scores[at] > -math.huge and (kind == "defence" or kind == "wall" or kind == "static" or kind == "power"
                        or kind == "plant" or kind == "worker") then
                        shift(at, 0)
                        out[at] = -math.huge
                        moved = true
                    end
                end
                if moved then
                    placement.counts.vetoed = placement.counts.vetoed + 1
                end
            end
        end
    end
    return out or scores
end

-- The draw's scores with the share, the walls and the unit limit applied (a
-- new list), or the same list; called after defend.steer (choice.lua).
function placement.steer(decision, scores, me)
    if decision == nil or scores == nil or not placement.active or placement.disabled then
        return scores
    end
    local ok, out = pcall(steer_scores, decision, scores, me)
    if not ok then
        placement.fault(out)
        return scores
    end
    return out
end

-- --- reclaiming what the slots cannot hold --------------------------------------------------------------

placement.resting = {}
-- The builders told to reclaim, by their id: the tick of the order.
placement.reclaimers = {}

-- The structures of the seat that only add to what stands, finished, the
-- least worth first: those of a type the seat has more than RECLAIM_KEEP of,
-- by their worth shared by what the seat owns of the type, the most owned
-- first among equals (a mine field, radar over radar, towers beside towers).
function placement.reclaim_targets(scan)
    local found = {}
    for _, entry in ipairs(scan.held) do
        local owned = scan.by_type[entry.type_index] or 0
        local keep = entry.kind == "power" and placement.RECLAIM_KEEP_POWER or placement.RECLAIM_KEEP
        if owned > keep then
            local value = placement.worth(entry.type_index, owned)
            -- Nearer a lane the enemy comes by, a structure is worth more.
            if state ~= nil and state.lane ~= nil then
                local _, _, off = placement.foot(state.lane, entry.x, entry.z)
                if off ~= nil then
                    value = value * (1 + placement.RECLAIM_LANE * math.exp(-off / placement.RECLAIM_LANE_SCALE))
                end
            end
            found[#found + 1] = {entry = entry, owned = owned, value = value}
        end
    end
    table.sort(found, function(a, b)
        if a.value ~= b.value then
            return a.value < b.value
        end
        if a.owned ~= b.owned then
            return a.owned > b.owned
        end
        return (a.entry.unit.id or 0) < (b.entry.unit.id or 0)
    end)
    return found
end

-- With the seat within RECLAIM_FROM of the unit limit and its army under
-- ARMY_FLOOR of the slots, idle builders (not the commander) reclaim the
-- least worth of those structures, at most RECLAIM_BATCH a beat, so the
-- plants can build units again. A structure ordered reclaimed is left
-- alone for RECLAIM_REST ticks.
function placement.reclaim(me, tick)
    if not placement.limit_on() or stagger.of(tick) % placement.RECLAIM_EVERY ~= placement.RECLAIM_PHASE then
        return
    end
    local limit = placement.unit_limit()
    if type(limit) ~= "number" or limit <= 0 then
        return
    end
    local scan = placement.scan(me, tick)
    -- A builder that finished its reclaim is free (construction takes it); one that has been at it for
    -- RECLAIM_GIVE_UP ticks, its target out of reach, is stopped.
    local found = {}
    for _, builder in ipairs(scan.builders) do
        local id = builder.unit.id
        local ordered = placement.reclaimers[id]
        if ordered ~= nil then
            found[id] = true
            if builder.unit:head_order() ~= "ReclaimUnit" then
                placement.reclaimers[id] = nil
            elseif tick - ordered >= placement.RECLAIM_GIVE_UP then
                builder.unit:stop()
                placement.reclaimers[id] = nil
            end
        end
    end
    for id in pairs(placement.reclaimers) do
        if not found[id] then
            placement.reclaimers[id] = nil
        end
    end
    if scan.units < placement.RECLAIM_FROM * limit or scan.army >= placement.ARMY_FLOOR * limit then
        return
    end
    local idle = {}
    for _, builder in ipairs(scan.builders) do
        local present, _, quiet = builder.unit:head_order()
        if present == nil or quiet == true then
            idle[#idle + 1] = builder
        end
    end
    if #idle == 0 then
        return
    end
    local given = 0
    for _, candidate in ipairs(placement.reclaim_targets(scan)) do
        if given >= placement.RECLAIM_BATCH or #idle == 0 then
            break
        end
        local target = candidate.entry
        local id = target.unit.id
        if (placement.resting[id] or -placement.RECLAIM_REST) + placement.RECLAIM_REST <= tick then
            local best, best_distance = nil, nil
            for at, builder in ipairs(idle) do
                local d = distance(builder.x, builder.z, target.x, target.z)
                if best == nil or d < best_distance then
                    best, best_distance = at, d
                end
            end
            if idle[best].unit:reclaim(target.unit) then
                placement.counts.reclaimed = placement.counts.reclaimed + 1
                placement.reclaimers[idle[best].unit.id] = tick
            end
            placement.resting[id] = tick
            table.remove(idle, best)
            given = given + 1
        end
    end
end

-- --- the lane and the ground -----------------------------------------------------------------------

-- The lane as a line of points from the seat's start (siterows.Lane):
-- `points` is a list of {x, z}.
function placement.make_lane(points, real)
    local lane = {n = #points, px = {}, pz = {}, sx = {}, sz = {}, len = {}, len2 = {}, before = {}, real = real and true or false}
    for at, point in ipairs(points) do
        lane.px[at], lane.pz[at] = point[1], point[2]
    end
    local total = 0
    for at = 1, lane.n - 1 do
        local sx, sz = lane.px[at + 1] - lane.px[at], lane.pz[at + 1] - lane.pz[at]
        local length = math.sqrt(sx * sx + sz * sz)
        lane.sx[at], lane.sz[at], lane.len[at] = sx, sz, length
        lane.len2[at] = math.max(length * length, 1e-9)
        lane.before[at] = total
        total = total + length
    end
    lane.total = total
    return lane
end

-- A made lane from the seat's start, the pool radius from its length.
function placement.pool_radius(total)
    return math.max(placement.POOL_LEAST, math.min(placement.POOL_MOST, placement.POOL_ROUTE * total))
end

-- The ground the rows read (siterows.Ground): `ground` has `cols`, `rows`,
-- `sea`, `height(cx, cz)` (a cell's height) and `open(cx, cz)` (whether the
-- cell is open ground). A match's is made from `game.map` and a movement
-- class.
function placement.match_ground(class)
    local map = game.map
    if map == nil then
        return nil
    end
    local sea = map.sea_level or 0
    local ground = {cols = map.width or 0, rows = (type(map.height) == "function" and map:height()) or 0, sea = sea}
    ground.height = function(cx, cz)
        return map:height(cx, cz)
    end
    ground.open = function(cx, cz)
        if class ~= nil then
            return map:passable(class, cx, cz) > 0
        end
        return (map:height(cx, cz) or 0) > sea
    end
    return ground
end

local function surface(ground, cx, cz)
    cx = clamp(cx, 0, ground.cols - 1)
    cz = clamp(cz, 0, ground.rows - 1)
    local height = ground.height(cx, cz) or ground.sea
    if height < ground.sea then
        return ground.sea
    end
    return height
end

local function surface_at(ground, x, z)
    return surface(ground, math.floor(x / placement.CELL), math.floor(z / placement.CELL))
end

local function open_at(ground, x, z)
    if x < 0 or z < 0 or x >= ground.cols * placement.CELL or z >= ground.rows * placement.CELL then
        return false
    end
    local cx = clamp(math.floor(x / placement.CELL), 0, ground.cols - 1)
    local cz = clamp(math.floor(z / placement.CELL), 0, ground.rows - 1)
    return ground.open(cx, cz) == true
end
placement.open_at = open_at

-- The site's height over the mean of the ring, and the share of it lower.
function placement.relief(ground, x, z)
    local here = surface_at(ground, x, z)
    local sum, lower = 0, 0
    for _, offset in ipairs(placement.RING) do
        local height = surface_at(ground, x + offset[1], z + offset[2])
        sum = sum + height
        if height < here then
            lower = lower + 1
        end
    end
    local count = #placement.RING
    return here - sum / count, lower / count
end

-- The lane's nearest point to (x, z): its segment, place along it, the
-- distance and the foot. The first segment wins a tie.
function placement.foot(lane, x, z)
    local best, at, along, fx, fz = nil, 1, 0, lane.px[1], lane.pz[1]
    for j = 1, lane.n - 1 do
        local t = ((x - lane.px[j]) * lane.sx[j] + (z - lane.pz[j]) * lane.sz[j]) / lane.len2[j]
        t = clamp(t, 0, 1)
        local cx, cz = lane.px[j] + lane.sx[j] * t, lane.pz[j] + lane.sz[j] * t
        local d = math.sqrt((cx - x) * (cx - x) + (cz - z) * (cz - z))
        if best == nil or d < best then
            best, at, along, fx, fz = d, j, t, cx, cz
        end
    end
    return at, along, best or 0, fx, fz
end

-- The open ground across the lane at its foot, in world units.
function placement.lane_width(ground, lane, j, fx, fz)
    if not open_at(ground, fx, fz) then
        return 0
    end
    local length = lane.len[j] or 0
    local ux, uz = 1, 0
    if length > 0 then
        ux, uz = lane.sx[j] / math.max(length, 1e-9), lane.sz[j] / math.max(length, 1e-9)
    end
    local nx, nz = -uz, ux
    local total = placement.CELL
    for _, sign in ipairs({1, -1}) do
        for step = 1, placement.WIDTH_STEPS do
            local reach = step * placement.CELL
            if not open_at(ground, fx + sign * nx * reach, fz + sign * nz * reach) then
                break
            end
            total = total + placement.CELL
        end
    end
    return total
end

-- The seat's structures by bucket (a square of CROWD_RADIUS), built once a
-- scene: the crowd and the clearance read only the buckets round a point.
local function bucket_key(x, z)
    return (math.floor(x / placement.CROWD_RADIUS) + 64) * 4096 + (math.floor(z / placement.CROWD_RADIUS) + 64)
end

function placement.index(scene)
    local grid = scene.grid
    if grid == nil then
        grid = {}
        for _, s in ipairs(scene.structures) do
            local key = bucket_key(s[1], s[2])
            local bucket = grid[key]
            if bucket == nil then
                grid[key] = {s}
            else
                bucket[#bucket + 1] = s
            end
        end
        scene.grid = grid
    end
    return grid
end

-- Calls `visit(structure)` for each structure in the buckets round a point
-- (every one within CROWD_RADIUS of it, and some farther).
function placement.each_near(scene, x, z, visit)
    local grid = placement.index(scene)
    local bx = math.floor(x / placement.CROWD_RADIUS) + 64
    local bz = math.floor(z / placement.CROWD_RADIUS) + 64
    for dx = -1, 1 do
        for dz = -1, 1 do
            local bucket = grid[(bx + dx) * 4096 + (bz + dz)]
            if bucket ~= nil then
                for _, s in ipairs(bucket) do
                    visit(s)
                end
            end
        end
    end
end

-- Whether a structure of `footprint` cells at (x, z) blocks the lane's
-- corridor (siterows.py `corridor`). `lane` is a made lane (a lane that is no
-- real route has no corridor) and `ground` the ground the rows read.
function placement.in_corridor(ground, lane, x, z, footprint)
    if lane == nil or not lane.real then
        return false
    end
    local j, t, off, fx, fz = placement.foot(lane, x, z)
    local travelled = (lane.before[j] or 0) + (lane.len[j] or 0) * t
    if travelled <= placement.BASE_EXEMPT or travelled > placement.CLEAR_SPAN * lane.total then
        return false
    end
    local reach = placement.CELL / 2 * footprint
    -- Nothing farther from the lane than its widest corridor can block it.
    if off - reach >= math.max(placement.CHOKE_WIDTH / 2 + placement.CHOKE_MARGIN, placement.CORRIDOR_HALF) then
        return false
    end
    local width = placement.lane_width(ground, lane, j, fx, fz)
    local half = placement.CORRIDOR_HALF
    if width > 0 and width <= placement.CHOKE_WIDTH then
        half = width / 2 + placement.CHOKE_MARGIN
    end
    return off - reach < half
end

-- Whether the site Classic's search found (16.16 counts) for a pick stands in
-- the corridor: with `sites` on, the lane known, the type a structure that
-- does not extract metal (an extractor stands where the metal is).
function placement.blocks(pick, site)
    if not placement.sites_on() or site == nil then
        return false
    end
    local info = facts.info[pick]
    if info == nil or info.extractor then
        return false
    end
    if state ~= nil and state.lane ~= nil and state.ground ~= nil then
        local ok, blocked = pcall(placement.in_corridor, state.ground, state.lane, site.x / 65536, site.z / 65536,
            math.max(info.values.footprint_x or 0, info.values.footprint_z or 0))
        if not ok then
            placement.fault(blocked)
            return false
        end
        if blocked then
            placement.counts.cleared = placement.counts.cleared + 1
            return true
        end
    end
    -- Shoulder to shoulder with the seat's structures: no block thicker than a line.
    if not info.is_builder and scan_cache.structures ~= nil then
        local x, z, near = site.x / 65536, site.z / 65536, 0
        for _, at in ipairs(scan_cache.structures) do
            if distance(x, z, at[1], at[2]) <= placement.DENSE_RADIUS then
                near = near + 1
                if near >= placement.DENSE_MAX then
                    placement.counts.dense = placement.counts.dense + 1
                    return true
                end
            end
        end
    end
    return false
end

-- --- a site's row ----------------------------------------------------------------------------------

-- The numbers of one candidate (siterows.rows_for). `scene` holds the
-- `ground`, the `lane`, the seat's `start` ({x, z}), its `structures`
-- ({x, z}), its `defences` ({x, z, reach, metal}), the type's `kind`
-- numbers (reach, metal, armour, armed) and the `minute`.
function placement.row(scene, x, z)
    local names = placement.NAMES
    local out = {}
    local relief, lower = placement.relief(scene.ground, x, z)
    out[1] = clamp(relief / placement.RELIEF_SCALE, -placement.RELIEF_CAP, placement.RELIEF_CAP)
    out[2] = lower
    local lane = scene.lane
    local j, t, off, fx, fz = placement.foot(lane, x, z)
    local travelled = (lane.before[j] or 0) + (lane.len[j] or 0) * t
    out[3] = lane.total > 0 and travelled / lane.total or 0
    out[4] = math.log(1 + off / placement.OFF_UNIT, 2) / placement.OFF_SCALE
    out[5] = math.min(1, placement.lane_width(scene.ground, lane, j, fx, fz) / placement.WIDTH_SCALE)
    out[6] = lane.real and 1 or 0
    local covered, metal, nearest = 0, 0, math.huge
    for _, d in ipairs(scene.defences) do
        local dist = distance(x, z, d[1], d[2])
        if dist <= d[3] then
            covered = covered + 1
            metal = metal + d[4]
        end
        if dist < nearest then
            nearest = dist
        end
    end
    out[7] = math.min(covered, placement.COVER_CAP) / placement.COVER_CAP
    out[8] = math.min(1, math.log(1 + metal / 100, 2) / placement.COVER_METAL)
    out[9] = math.min(placement.START_CAP, distance(x, z, scene.start.x, scene.start.z) / placement.START_SCALE)
        / placement.START_CAP
    if #scene.defences > 0 then
        out[10] = math.min(placement.GAP_CAP, nearest / placement.GAP_SCALE) / placement.GAP_CAP
    else
        out[10] = 1
    end
    local crowd = 0
    placement.each_near(scene, x, z, function(s)
        if distance(x, z, s[1], s[2]) <= placement.CROWD_RADIUS then
            crowd = crowd + 1
        end
    end)
    out[11] = math.min(crowd, placement.CROWD_CAP) / placement.CROWD_CAP
    local kind = scene.kind
    out[12], out[13], out[14], out[15] = kind[1], kind[2], kind[3], kind[4]
    out[16] = clamp(scene.minute, 0, placement.MINUTE_CAP) / placement.MINUTE_CAP
    return out
end

-- --- the clouds ------------------------------------------------------------------------------------

local function uniform()
    return rng.below(1000000) / 1000000
end

-- A point uniform in the ring between two radii about a centre.
local function disc_point(cx, cz, inner, outer)
    local angle = uniform() * 2 * math.pi
    local radius = math.sqrt(inner * inner + uniform() * (outer * outer - inner * inner))
    return cx + radius * math.cos(angle), cz + radius * math.sin(angle)
end
placement.disc_point = disc_point

-- Open ground at least CLEAR from each of the seat's structures
-- (siterows.legal).
function placement.legal(scene, x, z)
    if not open_at(scene.ground, x, z) then
        return false
    end
    local clear = true
    placement.each_near(scene, x, z, function(s)
        if distance(x, z, s[1], s[2]) < placement.CLEAR then
            clear = false
        end
    end)
    return clear
end

-- The candidates of a cloud: `draw()` gives one point; up to `count` legal
-- ones within ROUNDS rounds.
local function fill(scene, count, draw)
    local xs, zs = {}, {}
    for _ = 1, placement.ROUNDS do
        if #xs >= count then
            break
        end
        for _ = 1, math.max(8, 2 * (count - #xs)) do
            local x, z = draw()
            if x ~= nil and placement.legal(scene, x, z) then
                xs[#xs + 1], zs[#zs + 1] = x, z
                if #xs >= count then
                    break
                end
            end
        end
    end
    return xs, zs
end

-- A defence's cloud (siterows.draw_defence): the pool round the seat's
-- start and the ground round its structures; or, from `hold`, the ground
-- within `radius` of that point.
function placement.draw_defence(scene, count, hold)
    local structures = scene.structures
    if hold ~= nil then
        return fill(scene, count, function()
            return disc_point(hold.x, hold.z, 0, hold.radius)
        end)
    end
    local radius = scene.radius
    return fill(scene, count, function()
        if #structures == 0 or uniform() < placement.POOL_SHARE then
            return disc_point(scene.start.x, scene.start.z, 0, radius)
        end
        local near = structures[rng.below(#structures) + 1]
        return disc_point(near[1], near[2], 0, placement.NEAR_RADIUS)
    end)
end

-- A wall's cloud (siterows.draw_wall): rings about the seat's defences.
function placement.draw_wall(scene, count)
    local defences = scene.defences
    if #defences == 0 then
        return {}, {}
    end
    return fill(scene, count, function()
        local near = defences[rng.below(#defences) + 1]
        return disc_point(near[1], near[2], placement.WALL_NEAR_LEAST, placement.WALL_NEAR_MOST)
    end)
end

-- --- scoring and drawing ---------------------------------------------------------------------------

-- The network's score of each candidate: rows past the last repeat the
-- first (a 1x1 convolution scores each alone); nil without the network.
function placement.scores_of(scene, xs, zs)
    local net = load_net()
    if net == nil then
        return nil
    end
    local count = #xs
    local values = {}
    local first = nil
    for slot = 1, placement.ROWS do
        local row
        if slot <= count then
            row = placement.row(scene, xs[slot], zs[slot])
            first = first or row
        else
            row = first
        end
        for feature = 1, placement.COUNT do
            values[(feature - 1) * placement.ROWS + slot] = row[feature]
        end
    end
    local out = net:run({rows = brain.tensor(values, {placement.COUNT, placement.ROWS, 1})})
    local scores = {}
    for slot = 1, count do
        scores[slot] = out.scores:get(slot):raw() / 65536
    end
    return scores
end

-- A draw from the softmax of `scores` over the candidates not yet tried:
-- the index, or nil when none is left.
function placement.draw_from(scores, tried)
    local best = -math.huge
    for at = 1, #scores do
        if not tried[at] and scores[at] > best then
            best = scores[at]
        end
    end
    if best == -math.huge then
        return nil
    end
    local weights, total = {}, 0
    for at = 1, #scores do
        if not tried[at] then
            weights[at] = math.exp((scores[at] - best) / placement.TEMPERATURE)
            total = total + weights[at]
        end
    end
    local pick = uniform() * total
    local last = nil
    for at = 1, #scores do
        if weights[at] ~= nil then
            last = at
            pick = pick - weights[at]
            if pick <= 0 then
                return at
            end
        end
    end
    return last
end

-- --- the match's scene -----------------------------------------------------------------------------

local function family_of(answer)
    local reach = answer.reach or {}
    for _, family in ipairs({"land", "steep", "amphibious", "hover"}) do
        if (reach[family] or 0) == 1 then
            return family
        end
    end
    return nil
end

local function class_of(family)
    local work = routes.work
    local picked = type(work) == "table" and work.picked or nil
    local class = type(picked) == "table" and picked[family] or nil
    if type(class) == "table" and type(class.name) == "string" and class.name ~= "" then
        return class.name
    end
    return nil
end

-- The match's lane, once the route helper has answered: the route from the
-- seat's start to the nearest enemy start for the first family that joins
-- them, or the straight line between them.
local function make_match_lane(answer)
    local own = {x = answer.own_x, z = answer.own_z}
    local foe = {x = answer.enemy_x, z = answer.enemy_z}
    local family = family_of(answer)
    local class = family ~= nil and class_of(family) or nil
    local points = {{own.x, own.z}}
    local real = false
    if class ~= nil then
        local map = game.map
        local ok, route = pcall(map.route, map, {x = math.floor(own.x), z = math.floor(own.z)},
            {x = math.floor(foe.x), z = math.floor(foe.z)}, class, {points = true})
        if ok and type(route) == "table" then
            for _, point in ipairs(route.points or {}) do
                local x, z = facts.number_of(point.x), facts.number_of(point.z)
                local last = points[#points]
                if distance(x, z, last[1], last[2]) > 0 then
                    points[#points + 1] = {x, z}
                end
            end
            real = #points >= 2
        end
    end
    local last = points[#points]
    if distance(last[1], last[2], foe.x, foe.z) > 0 then
        points[#points + 1] = {foe.x, foe.z}
    end
    return placement.make_lane(points, real), class or class_of("land") or class_of("steep") or class_of("hover")
        or class_of("amphibious")
end

-- The seat's start and the other starts, in world units (plan.first).
function placement.begin(own, others)
    state = nil
    if not placement.active or own == nil then
        return
    end
    state = {own = {x = own.x, z = own.z}, others = others or {}, lane = nil, asked = false}
end

-- Every turn at a network level (plan.tick): the lane, once the route
-- helper has answered.
function placement.tick(me, tick)
    if state == nil or state.asked or not placement.sites_on() then
        return
    end
    local answer = rows.route_answer
    if answer == nil and tick < defend.ROUTE_LATEST then
        return
    end
    state.asked = true
    local lane, class
    if answer ~= nil and answer.known == 1 and answer.own_x ~= nil and answer.enemy_x ~= nil then
        lane, class = make_match_lane(answer)
    else
        local foe = nil
        local best = nil
        for _, spot in ipairs(state.others) do
            local d = distance(state.own.x, state.own.z, spot.x, spot.z)
            if best == nil or d < best then
                best, foe = d, spot
            end
        end
        if foe ~= nil then
            lane = placement.make_lane({{state.own.x, state.own.z}, {foe.x, foe.z}}, false)
        end
        class = class_of("land") or class_of("steep") or class_of("hover") or class_of("amphibious")
    end
    if lane == nil then
        return
    end
    state.lane = lane
    state.ground = placement.match_ground(class)
    state.radius = placement.pool_radius(lane.total)
end

-- Whether a pick is one this module sites: a land defence or wall, with
-- the rule on, the network loaded and the lane known.
function placement.applies(pick)
    if state == nil or state.lane == nil or state.ground == nil or not placement.sites_on() then
        return false
    end
    local kind = placement.kind_of(pick)
    if kind ~= "defence" and kind ~= "wall" then
        return false
    end
    local info = facts.info[pick]
    if info == nil or (info.values.min_water_depth or 0) >= 0 then
        return false
    end
    return load_net() ~= nil
end

local function seat_scene(me, pick, tick)
    local scan = placement.scan(me, tick)
    return {
        ground = state.ground,
        lane = state.lane,
        start = state.own,
        radius = state.radius,
        structures = scan.structures,
        defences = scan.defences,
        kind = {placement.kind_numbers(pick)},
        minute = tick / MINUTE,
    }
end

-- Where a defence or a wall of type `pick` goes: a site in 16.16 counts
-- ({x, y, z}), or nil for Classic's search (the pick is no defence or wall,
-- no candidate was legal or `accept` refused them all). `builder_at` is
-- where the builder stands; `accept(site)` is the caller's own checks (the
-- opening rule's, the commander's). The footprint's centre is the site's
-- place, as place.build gives it.
function placement.site(me, pick, builder_at, accept)
    if not placement.applies(pick) then
        return nil
    end
    local ok, site = pcall(function()
        local tick = me.tick or 0
        local info = facts.info[pick]
        local scene = seat_scene(me, pick, tick)
        local kind = placement.kind_of(pick)
        local hold = nil
        if kind == "defence" then
            hold = defend.hold_site(me, pick)
        end
        local xs, zs
        if kind == "wall" then
            xs, zs = placement.draw_wall(scene, placement.ROWS)
        else
            xs, zs = placement.draw_defence(scene, placement.ROWS, hold)
        end
        if #xs == 0 then
            placement.counts.fallback = placement.counts.fallback + 1
            return nil
        end
        if hold ~= nil then
            placement.counts.hold = placement.counts.hold + 1
        end
        local scores = placement.scores_of(scene, xs, zs)
        if scores == nil then
            return nil
        end
        local tried = {}
        for _ = 1, placement.TRIES do
            local at = placement.draw_from(scores, tried)
            if at == nil then
                break
            end
            tried[at] = true
            local fx, fz = math.floor(info.values.footprint_x or 0), math.floor(info.values.footprint_z or 0)
            -- The footprint's first cell, as the build grid's cells are:
            -- the site's place is its centre.
            local cell_x = math.floor(xs[at] / placement.CELL - fx / 2 + 0.5)
            local cell_z = math.floor(zs[at] / placement.CELL - fz / 2 + 0.5)
            if placement.site_ok(pick, cell_x, cell_z) and placement.explored(cell_x, cell_z) then
                local site = {
                    x = (fx + cell_x * 2) << 19,
                    y = builder_at.y,
                    z = (fz + cell_z * 2) << 19,
                }
                if accept == nil or accept(site) then
                    placement.counts.sited = placement.counts.sited + 1
                    return site
                end
                placement.counts.refused = placement.counts.refused + 1
            end
        end
        placement.counts.fallback = placement.counts.fallback + 1
        return nil
    end)
    if not ok then
        placement.fault(site)
        return nil
    end
    return site
end

-- The engine's site check for a building at a first cell (place.lua's).
function placement.site_ok(type_id, cell_x, cell_z)
    if type(brain.site) ~= "function" then
        return false
    end
    -- Without full awareness the site check takes buildings only (place.lua).
    local info = facts.info[type_id]
    if info == nil or info.values.bmcode ~= 0 then
        return false
    end
    return brain.site(type_id, cell_x, cell_z, 0, "site") == true
end

-- Whether the seat has explored a cell: without full awareness a site on
-- ground it has not explored is refused (place.lua). A test sets
-- `placement.explored_check`.
placement.explored_check = nil

function placement.explored(cell_x, cell_z)
    if placement.explored_check ~= nil then
        return placement.explored_check(cell_x, cell_z)
    end
    local explored = me.explored
    if explored == nil then
        return true
    end
    local gx, gz = explored:cell_of(cell_x * 16 + 8, cell_z * 16 + 8)
    if gx == nil then
        return false
    end
    local seen = explored:at(gx, gz)
    return seen == true or (type(seen) == "number" and seen ~= 0)
end

-- One status-line part.
function placement.status()
    if not placement.active then
        return "placement off"
    end
    local c = placement.counts
    local level = placement.level
    local text = string.format("placement %s%s share %d walls %d limit %d output %d sited %d/%d refused %d hold %d cleared %d"
        .. " dense %d stopped %d capped %d vetoed %d sensors %d reclaimed %d wall cap %d", placement.value,
        placement.disabled and "(off)" or "", c.share, c.walls, c.limit, c.output or 0, c.sited, c.sited + c.fallback, c.refused,
        c.hold, c.cleared, c.dense, c.stopped, c.capped, c.vetoed, c.sensors, c.reclaimed, c.wall_cap)
    if level ~= nil then
        text = text .. string.format(" now %.2f/%.2f", level.share, level.target)
        if level.count ~= nil then
            text = text .. string.format(" count %.2f/%.2f", level.count, level.count_target)
        end
    end
    local held = placement.units_now
    if held ~= nil then
        text = text .. string.format(" units %d/%s pressure %.2f", held.units, tostring(held.limit), placement.pressure_now or 0)
    end
    return text
end

return placement
