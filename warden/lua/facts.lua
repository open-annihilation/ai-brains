-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Numbers the production network reads that stay the same all match: each
-- unit type's own numbers from `units` and `weapons`, each builder's
-- players' menu, and the map's facts. No name is kept as a number: a type
-- is its index into this match's `units`, and names are read only to find
-- a weapon record.
--
-- The unit numbers follow the P05 vector (`data/unitfacts/README.md`) in
-- P07's column order (`data/openings/unittable.py`, NUMERIC_KEYS and
-- WEAPON_KEYS); the map numbers follow P07's MAP_COLUMNS
-- (`data/openings/mapcontext.py`). README.md says, column by column, where
-- the brain's reading differs from the offline one.

local facts = {}

-- unit.* columns, in P07's order.
facts.UNIT_KEYS = {
    "build_cost_energy",
    "build_cost_metal",
    "build_time",
    "worker_time",
    "energy_make",
    "energy_use",
    "metal_make",
    "makes_metal",
    "wind_generator",
    "tidal_generator",
    "extracts_metal",
    "energy_storage",
    "metal_storage",
    "max_damage",
    "max_velocity",
    "acceleration",
    "brake_rate",
    "sight_distance",
    "radar_distance",
    "sonar_distance",
    "footprint_x",
    "footprint_z",
    "max_slope",
    "max_water_depth",
    "max_water_slope",
    "min_water_depth",
    "bmcode",
    "builder",
    "canmove",
    "canfly",
    "canhover",
    "commander",
    "candgun",
    "downloadable",
    "built_by_count",
    "built_by_mobile_count",
    "built_by_plant_count",
    "builds_count",
}
facts.WEAPON_SLOTS = {"weapon1", "weapon2", "weapon3", "explode_as", "self_destruct_as"}
facts.WEAPON_KEYS = {
    "range",
    "reload_ticks",
    "area",
    "damage_default",
    "accuracy",
    "burst",
    "burst_rate",
    "override_count",
    "override_min",
    "override_max",
    "override_sum",
}
-- The unit record's key for each weapon slot.
local SLOT_FIELDS = {
    weapon1 = "weapon1",
    weapon2 = "weapon2",
    weapon3 = "weapon3",
    explode_as = "explodeas",
    self_destruct_as = "selfdestructas",
}
-- Within this many cells of the start the start site is read (640 world
-- units, P07's radius).
local SITE_RADIUS_CELLS = 40
-- A metal patch paints this many cells (P07's PATCH_CELLS).
facts.PATCH_CELLS = 9
local WIND_LIMIT = 5000
local DEFAULT_START_RESOURCES = 1000

facts.count = 0
facts.info = {}
facts.menus_ready = false
-- R43 round 21 (decision 93): a builder with an empty players' menu takes its computer-player list, cut to
-- the types some players' menu offers (facts.load_menus). `menu_fallbacks` counts the builders that did.
facts.MENU_FALLBACK_ON = true
facts.menu_fallbacks = 0
-- R43 round 31 (early raid): the types on a computer-player list that no players' menu holds, as a set of type
-- indexes, and how many (facts.load_menus).
facts.computer_only = {}
facts.computer_only_count = 0
facts.map = nil

local function number_of(value)
    if type(value) == "number" then
        return value
    end
    if type(value) == "boolean" then
        return value and 1 or 0
    end
    if value == nil then
        return 0
    end
    local kind = type(value)
    if kind == "userdata" or kind == "table" then
        local convert = value.tonumber
        if type(convert) == "function" then
            return convert(value)
        end
    end
    return 0
end

local function flag(value)
    if value == true then
        return 1
    end
    if type(value) == "number" and value ~= 0 then
        return 1
    end
    return 0
end

-- A whole number cut to 16 bits and read signed, as P05 keeps sight,
-- radar, sonar and worker time.
local function signed16(value)
    local whole = math.tointeger(value)
    if whole == nil then
        whole = math.modf(number_of(value))
    end
    whole = whole & 0xFFFF
    if whole >= 0x8000 then
        return whole - 0x10000
    end
    return whole
end

local function signed8(value)
    local whole = math.tointeger(value)
    if whole == nil then
        whole = math.modf(number_of(value))
    end
    whole = whole & 0xFF
    if whole >= 0x80 then
        return whole - 0x100
    end
    return whole
end

local function truncate(value)
    local whole = math.modf(number_of(value))
    return whole
end

-- Each weapon's override statistics over every unit type, computed once.
local override_cache = {}

local function overrides(weapon, default)
    local id = weapon:index()
    local cached = override_cache[id]
    if cached ~= nil then
        return cached
    end
    local count, least, most, sum = 0, 0, 0, 0
    for index = 1, facts.count do
        local dealt = weapon:damage(index)
        if dealt ~= default then
            count = count + 1
            sum = sum + dealt
            if count == 1 or dealt < least then
                least = dealt
            end
            if count == 1 or dealt > most then
                most = dealt
            end
        end
    end
    cached = {count, least, most, sum}
    override_cache[id] = cached
    return cached
end

local function weapon_of(record, slot)
    local name = record[SLOT_FIELDS[slot]]
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local weapon = weapons[name]
    if weapon == nil or weapon:index() == 0 then
        return nil
    end
    return weapon
end

-- The eleven numbers of one weapon slot; an empty slot is all zeros.
local function slot_numbers(record, slot)
    local weapon = weapon_of(record, slot)
    if weapon == nil then
        return {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
    end
    local default = weapon:damage()
    local stats = overrides(weapon, default)
    local range = weapon.range
    if type(range) ~= "number" then
        range = 32767
    end
    return {
        range,
        signed16(weapon.reloadtime or 0),
        weapon.areaofeffect or 0,
        signed16(default),
        weapon.accuracy or 0,
        weapon.burst or 0,
        signed16(weapon.burstrate or 0),
        stats[1],
        stats[2],
        stats[3],
        stats[4],
    }
end

-- The footprint of a type's movement class, when it names one the map
-- lists, as P05 reads it.
local class_footprints = nil

local function footprint_of(record)
    if class_footprints == nil then
        class_footprints = {}
        local map = game.map
        if map ~= nil and type(map.classes) == "function" then
            local listed = map:classes()
            if type(listed) == "table" then
                for _, class in ipairs(listed) do
                    if type(class.name) == "string" then
                        class_footprints[string.upper(class.name)] = {class.footprint_x, class.footprint_z}
                    end
                end
            end
        end
    end
    local class = record.movementclass
    if type(class) == "string" and class ~= "" then
        local found = class_footprints[string.upper(class)]
        if found ~= nil then
            return found[1] or 0, found[2] or 0
        end
    end
    return record.footprintx or 0, record.footprintz or 0
end

-- One type's numbers. The menu counts are filled later, from the first tick.
local function describe(index)
    local record = units[index]
    local info = {index = index}
    local fx, fz = footprint_of(record)
    local values = {
        build_cost_energy = truncate(record.buildcostenergy),
        build_cost_metal = truncate(record.buildcostmetal),
        build_time = number_of(record.buildtime),
        worker_time = signed16(record.workertime or 0),
        energy_make = number_of(record.energymake),
        energy_use = number_of(record.energyuse),
        metal_make = number_of(record.metalmake),
        makes_metal = signed8(record.makesmetal or 0),
        wind_generator = number_of(record.windgenerator),
        tidal_generator = number_of(record.tidalgenerator),
        extracts_metal = number_of(record.extractsmetal),
        energy_storage = number_of(record.energystorage),
        metal_storage = number_of(record.metalstorage),
        max_damage = number_of(record.maxdamage),
        max_velocity = number_of(record.maxvelocity),
        acceleration = number_of(record.acceleration),
        brake_rate = number_of(record.brakerate),
        sight_distance = signed16(record.sightdistance or 0),
        radar_distance = signed16(record.radardistance or 0),
        sonar_distance = signed16(record.sonardistance or 0),
        footprint_x = fx,
        footprint_z = fz,
        max_slope = number_of(record.maxslope),
        max_water_depth = number_of(record.maxwaterdepth),
        max_water_slope = number_of(record.maxwaterslope),
        min_water_depth = number_of(record.minwaterdepth),
        bmcode = number_of(record.bmcode),
        builder = flag(record.builder),
        canmove = flag(record.canmove),
        canfly = flag(record.canfly),
        canhover = flag(record.canhover),
        commander = flag(record.commander),
        candgun = flag(record.candgun),
        downloadable = flag(record.downloadable),
        built_by_count = 0,
        built_by_mobile_count = 0,
        built_by_plant_count = 0,
        builds_count = 0,
    }
    local dps = 0
    local slots = {}
    for _, slot in ipairs(facts.WEAPON_SLOTS) do
        local numbers = slot_numbers(record, slot)
        slots[slot] = numbers
        if slot == "weapon1" or slot == "weapon2" or slot == "weapon3" then
            local damage = numbers[4]
            if damage > 0 then
                local burst = math.max(1, numbers[6])
                local reload = math.max(1, numbers[2])
                dps = dps + damage * burst * 30 / reload
            end
        end
    end
    info.values = values
    info.slots = slots
    info.dps = dps
    info.cost_m = values.build_cost_metal
    info.cost_e = values.build_cost_energy
    info.mobile = values.bmcode ~= 0
    info.is_builder = values.builder ~= 0
    -- What the type can carry (R38): a type whose record says it can load,
    -- with a transport capacity (a byte: 255 is a capacity of 255), takes
    -- units up to its transport size in footprint. Not a column of the
    -- production rows: the network never reads it.
    info.carry = nil
    local capacity = math.tointeger(record.transportcapacity)
    if flag(record.canload) == 1 and capacity ~= nil and (capacity & 255) ~= 0 then
        info.carry = {
            capacity = capacity & 255,
            size = number_of(record.transportsize),
            flies = values.canfly ~= 0,
            hovers = values.canhover ~= 0,
        }
    end
    info.is_commander = values.commander ~= 0
    info.makes = math.fmod(values.makes_metal, 256)
    if info.makes < 0 then
        info.makes = info.makes + 256
    end
    local net_make = values.energy_make - math.max(0, values.energy_use)
    local producer = values.wind_generator > 0 or values.tidal_generator > 0 or values.energy_use < 0 or net_make > 0
    info.generator = values.bmcode == 0 and values.builder == 0 and values.commander == 0 and producer
    info.extractor = values.extracts_metal > 0
    info.maker = info.makes > 0 and values.extracts_metal <= 0
    info.menu = {}
    info.menu_set = {}
    info.upgrade_of = nil
    info.upgrades = {}
    info.upgrade_only = false
    return info
end

-- P05's category rules (`data/openings/unittable.py`): a type's words are
-- its Category words, folded to lower case; a type whose id is at or past
-- the mod's category-mask-types width has none (as in the game); and a word
-- on fewer than three types of the match is dropped, so no word stands for
-- one unit.
facts.MIN_WORD_UNITS = 3
facts.DEFAULT_MASK_TYPES = 512

local function mask_width()
    local mod = game.mod
    if mod ~= nil and type(mod.limits) == "table" then
        local limit = mod.limits["limits.category-mask-types"]
        if type(limit) == "table" and type(limit.types) == "number" then
            return limit.types
        end
    end
    return facts.DEFAULT_MASK_TYPES
end

local function load_words()
    local width = mask_width()
    local support = {}
    local listed = {}
    for index = 1, facts.count do
        local words = {}
        if index < width then
            local category = units[index].category
            if type(category) == "table" then
                local seen = {}
                for _, word in ipairs(category) do
                    if type(word) == "string" then
                        local folded = string.lower(word)
                        if not seen[folded] then
                            seen[folded] = true
                            words[#words + 1] = folded
                            support[folded] = (support[folded] or 0) + 1
                        end
                    end
                end
            end
        end
        listed[index] = words
    end
    for index = 1, facts.count do
        local kept = {}
        for _, word in ipairs(listed[index]) do
            if support[word] >= facts.MIN_WORD_UNITS then
                kept[word] = true
            end
        end
        facts.info[index].words = kept
    end
end

-- Every type's own numbers and words, and the map's own facts
-- (facts.read_map). Runs in `start`: the weapon overrides walk every type
-- once per weapon, and the map's facts grow with its cells, which is too
-- much for one turn.
function facts.load_units()
    facts.count = #units
    for index = 1, facts.count do
        facts.info[index] = describe(index)
    end
    load_words()
    facts.read_map()
end

local function indexes_of(list)
    local indexes = {}
    if type(list) ~= "table" then
        return indexes
    end
    for slot = 1, #list do
        local entry = list[slot]
        if entry ~= nil then
            indexes[#indexes + 1] = entry:index()
        end
    end
    return indexes
end

-- Each builder's players' menu (the options), and the computer-player
-- lists P05 counts: `unit.builds_count` is the length of a type's
-- computer-player list (`game.build_list`, repeats kept), and
-- `unit.built_by_count` how many entries of every list name the type, split
-- by whether the listing builder moves (P05's `features.describe`, which
-- inverts those lists). Both fill from the first turn.
function facts.load_menus()
    if facts.menus_ready then
        return
    end
    local lists = {}
    for index = 1, facts.count do
        local info = facts.info[index]
        local listed = indexes_of(game.build_list(index))
        lists[index] = listed
        info.values.builds_count = #listed
        if info.is_builder then
            local menu = indexes_of(game.build_menu(index))
            info.menu = menu
            for _, built in ipairs(menu) do
                info.menu_set[built] = true
            end
            -- Orders also accept the computer-player list.
            for _, built in ipairs(listed) do
                info.menu_set[built] = true
            end
        end
    end
    for index = 1, facts.count do
        local info = facts.info[index]
        for _, built in ipairs(lists[index]) do
            local target = facts.info[built]
            if target ~= nil then
                local values = target.values
                values.built_by_count = values.built_by_count + 1
                if info.mobile then
                    values.built_by_mobile_count = values.built_by_mobile_count + 1
                else
                    values.built_by_plant_count = values.built_by_plant_count + 1
                end
            end
        end
    end
    -- R43 round 21 (decision 93): a builder whose players' menu is empty but whose computer-player list is
    -- not takes that list as its menu, keeping only the types some builder's players' menu offers, each once.
    -- A mod can mark its players' units with a side its computer players never take, and up to 0.9.8 the
    -- engine then found no download page for a builder without GUI pages, so every construction unit showed
    -- an empty menu. The listed types no players' menu offers are the computer players' own copies, which a
    -- player never builds, so they stay off.
    if facts.MENU_FALLBACK_ON then
        local on_menus = {}
        for index = 1, facts.count do
            local info = facts.info[index]
            if info.is_builder then
                for _, built in ipairs(info.menu) do
                    on_menus[built] = true
                end
            end
        end
        for index = 1, facts.count do
            local info = facts.info[index]
            if info.is_builder and #info.menu == 0 and #lists[index] > 0 then
                local menu = {}
                local seen = {}
                for _, built in ipairs(lists[index]) do
                    if on_menus[built] and not seen[built] then
                        seen[built] = true
                        menu[#menu + 1] = built
                    end
                end
                if #menu > 0 then
                    info.menu = menu
                    facts.menu_fallbacks = facts.menu_fallbacks + 1
                end
            end
        end
        if facts.menu_fallbacks > 0 then
            print("facts: " .. facts.menu_fallbacks .. " builders with an empty players' menu use their computer-player list")
        end
    end
    -- R43 round 31 (early raid): the computer players' own types, for the raid's targets (raid.lua): a type on some
    -- builder's computer-player list that no builder's players' menu holds (after the fallback above). One mod's
    -- computer players build copies of key buildings that only they can (extractors at four times the rate, power
    -- plants that also make metal); the seat never builds them, since the draw reads only the players' menus.
    facts.computer_only = {}
    facts.computer_only_count = 0
    local offered = {}
    for index = 1, facts.count do
        for _, built in ipairs(facts.info[index].menu) do
            offered[built] = true
        end
    end
    for index = 1, facts.count do
        for _, built in ipairs(lists[index]) do
            if not offered[built] and not facts.computer_only[built] and facts.info[built] ~= nil then
                facts.computer_only[built] = true
                facts.computer_only_count = facts.computer_only_count + 1
            end
        end
    end
    -- Upgrades (R43 round 8, decision 91): a type with no footprint that builds nothing, on the menu of one
    -- immobile type only, is that structure's upgrade (one mod's fusion plants, towers and pads build
    -- theirs; another mod's silos build their rounds the same way). A structure whose menu holds nothing but its
    -- upgrades makes no units: it is no plant (facts.is_plant).
    local offered_by = {}
    for index = 1, facts.count do
        local info = facts.info[index]
        if info.is_builder then
            for _, built in ipairs(info.menu) do
                local by = offered_by[built] or {}
                by[#by + 1] = index
                offered_by[built] = by
            end
        end
    end
    for built, by in pairs(offered_by) do
        local target = facts.info[built]
        local host = facts.info[by[1]]
        if target ~= nil and host ~= nil and #by == 1 and not host.mobile and not target.is_builder
            and (target.values.footprint_x or 0) == 0 and (target.values.footprint_z or 0) == 0 then
            target.upgrade_of = by[1]
            host.upgrades[#host.upgrades + 1] = built
        end
    end
    for index = 1, facts.count do
        local info = facts.info[index]
        info.upgrade_only = info.is_builder and not info.mobile and #info.menu > 0 and #info.upgrades == #info.menu
    end
    facts.menus_ready = true
end

-- A plant: an immobile builder that makes units, not one whose menu is only its own upgrades.
function facts.is_plant(info)
    return info ~= nil and info.is_builder and not info.mobile and not info.upgrade_only
end

-- The 93 unit.* numbers of one type, untransformed, in column order.
function facts.unit_numbers(index)
    local info = facts.info[index]
    local out = {}
    for _, key in ipairs(facts.UNIT_KEYS) do
        out[#out + 1] = info.values[key]
    end
    for _, slot in ipairs(facts.WEAPON_SLOTS) do
        local numbers = info.slots[slot]
        for at = 1, #numbers do
            out[#out + 1] = numbers[at]
        end
    end
    return out
end

local function median(list)
    local count = #list
    if count == 0 then
        return 0
    end
    table.sort(list)
    if count % 2 == 1 then
        return list[(count + 1) // 2]
    end
    return (list[count // 2] + list[count // 2 + 1]) / 2
end

-- R43's weapon facts of a type (data/openings/r43rows.py, weapon_facts):
-- whether any of its three weapons aims at aircraft only, fires under
-- water, paralyses, stockpiles, intercepts or is the commander's manual
-- weapon, then its damage per second against aircraft, ships, ground units
-- and structures. A weapon's damage against a role is its damage against
-- the median type of that role; a weapon that aims at aircraft hits only
-- aircraft, one that fires under water only ships, any other everything
-- but aircraft; a stockpiled or manual weapon adds no damage per second.
facts.WEAPON_FLAGS = {"aims_air", "under_water", "paralyzer", "stockpile", "interceptor", "command_fire"}
facts.TARGET_ROLES = {"air", "ship", "ground", "structure"}
local FLAG_FIELDS = {
    aims_air = "toairweapon",
    under_water = "waterweapon",
    paralyzer = "paralyzer",
    stockpile = "stockpile",
    interceptor = "interceptor",
    command_fire = "commandfire",
}

-- A type's role as a target, from its numbers.
local function target_role(values)
    if (values.canfly or 0) ~= 0 then
        return "air"
    end
    if (values.bmcode or 0) == 0 then
        return "structure"
    end
    if (values.canhover or 0) == 0 and (values.min_water_depth or 0) > 0 then
        return "ship"
    end
    return "ground"
end

local targets_by_role = nil
local median_damage_cache = {}

local function median_damage(weapon, role)
    if targets_by_role == nil then
        targets_by_role = {air = {}, ship = {}, ground = {}, structure = {}}
        for index = 1, facts.count do
            local list = targets_by_role[target_role(facts.info[index].values)]
            list[#list + 1] = index
        end
    end
    local key = weapon:index() * 4 + (role == "air" and 0 or role == "ship" and 1 or role == "ground" and 2 or 3)
    local cached = median_damage_cache[key]
    if cached ~= nil then
        return cached
    end
    local dealt = {}
    for _, index in ipairs(targets_by_role[role]) do
        dealt[#dealt + 1] = weapon:damage(index)
    end
    cached = median(dealt)
    median_damage_cache[key] = cached
    return cached
end

local function applies(flags, role)
    if flags.aims_air == 1 then
        return role == "air"
    end
    if flags.under_water == 1 then
        return role == "ship"
    end
    return role ~= "air"
end

-- R43 round 18: one raw field of a type's weapon in a slot ("weapon1" to "weapon3"), or nil (nuke.lua reads a
-- round's metalpershot and an anti-nuke's coverage).
function facts.weapon_field(index, slot, field)
    local record = units[index]
    local weapon = record ~= nil and weapon_of(record, slot) or nil
    if weapon == nil then
        return nil
    end
    return weapon[field]
end

-- R43 round 31 (death blasts): a type's death blast, read from its explode-as weapon, so that the seat's commander can keep
-- out of the blast that a dying enemy commander sets off (13 of 344 test games in one mod were draws: the
-- commander killed the enemy's point-blank and died in its blast on the same tick). The blast's radius is half
-- its area of effect (the game reads the area unsigned and measures from the blast to the nearest point of a
-- unit's box), `edge` the share of its damage it still does at that radius (its edge effectiveness, 0 to 1: the
-- game scales the damage by (1 - reach / radius)^2 * (1 - edge) + edge inside the radius), `damage` what it does
-- to a unit of type `against` (the weapon's damage entry for that type, else its default). Nil when the type
-- has no such weapon or its blast has no radius or no damage. A unit killed dies with its explode-as weapon;
-- self-destruct-as is its own player's order.
local blast_cache = {}

function facts.death_blast(index, against)
    local key = index * 65536 + against
    local cached = blast_cache[key]
    if cached == nil then
        cached = false
        local record = units[index]
        local weapon = record ~= nil and facts.info[against] ~= nil and weapon_of(record, "explode_as") or nil
        if weapon ~= nil then
            local area = truncate(weapon.areaofeffect)
            if area < 0 then
                area = area + 0x10000
            end
            local damage = number_of(weapon:damage(against))
            local edge = math.max(0, math.min(1, number_of(weapon.edgeeffectiveness)))
            if area > 0 and damage > 0 then
                cached = {radius = area / 2, edge = edge, damage = damage}
            end
        end
        blast_cache[key] = cached
    end
    return cached or nil
end

-- R43 round 31 (death blasts): within what reach (world units, from the blast to the nearest point of a unit's box) the
-- death blast of type `index` kills a unit of type `against` that has `health` hit points left: the reach at
-- which the blast's damage, scaled toward its edge, comes down to that health; 0 when its centre does less.
function facts.blast_reach(index, against, health)
    local blast = facts.death_blast(index, against)
    if blast == nil or type(health) ~= "number" or blast.damage < health then
        return 0
    end
    local need = math.max(0, health) / blast.damage
    if need <= blast.edge or blast.edge >= 1 then
        return blast.radius
    end
    return blast.radius * (1 - math.sqrt((need - blast.edge) / (1 - blast.edge)))
end

local weapon_facts_cache = {}

-- The ten weapon facts of a type, raw (flags 0 or 1, damage per second).
function facts.weapon_facts(index)
    local cached = weapon_facts_cache[index]
    if cached ~= nil then
        return cached
    end
    local record = units[index]
    local info = facts.info[index]
    local any = {}
    for _, key in ipairs(facts.WEAPON_FLAGS) do
        any[key] = 0
    end
    local dps = {air = 0, ship = 0, ground = 0, structure = 0}
    for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
        local weapon = weapon_of(record, slot)
        if weapon ~= nil then
            local flags = {}
            for _, key in ipairs(facts.WEAPON_FLAGS) do
                flags[key] = flag(weapon[FLAG_FIELDS[key]])
                if flags[key] == 1 then
                    any[key] = 1
                end
            end
            if flags.stockpile == 0 and flags.command_fire == 0 then
                local numbers = info.slots[slot]
                local rate = math.max(1, numbers[6]) * 30 / math.max(1, numbers[2])
                for _, role in ipairs(facts.TARGET_ROLES) do
                    if applies(flags, role) then
                        dps[role] = dps[role] + median_damage(weapon, role) * rate
                    end
                end
            end
        end
    end
    cached = {}
    for _, key in ipairs(facts.WEAPON_FLAGS) do
        cached[#cached + 1] = any[key]
    end
    for _, role in ipairs(facts.TARGET_ROLES) do
        cached[#cached + 1] = dps[role]
    end
    weapon_facts_cache[index] = cached
    return cached
end

-- R43 round 8: whether a type turns its body to aim (a ground unit with an army weapon that has no turret)
-- and how fast it turns (its record's TurnRate, angle units of 65,536 a turn, each tick).
local aim_cache = {}

function facts.aim_turn(index)
    local cached = aim_cache[index]
    if cached ~= nil then
        return cached[1], cached[2]
    end
    local record = units[index]
    local info = facts.info[index]
    local fixed_aim = false
    if record ~= nil and info ~= nil and info.mobile and info.values.canfly == 0 then
        for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
            local weapon = weapon_of(record, slot)
            local numbers = info.slots[slot]
            if weapon ~= nil and numbers ~= nil and (numbers[4] or 0) > 0 and flag(weapon.turret) == 0 then
                fixed_aim = true
            end
        end
    end
    local rate = record ~= nil and number_of(record.turnrate) or 0
    aim_cache[index] = {fixed_aim, rate}
    return fixed_aim, rate
end

-- The footprint an indestructible metal feature paints, by the metal it
-- paints (its low byte, as the engine paints it). A metal spot is the cell
-- a feature stands on; the feature paints its value on its whole
-- footprint.
local function metal_footprints()
    local found = {}
    local index = 1
    while features[index] ~= nil do
        local record = features[index]
        local metal = math.floor(number_of(record.metal)) & 0xFF
        if metal ~= 0 and record.indestructible == true and found[metal] == nil then
            found[metal] = {math.max(0, record.footprintx or 0), math.max(0, record.footprintz or 0)}
        end
        index = index + 1
    end
    return found
end

-- Metal patches as P04 reads them (`data/mapfacts/facts.py`,
-- `_connected_amounts`): each metal feature covers its footprint, covered
-- cells that share a side are one patch, and a patch's metal is the sum of
-- its features' metal, each feature once. Returns the patches' amounts and
-- every covered cell.
local function patches_of(map)
    local spots = map:metal_spots()
    local width = map.width or 0
    local height = map:height() or 0
    local footprints = metal_footprints()
    local parent = {}
    local covered = {}
    local function find(key)
        while parent[key] ~= key do
            parent[key] = parent[parent[key]]
            key = parent[key]
        end
        return key
    end
    local function unite(a, b)
        local ra, rb = find(a), find(b)
        if ra ~= rb then
            parent[rb] = ra
        end
    end
    local amount_at = {}
    for _, spot in ipairs(spots) do
        local value = map:metal(spot.cx, spot.cz) or 0
        local footprint = footprints[value] or {1, 1}
        local origin = spot.cz * width + spot.cx
        if parent[origin] == nil then
            parent[origin] = origin
            covered[#covered + 1] = {cx = spot.cx, cz = spot.cz}
        end
        amount_at[origin] = (amount_at[origin] or 0) + value
        for dz = 0, footprint[2] - 1 do
            for dx = 0, footprint[1] - 1 do
                local x, z = spot.cx + dx, spot.cz + dz
                if x < width and z < height then
                    local key = z * width + x
                    if parent[key] == nil then
                        parent[key] = key
                        covered[#covered + 1] = {cx = x, cz = z}
                    end
                    unite(origin, key)
                end
            end
        end
    end
    for _, cell in ipairs(covered) do
        local key = cell.cz * width + cell.cx
        for _, step in ipairs({{1, 0}, {0, 1}}) do
            local x, z = cell.cx + step[1], cell.cz + step[2]
            local other = z * width + x
            if x < width and parent[other] ~= nil then
                unite(key, other)
            end
        end
    end
    local totals = {}
    for key, amount in pairs(amount_at) do
        local root = find(key)
        totals[root] = (totals[root] or 0) + amount
    end
    local amounts = {}
    for _, cell in ipairs(covered) do
        local key = cell.cz * width + cell.cx
        if find(key) == key then
            amounts[#amounts + 1] = totals[key] or 0
        end
    end
    return covered, amounts
end

local function distance(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return math.sqrt(dx * dx + dz * dz)
end

-- The map's water (P04's water share) is a count of the cells whose height
-- is below sea level. Asking `map:height` for every cell is 9 instructions
-- and two calls a cell, 15 million instructions on Seven Islands (1,280 x
-- 1,280 cells), and that one turn passed the 250 milliseconds a turn may
-- run on a busy computer. brain.grid's water layer counts the same cells
-- in the engine: for each block of a WATER_GRID x WATER_GRID grid, the
-- share of the block's cells below sea level, in 65536ths rounded down. A
-- block's cells are those whose centre (cell * 16 + 8 world units) lies in
-- it, block c along an axis starting at c * span // size world units, span
-- = cells * 16 (the engine's rule). The share times the block's cell count
-- gives that block's count back exactly while a block has fewer than
-- GRID_EXACT cells (1,600 x 1,600 cells make blocks of 625), whether the
-- engine rounds down, to nearest or up. A block whose share does not give a
-- whole count back to that precision means the grid is not what this
-- reading expects, and the count is taken cell by cell as before.
facts.WATER_GRID = 64
local SHARE_FULL = 65536
local GRID_EXACT = SHARE_FULL // 2

-- How many of an axis's `cells` cells each of the grid's `size` blocks
-- holds, by the engine's rule above.
function facts.grid_cells(cells, size)
    local counts = {}
    local span = cells * 16
    local first = 0
    for block = 1, size do
        -- The cells whose centre lies before the next block's start.
        local before = -((8 - (block * span) // size) // 16)
        if before < first then
            before = first
        end
        counts[block] = before - first
        first = before
    end
    return counts
end

-- The cells below sea level, cell by cell (P04's reading).
function facts.water_by_cells(map, cells_x, cells_z)
    local sea = map.sea_level or 0
    local height_at = map.height
    local below = 0
    for z = 0, cells_z - 1 do
        for x = 0, cells_x - 1 do
            local ground = height_at(map, x, z)
            if ground ~= nil and ground < sea then
                below = below + 1
            end
        end
    end
    return below
end

-- The count a grid's blocks hold, from each block's share: `share(at)` is
-- block at's share in 65536ths (blocks row by row, from 1), and the grid
-- covers `cells_x` x `cells_z` cells in `size` x `size` blocks. Nil when a
-- share does not give a whole count back.
function facts.count_from_shares(share, cells_x, cells_z, size)
    local columns = facts.grid_cells(cells_x, size)
    local rows = facts.grid_cells(cells_z, size)
    local total = 0
    local at = 0
    for row = 1, size do
        local across = rows[row]
        for column = 1, size do
            at = at + 1
            local cells = across * columns[column]
            if cells > 0 then
                if cells >= GRID_EXACT then
                    return nil
                end
                local scaled = share(at) * cells
                local count = (scaled + SHARE_FULL // 2) // SHARE_FULL
                local off = scaled - count * SHARE_FULL
                if count < 0 or count > cells or off > cells or off < -cells then
                    return nil
                end
                total = total + count
            end
        end
    end
    return total
end

-- The cells below sea level from brain.grid's water layer, or nil when the
-- grid cannot give the count exactly.
function facts.water_by_grid(cells_x, cells_z)
    if type(brain) ~= "table" or type(brain.grid) ~= "function" or cells_x <= 0 or cells_z <= 0 then
        return nil
    end
    local size = facts.WATER_GRID
    local ok, grid = pcall(brain.grid, {"water"}, size)
    if not ok or grid == nil then
        return nil
    end
    local shares = grid:totable()
    if #shares ~= size * size then
        return nil
    end
    return facts.count_from_shares(function(at)
        return shares[at]:raw()
    end, cells_x, cells_z, size)
end

-- The map's own facts, the same for every seat: its water (the cells below
-- sea level, from the grid) and its metal patches. Read in start
-- (facts.load_units), on the phase allowance, so the seat's first turn
-- does no work that grows with the map's cells or its metal spots (R26);
-- load_map reads them on the first turn only when start could not. When
-- the grid cannot give the water, the count cell by cell waits for the
-- first turn as before, rather than spend start's allowance.
local map_own = nil

function facts.read_map()
    map_own = nil
    local map = game ~= nil and game.map or nil
    if map == nil then
        return
    end
    local cells_x = map.width or 0
    local cells_z = map:height() or 0
    local covered, amounts = patches_of(map)
    map_own = {
        cells_x = cells_x,
        cells_z = cells_z,
        covered = covered,
        amounts = amounts,
        water_cells = facts.water_by_grid(cells_x, cells_z),
    }
end

-- The share of the cells within the start radius whose depth is at most d,
-- for d from -255 to 255 (index d + 256), as P07's start site reads the
-- map's heights and sea level.
local function depth_cdf(map, start_x, start_z)
    local counts = {}
    for at = 1, 511 do
        counts[at] = 0
    end
    local width = map.width or 0
    local height = map:height() or 0
    local sea = map.sea_level or 0
    local height_at = map.height
    local cx = math.floor(start_x / 16)
    local cz = math.floor(start_z / 16)
    local radius = SITE_RADIUS_CELLS
    local total = 0
    for z = math.max(0, cz - radius), math.min(height - 1, cz + radius) do
        for x = math.max(0, cx - radius), math.min(width - 1, cx + radius) do
            if (z - cz) * (z - cz) + (x - cx) * (x - cx) <= radius * radius then
                local ground = height_at(map, x, z)
                if ground ~= nil then
                    local depth = sea - ground
                    if depth < -255 then
                        depth = -255
                    elseif depth > 255 then
                        depth = 255
                    end
                    counts[depth + 256] = counts[depth + 256] + 1
                    total = total + 1
                end
            end
        end
    end
    local cdf = {}
    local running = 0
    for at = 1, 511 do
        running = running + counts[at]
        cdf[at] = total > 0 and running / total or 0
    end
    return cdf, total > 0
end

-- The share of the start's cells whose depth lies within a type's water
-- limits (P07's site.fit).
function facts.site_fit(index)
    local map_facts = facts.map
    if map_facts == nil or not map_facts.site_known then
        return 0
    end
    local info = facts.info[index]
    local cached = info.site_fit
    if cached ~= nil then
        return cached
    end
    local cdf = map_facts.depth_cdf
    local low = math.max(-256, math.min(255, truncate(info.values.min_water_depth))) + 255 - 1
    local high = math.max(-256, math.min(255, truncate(info.values.max_water_depth))) + 255
    local upper = high >= 0 and cdf[math.min(high, 510) + 1] or 0
    local lower = low >= 0 and cdf[math.min(low, 510) + 1] or 0
    cached = math.max(0, upper - lower)
    info.site_fit = cached
    return cached
end

-- A type's energy and metal per second here, as P07 computes them on the
-- map's mean wind, tide and median patch (scorer.Assembler.batch,
-- decisions.economy_on_map): energy, the wind and tide parts of it, and
-- metal. Cached per type once the map's facts are read.
function facts.output_here(index)
    local info = facts.info[index]
    local cached = info.output
    if cached ~= nil then
        return cached[1], cached[2], cached[3], cached[4]
    end
    local values = info.values
    local map = facts.map
    local wind = values.wind_generator * map.wind_unit
    local tide = values.tidal_generator * map.tidal
    local energy = values.energy_make + math.max(0, -values.energy_use) + wind + tide
    local cells = math.max(0, values.footprint_x) * math.max(0, values.footprint_z)
    local painted = 0
    if map.patch_median > 0 then
        painted = math.min(cells, facts.PATCH_CELLS)
    end
    local under = painted * map.patch_median + (cells - painted) * map.surface_metal
    local metal = values.metal_make + values.extracts_metal * under + info.makes
    info.output = {energy, wind, tide, metal}
    return energy, wind, tide, metal
end

-- The engine's mean wind strength, clamped as the output is.
local function wind_strength(low, high)
    local strength = low
    if high > low then
        strength = (low + high - 1) / 2
    end
    if strength > WIND_LIMIT then
        strength = WIND_LIMIT
    end
    if strength < 0 then
        strength = 0
    end
    return strength
end

-- The map's facts for this seat, read on the first tick. `start` is the
-- seat's start in world units; `others` the other players' starts when
-- they are known.
-- The schema's starts a game of this many players uses, as P04 groups them
-- (`data/mapfacts/facts.py`, `_select_starts`) and P07 picks the group
-- (`mapcontext.choose_schema`): the starts numbered at most the player
-- count, the count raised to the highest start a player is known to
-- stand on; the first that many when the starts are not numbered.
local function select_starts(schema, seats, known)
    local count = seats
    for _, spot in pairs(known) do
        if type(spot.index) == "number" and spot.index > count then
            count = spot.index
        end
    end
    local numbered = {}
    for _, spot in ipairs(schema) do
        if type(spot.index) == "number" and spot.index >= 1 and spot.index <= count then
            numbered[#numbered + 1] = spot
        end
    end
    if #numbered > 0 then
        table.sort(numbered, function(a, b)
            if a.index ~= b.index then
                return a.index < b.index
            end
            if a.x ~= b.x then
                return a.x < b.x
            end
            return a.z < b.z
        end)
        return numbered
    end
    local first = {}
    for at = 1, math.min(count, #schema) do
        first[at] = schema[at]
    end
    return first
end

-- A map fact engine ticket F24 adds (gravity, lava, water damage): 0 when
-- the build has none.
local function map_number(map, key)
    local value = map[key]
    if value == nil then
        return 0
    end
    return number_of(value)
end

function facts.load_map(me, start, others, seats, schema, known)
    local map = game.map
    schema = schema or {}
    known = known or {}
    local result = {start = start, seats = seats, starts_known = false}
    facts.map = result
    if map == nil then
        return result
    end
    local wind_min = number_of(map.wind_min)
    local wind_max = number_of(map.wind_max)
    if wind_max < wind_min then
        wind_min, wind_max = wind_max, wind_min
    end
    result.wind_min = wind_min
    result.wind_max = wind_max
    result.wind_mean = wind_strength(wind_min, wind_max)
    result.tidal = number_of(map.tide)
    local cells_x = map.width or 0
    local cells_z = map:height() or 0
    -- The map's own facts, read in start (facts.read_map), or now when
    -- start could not.
    local own = map_own
    if own == nil or own.cells_x ~= cells_x or own.cells_z ~= cells_z then
        local covered, patch_amounts = patches_of(map)
        own = {covered = covered, amounts = patch_amounts, water_cells = facts.water_by_grid(cells_x, cells_z)}
    end
    -- P04's water share: the cells whose height is below sea level, in
    -- percent, printed to two places. The grid's count is the same count
    -- (facts.water_by_grid); cell by cell only when it cannot give it.
    local below = own.water_cells
    result.water_from = "grid"
    if below == nil then
        below = facts.water_by_cells(map, cells_x, cells_z)
        result.water_from = "cells"
    end
    result.water_cells = below
    local share = 100 * below / math.max(1, cells_x * cells_z)
    result.water_share = math.floor(share * 100 + 0.5) / 100
    result.map_area = cells_x * cells_z
    local spots, amounts = own.covered, own.amounts
    local total = 0
    local most = 0
    for _, amount in ipairs(amounts) do
        total = total + amount
        if amount > most then
            most = amount
        end
    end
    result.metal_patches = #amounts
    result.metal_total = total
    result.patch_median = median(amounts)
    result.patch_max = most
    result.surface_metal = math.max(0, number_of(map.surface_metal))
    result.no_patches = #amounts == 0 and 1 or 0
    -- The schema's starts a game of these players uses: their mean and
    -- closest distance apart, and each one's distance to the nearest metal
    -- cell's centre (P04's `schemas`).
    if start ~= nil and start.index == nil then
        for _, spot in ipairs(schema) do
            if spot.x == start.x and spot.z == start.z then
                start.index = spot.index
            end
        end
    end
    local with_own = {}
    for player, spot in pairs(known) do
        with_own[player] = spot
    end
    if start ~= nil then
        with_own[-1] = start
    end
    local starts = select_starts(schema, seats, with_own)
    local pair_sum, pairs_seen, pair_min = 0, 0, nil
    for left = 1, #starts do
        for right = left + 1, #starts do
            local apart = distance(starts[left].x, starts[left].z, starts[right].x, starts[right].z)
            pair_sum = pair_sum + apart
            pairs_seen = pairs_seen + 1
            if pair_min == nil or apart < pair_min then
                pair_min = apart
            end
        end
    end
    -- Before engine ticket F23 a replay seat is given no starts (its map's
    -- start list is empty): its start columns read 0 and are marked unknown.
    result.starts_known = #starts > 0
    result.start_mean = pairs_seen > 0 and pair_sum / pairs_seen or 0
    result.start_min = pair_min or 0
    -- The nearest cell by squared distance, then one square root: the
    -- root is correctly rounded and never decreasing, so it is the same
    -- number as the least of every cell's root.
    local metal_sum, metal_min = 0, nil
    for _, spot in ipairs(starts) do
        local least = nil
        local sx, sz = spot.x, spot.z
        for index = 1, #spots do
            local cell = spots[index]
            local dx = sx - (cell.cx * 16 + 8)
            local dz = sz - (cell.cz * 16 + 8)
            local apart = dx * dx + dz * dz
            if least == nil or apart < least then
                least = apart
            end
        end
        local nearest = least ~= nil and math.sqrt(least) or nil
        if nearest ~= nil then
            metal_sum = metal_sum + nearest
            if metal_min == nil or nearest < metal_min then
                metal_min = nearest
            end
        end
    end
    result.metal_dist_mean = (#starts > 0 and metal_min ~= nil) and metal_sum / #starts or 0
    result.metal_dist_min = metal_min or 0
    -- The nearest other player's start (P07: the nearest other commander),
    -- else P07's fallback, the schema's least distance apart.
    local nearest_other = nil
    if start ~= nil then
        for _, spot in ipairs(others) do
            local apart = distance(start.x, start.z, spot.x, spot.z)
            if nearest_other == nil or apart < nearest_other then
                nearest_other = apart
            end
        end
    end
    result.nearest_other_start = nearest_other or result.start_min
    result.gravity = map_number(map, "gravity")
    result.lava = map_number(map, "lava") ~= 0 and 1 or 0
    result.water_damage = map_number(map, "water_damage") > 0 and 1 or 0
    local metal = number_of(me.metal)
    local energy = number_of(me.energy)
    result.start_metal = metal > 0 and metal or DEFAULT_START_RESOURCES
    result.start_energy = energy > 0 and energy or DEFAULT_START_RESOURCES
    result.site_known = false
    result.start_water = 0
    if start ~= nil then
        local cdf, known = depth_cdf(map, start.x, start.z)
        result.depth_cdf = cdf
        result.site_known = known
        if known then
            -- Water is depth above 0: the share past depth 0.
            result.start_water = 1 - cdf[256]
        end
    end
    -- The wind and tide output of one unit of coefficient on this map.
    result.wind_unit = result.wind_mean / WIND_LIMIT
    return result
end

facts.number_of = number_of

return facts
