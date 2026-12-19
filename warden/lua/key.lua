-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- A unit's definition to the 32-number key.
--
-- `keys.rows` reads plain unit and weapon records (the same fields P05
-- stores) and returns each unit's numbers and category words.
-- `keys.forward` runs the trained encoder. Inside a match, `keys.begin`
-- during start and `keys.advance` once a tick do that work in slices:
-- menus, weapon damage and the float forward each stay inside a tick.
-- Pass a network to `keys.begin` to run that `.oann` instead of the float
-- weights. Nothing in the tensor is a unit, mod or version name: those
-- words are used only to drop category words that would stand in for one.
-- The learned brain starts the job on the seat's first turn (plan.lua),
-- with `keys.spec` the package's `keyspec.lua`, and a reader of the keys
-- tests `keys.ready` (and `keys.ready_tick`, the slice count it took).

local keys = {
    ready = false,
    by_index = {},
    spec = nil,
    menu_entries = 0,
    ticks = 0,
}

-- Slices for one tick. Damage is the costly call; a few hundred stay far
-- under the two million instructions a tick refills.
local COPY_UNITS = 40
local MENU_UNITS = 24
local INVERT_UNITS = 40
local DAMAGE_CALLS = 1500
-- The rows: each unit's numbers and words, the type order, the package's
-- word cut and the numeric columns. In one call this was a single turn of
-- 7.96 million instructions on Escalation 10.1 (552 types), past the
-- 250 milliseconds a turn may take on a busy computer at about 3,800 types.
local DESCRIBE_UNITS = 30
local CUT_WORDS = 6
local APPLY_UNITS = 60
local NUMERIC_UNITS = 120
local FORWARD_UNITS = 6

local TOKEN = 255
local SLOTS = {"weapon1", "weapon2", "weapon3", "explode_as", "self_destruct_as"}
local SLOT_FIELDS = {
    weapon1 = "weapon1",
    weapon2 = "weapon2",
    weapon3 = "weapon3",
    explode_as = "explodeas",
    self_destruct_as = "selfdestructas",
}

local function fold(text)
    local chars = {}
    for index = 1, #text do
        local byte = string.byte(text, index)
        if byte >= 65 and byte <= 90 then
            byte = byte + 32
        end
        chars[index] = string.char(byte)
    end
    return table.concat(chars)
end

local function token_of(text)
    if #text <= TOKEN then
        return text
    end
    return string.sub(text, 1, TOKEN)
end

local function whole(value)
    if type(value) == "boolean" then
        if value then
            return 1
        end
        return 0
    end
    if type(value) ~= "number" then
        return 0
    end
    local integer = math.tointeger(value)
    if integer ~= nil then
        return integer
    end
    local toward = math.modf(value)
    return toward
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

-- The float a 32-bit pattern holds, matching P05's bits.
-- The script host removes string.pack. Every binary32 value is an exact
-- Lua number, so scaling the integer significand by a power of two is exact.
local function float_bits(bits)
    local pattern = whole(bits) % 4294967296
    local sign = 1
    if pattern >= 2147483648 then
        sign = -1
        pattern = pattern - 2147483648
    end
    local exponent = pattern // 8388608
    local fraction = pattern % 8388608
    if exponent == 255 then
        if fraction == 0 then
            return sign * math.huge
        end
        return 0 / 0
    end
    local power = -149
    if exponent ~= 0 then
        fraction = fraction + 8388608
        power = exponent - 150
    end
    local magnitude = fraction
    if power > 0 then
        for _ = 1, power do
            magnitude = magnitude * 2
        end
    elseif power < 0 then
        for _ = 1, -power do
            magnitude = magnitude / 2
        end
    end
    return sign * magnitude
end

local function fixed(raw)
    return whole(raw) / 65536
end

local function letter(byte)
    return (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
end

local function whole_word(text, word)
    local from = 1
    while true do
        local at, till = string.find(text, word, from, true)
        if at == nil then
            return false
        end
        local before = 0
        local after = 0
        if at > 1 then
            before = string.byte(text, at - 1)
        end
        if till < #text then
            after = string.byte(text, till + 1)
        end
        if not letter(before) and not letter(after) then
            return true
        end
        from = at + 1
    end
end

local function blocked(word, names, spec)
    for index = 1, #names do
        local name = names[index]
        if name ~= "" and string.find(word, name, 1, true) ~= nil then
            return true
        end
    end
    local fragments = spec.drop_substrings or {}
    for index = 1, #fragments do
        local fragment = fragments[index]
        if fragment ~= "" and string.find(word, fragment, 1, true) ~= nil then
            return true
        end
    end
    local wholes = spec.drop_words or {}
    for index = 1, #wholes do
        if whole_word(word, wholes[index]) then
            return true
        end
    end
    return false
end

local function empty_slot()
    return {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
end

local function slot_numbers(weapon)
    if weapon == nil or whole(weapon.id) == 0 then
        return empty_slot()
    end
    local stats = weapon.override or {0, 0, 0, 0}
    return {
        whole(weapon.range),
        whole(weapon.reload_ticks),
        whole(weapon.area),
        whole(weapon.damage_default),
        whole(weapon.accuracy),
        whole(weapon.burst),
        whole(weapon.burst_rate),
        whole(stats[1]),
        whole(stats[2]),
        whole(stats[3]),
        whole(stats[4]),
    }
end

-- Category words of one unit before the package-wide rare-word cut.
-- Exact unit-name matches and ALL are left off. Spelling is folded.
-- `banned` is built once for the catalog; rebuilding it per unit is what
-- pushed a large package past the wall-clock limit on one tick.
local function own_categories(tags, banned)
    local chosen = {}
    for index = 1, #tags do
        local token = token_of(tags[index])
        if token ~= "" then
            local key = fold(token)
            if not banned[key] then
                chosen[key] = key
            end
        end
    end
    local list = {}
    for key in pairs(chosen) do
        list[#list + 1] = key
    end
    table.sort(list)
    return list
end

local function by_weapon_name(weapons)
    local map = {}
    for index = 1, #weapons do
        local weapon = weapons[index]
        local name = weapon.name
        if type(name) == "string" and name ~= "" and map[fold(name)] == nil then
            map[fold(name)] = weapon
        end
    end
    return map
end

local function prepare_catalog(catalog)
    local builders = {}
    local banned = {all = true}
    for index = 1, #catalog do
        local name = catalog[index].unit_name or ""
        if name ~= "" then
            local folded = fold(token_of(name))
            builders[folded] = catalog[index]
            banned[folded] = true
        end
    end
    return {builders = builders, banned = banned}
end

-- One unit's named numbers and its category words, from its record.
-- `prepared` is the catalog index from `prepare_catalog`. Without it the
-- index is built for this call, which is the right cost for one unit and
-- the wrong cost inside a loop.
function keys.describe(unit, catalog, weapons, prepared)
    if prepared == nil then
        prepared = prepare_catalog(catalog)
    end
    local builders = prepared.builders
    local mobile = 0
    local plant = 0
    local built = unit.built_by or {}
    for index = 1, #built do
        local builder = builders[fold(built[index])]
        if builder ~= nil then
            if whole(builder.bmcode) ~= 0 then
                mobile = mobile + 1
            else
                plant = plant + 1
            end
        end
    end
    local named = {
        build_cost_energy = whole(unit.build_cost_energy),
        build_cost_metal = whole(unit.build_cost_metal),
        build_time = whole(unit.build_time),
        worker_time = whole(unit.worker_time),
        energy_make = float_bits(unit.energy_make_bits),
        energy_use = float_bits(unit.energy_use_bits),
        metal_make = float_bits(unit.metal_make_bits),
        makes_metal = whole(unit.makes_metal),
        wind_generator = float_bits(unit.wind_generator_bits),
        tidal_generator = float_bits(unit.tidal_generator_bits),
        extracts_metal = float_bits(unit.extracts_metal_bits),
        energy_storage = float_bits(unit.energy_storage_bits),
        metal_storage = float_bits(unit.metal_storage_bits),
        max_damage = whole(unit.max_damage),
        max_velocity = fixed(unit.max_velocity_raw),
        acceleration = fixed(unit.acceleration_raw),
        brake_rate = fixed(unit.brake_rate_raw),
        sight_distance = whole(unit.sight_distance),
        radar_distance = whole(unit.radar_distance),
        sonar_distance = whole(unit.sonar_distance),
        footprint_x = whole(unit.footprint_x),
        footprint_z = whole(unit.footprint_z),
        max_slope = whole(unit.max_slope),
        max_water_depth = whole(unit.max_water_depth),
        max_water_slope = whole(unit.max_water_slope),
        min_water_depth = whole(unit.min_water_depth),
        bmcode = whole(unit.bmcode),
        builder = flag(unit.builder),
        canmove = flag(unit.canmove),
        canfly = flag(unit.canfly),
        canhover = flag(unit.canhover),
        commander = flag(unit.commander),
        candgun = flag(unit.candgun),
        downloadable = flag(unit.downloadable),
        built_by_count = #built,
        built_by_mobile_count = mobile,
        built_by_plant_count = plant,
        builds_count = #(unit.builds or {}),
    }
    for slot = 1, #SLOTS do
        local which = SLOTS[slot]
        local ref = unit[which]
        local weapon = nil
        if type(ref) == "string" and ref ~= "" then
            weapon = weapons[fold(ref)]
        end
        local numbers = slot_numbers(weapon)
        local fields = {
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
        for field = 1, #fields do
            named[which .. "_" .. fields[field]] = numbers[field]
        end
    end
    local tags = {}
    local raw = unit.category or {}
    for index = 1, #raw do
        tags[index] = tostring(raw[index])
    end
    return named, own_categories(tags, prepared.banned)
end

local function type_order(catalog)
    local order = {}
    for index = 1, #catalog do
        order[index] = index
    end
    table.sort(order, function(left, right)
        local a = catalog[left]
        local b = catalog[right]
        local af = fold(a.unit_name or "")
        local bf = fold(b.unit_name or "")
        if af == bf then
            return (a.unit_name or "") < (b.unit_name or "")
        end
        return af < bf
    end)
    return order
end

-- Package-wide cut: mask width, then rare words and words that name
-- something. The three steps are separate so a match can run them a few
-- words at a time (`keys.advance`); `keys.cut` runs them in one call.
local function cut_count(rows, spec)
    local width = spec.mask_types or 512
    local names = {}
    for index = 1, #rows do
        names[index] = fold(token_of(rows[index].unit_name or ""))
    end
    for position = 1, #rows do
        if position >= width then
            rows[position].categories = {}
        end
    end
    local support = {}
    local words = {}
    for index = 1, #rows do
        local seen = {}
        local categories = rows[index].categories
        for word = 1, #categories do
            local folded = categories[word]
            if not seen[folded] then
                seen[folded] = true
                if support[folded] == nil then
                    words[#words + 1] = folded
                end
                support[folded] = (support[folded] or 0) + 1
            end
        end
    end
    return {names = names, support = support, words = words, dropped = {}}
end

-- Whether each word from `first` to `last` of the count's list is dropped.
local function cut_block(count, spec, first, last)
    for at = first, last do
        local word = count.words[at]
        if count.support[word] < 3 or blocked(word, count.names, spec) then
            count.dropped[word] = true
        end
    end
end

local function cut_apply(rows, count, first, last)
    local dropped = count.dropped
    for index = first, last do
        local kept = {}
        local seen = {}
        local categories = rows[index].categories
        for word = 1, #categories do
            local folded = categories[word]
            if not dropped[folded] and not seen[folded] then
                seen[folded] = true
                kept[#kept + 1] = folded
            end
        end
        table.sort(kept)
        rows[index].categories = kept
    end
end

function keys.cut(rows, spec)
    local count = cut_count(rows, spec)
    cut_block(count, spec, 1, #count.words)
    cut_apply(rows, count, 1, #rows)
    return rows
end

local function numeric_of(row, columns)
    local named = row.named
    local numeric = {}
    for column = 1, #columns do
        numeric[column] = named[columns[column]] or 0
    end
    row.numeric = numeric
end

function keys.rows(catalog, weapons, spec)
    local mapped = by_weapon_name(weapons)
    local prepared = prepare_catalog(catalog)
    local described = {}
    for index = 1, #catalog do
        local named, categories = keys.describe(catalog[index], catalog, mapped, prepared)
        described[index] = {
            unit_name = catalog[index].unit_name or "",
            named = named,
            categories = categories,
        }
    end
    local order = type_order(described)
    local ordered = {}
    for position = 1, #order do
        ordered[position] = described[order[position]]
    end
    keys.cut(ordered, spec)
    local columns = spec.columns
    for index = 1, #ordered do
        numeric_of(ordered[index], columns)
    end
    return ordered
end

local function log_scale(value)
    local magnitude = value
    if magnitude < 0 then
        magnitude = -magnitude
    end
    local signed = math.log(1 + magnitude)
    if value < 0 then
        return -signed
    end
    return signed
end

function keys.scale(numeric, categories, spec)
    local present = {}
    for index = 1, #categories do
        present[categories[index]] = true
    end
    local scaled = {}
    local count = #numeric
    for index = 1, count do
        scaled[index] = log_scale(numeric[index])
    end
    local vocab = spec.vocab
    for index = 1, #vocab do
        local bit = 0
        if present[vocab[index]] then
            bit = 1
        end
        scaled[count + index] = bit
    end
    local mean = spec.mean
    local std = spec.std
    local limit = spec.clip
    for index = 1, #scaled do
        local value = (scaled[index] - mean[index]) / std[index]
        if type(limit) == "number" then
            if value > limit then
                value = limit
            elseif value < -limit then
                value = -limit
            end
        end
        scaled[index] = value
    end
    return scaled
end

local function linear(weight, bias, input)
    local out = {}
    for row = 1, #weight do
        local sum = bias[row]
        local coeffs = weight[row]
        for col = 1, #input do
            sum = sum + coeffs[col] * input[col]
        end
        out[row] = sum
    end
    return out
end

local function relu(values)
    local out = {}
    for index = 1, #values do
        local value = values[index]
        if value < 0 then
            value = 0
        end
        out[index] = value
    end
    return out
end

-- The script host's math library has exp and not tanh.
local function tanh(value)
    if value > 20 then
        return 1
    end
    if value < -20 then
        return -1
    end
    local doubled = math.exp(2 * value)
    return (doubled - 1) / (doubled + 1)
end

-- Float encoder. The same weights the `.oann` was quantised from.
function keys.forward(scaled, spec)
    local weights = spec.weights
    local hidden = relu(linear(weights.hidden_weight, weights.hidden_bias, scaled))
    local raw = linear(weights.out_weight, weights.out_bias, hidden)
    local key = {}
    for index = 1, #raw do
        key[index] = tanh(raw[index])
    end
    return key
end

function keys.from_network(network, scaled)
    local tensor = brain.tensor(scaled, {#scaled})
    local out = network:run({numbers = tensor})
    local port = out.key
    local key = {}
    for index = 1, 32 do
        local cell = port:get(index)
        if type(cell) == "number" then
            key[index] = cell
        else
            key[index] = cell:tonumber()
        end
    end
    return key
end

-- The number P05 prints with `whole`: a Lua number, or the fixed-point
-- value's own number, not its 16.16 raw count.
local function brain_whole(value)
    if type(value) == "number" then
        return whole(value)
    end
    if type(value) == "userdata" or type(value) == "table" then
        local as_number = value.tonumber
        if type(as_number) == "function" then
            return whole(as_number(value))
        end
    end
    return 0
end

-- The 16.16 count P05 stores for velocity, acceleration and brake rate.
local function brain_raw(value)
    if type(value) == "userdata" or type(value) == "table" then
        local as_raw = value.raw
        if type(as_raw) == "function" then
            return whole(as_raw(value))
        end
    end
    return brain_whole(value)
end

local function brain_bits(value)
    if type(value) == "userdata" or type(value) == "table" then
        local as_bits = value.bits
        if type(as_bits) == "function" then
            return whole(as_bits(value))
        end
    end
    if type(value) == "number" then
        return whole(value)
    end
    return 0
end

local function brain_text(value)
    if type(value) ~= "string" then
        return nil
    end
    if value == "" then
        return nil
    end
    return value
end

-- One brain `units[index]` as the plain record `keys.describe` reads.
function keys.record_from_brain(record)
    local tags = {}
    local category = record.category
    if type(category) == "table" then
        for index = 1, #category do
            tags[index] = tostring(category[index])
        end
    end
    return {
        unit_name = brain_text(record.unitname) or "",
        build_cost_energy = brain_whole(record.buildcostenergy),
        build_cost_metal = brain_whole(record.buildcostmetal),
        build_time = brain_whole(record.buildtime),
        worker_time = brain_whole(record.workertime),
        energy_make_bits = brain_bits(record.energymake),
        energy_use_bits = brain_bits(record.energyuse),
        metal_make_bits = brain_bits(record.metalmake),
        makes_metal = brain_whole(record.makesmetal),
        wind_generator_bits = brain_bits(record.windgenerator),
        tidal_generator_bits = brain_bits(record.tidalgenerator),
        extracts_metal_bits = brain_bits(record.extractsmetal),
        energy_storage_bits = brain_bits(record.energystorage),
        metal_storage_bits = brain_bits(record.metalstorage),
        max_damage = brain_whole(record.maxdamage),
        max_velocity_raw = brain_raw(record.maxvelocity),
        acceleration_raw = brain_raw(record.acceleration),
        brake_rate_raw = brain_raw(record.brakerate),
        sight_distance = brain_whole(record.sightdistance),
        radar_distance = brain_whole(record.radardistance),
        sonar_distance = brain_whole(record.sonardistance),
        footprint_x = brain_whole(record.footprintx),
        footprint_z = brain_whole(record.footprintz),
        max_slope = brain_whole(record.maxslope),
        max_water_depth = brain_whole(record.maxwaterdepth),
        max_water_slope = brain_whole(record.maxwaterslope),
        min_water_depth = brain_whole(record.minwaterdepth),
        bmcode = brain_whole(record.bmcode),
        builder = flag(record.builder),
        canmove = flag(record.canmove),
        canfly = flag(record.canfly),
        canhover = flag(record.canhover),
        commander = flag(record.commander),
        candgun = flag(record.candgun),
        downloadable = flag(record.downloadable),
        category = tags,
        weapon1 = brain_text(record.weapon1),
        weapon2 = brain_text(record.weapon2),
        weapon3 = brain_text(record.weapon3),
        explode_as = brain_text(record.explodeas),
        self_destruct_as = brain_text(record.selfdestructas),
        built_by = {},
        builds = {},
    }
end

local function weapon_number(value, missing)
    if value == nil then
        return missing
    end
    if type(value) == "number" or type(value) == "userdata" or type(value) == "table" then
        return brain_whole(value)
    end
    return missing
end

-- Players' menu (F17). A missing list is empty. A builder with no menu is
-- not a hole in the catalog, so the length of a sparse side table is never
-- taken. Names that are not in the catalog are dropped, and a repeated
-- name counts once, matching the players' menu the training rows use.
local function menu_names(record, known)
    if game == nil or type(game.build_menu) ~= "function" then
        return {}
    end
    local menu = game.build_menu(record)
    local kind = type(menu)
    if kind ~= "table" and kind ~= "userdata" then
        return {}
    end
    local names = {}
    local seen = {}
    for slot = 1, #menu do
        local built = menu[slot]
        local name = nil
        if type(built) == "string" then
            name = built
        elseif type(built) == "userdata" or type(built) == "table" then
            name = built.unitname
        end
        if type(name) == "string" and name ~= "" then
            local folded = fold(name)
            local canonical = known[folded]
            if canonical ~= nil and not seen[folded] then
                seen[folded] = true
                names[#names + 1] = canonical
            end
        end
    end
    return names
end

-- The type order `type_order` gives, from names folded once.
local function folded_order(described)
    local order = {}
    local folded = {}
    for index = 1, #described do
        order[index] = index
        folded[index] = fold(described[index].unit_name or "")
    end
    table.sort(order, function(left, right)
        local af = folded[left]
        local bf = folded[right]
        if af == bf then
            return (described[left].unit_name or "") < (described[right].unit_name or "")
        end
        return af < bf
    end)
    return order
end

-- The rows `keys.rows` makes, a slice a tick: prepare, describe, order,
-- count, cut, apply, numeric.
local function advance_rows()
    local step = keys._rows_step
    local catalog = keys._catalog
    if step == nil then
        keys._mapped = by_weapon_name(keys._weapon_rows)
        keys._prepared = prepare_catalog(catalog)
        keys._described = {}
        keys._index = 1
        keys._rows_step = "describe"
    elseif step == "describe" then
        local last = math.min(keys._index + DESCRIBE_UNITS - 1, #catalog)
        while keys._index <= last do
            local record = catalog[keys._index]
            local named, categories = keys.describe(record, catalog, keys._mapped, keys._prepared)
            keys._described[keys._index] = {unit_name = record.unit_name or "", named = named, categories = categories}
            keys._index = keys._index + 1
        end
        if keys._index > #catalog then
            keys._rows_step = "order"
        end
    elseif step == "order" then
        local order = folded_order(keys._described)
        local ordered = {}
        for position = 1, #order do
            ordered[position] = keys._described[order[position]]
        end
        keys._rows = ordered
        keys._described = nil
        keys._rows_step = "count"
    elseif step == "count" then
        keys._count = cut_count(keys._rows, keys.spec)
        keys._index = 1
        keys._rows_step = "cut"
    elseif step == "cut" then
        local last = math.min(keys._index + CUT_WORDS - 1, #keys._count.words)
        cut_block(keys._count, keys.spec, keys._index, last)
        keys._index = last + 1
        if keys._index > #keys._count.words then
            keys._index = 1
            keys._rows_step = "apply"
        end
    elseif step == "apply" then
        local last = math.min(keys._index + APPLY_UNITS - 1, #keys._rows)
        cut_apply(keys._rows, keys._count, keys._index, last)
        keys._index = last + 1
        if keys._index > #keys._rows then
            keys._index = 1
            keys._rows_step = "numeric"
        end
    elseif step == "numeric" then
        local last = math.min(keys._index + NUMERIC_UNITS - 1, #keys._rows)
        for index = keys._index, last do
            numeric_of(keys._rows[index], keys.spec.columns)
        end
        keys._index = last + 1
        if keys._index > #keys._rows then
            keys._count = nil
            keys._by_name = {}
            keys._index = 1
            keys._phase = "forward"
        end
    end
end

local function advance_copy()
    local last = math.min(keys._index + COPY_UNITS - 1, #units)
    while keys._index <= last do
        local record = keys.record_from_brain(units[keys._index])
        keys._catalog[keys._index] = record
        if record.unit_name ~= "" then
            local folded = fold(record.unit_name)
            if keys._known[folded] == nil then
                keys._known[folded] = record.unit_name
            end
        end
        keys._index = keys._index + 1
    end
    if keys._index > #units then
        keys._phase = "menu"
        keys._index = 1
    end
end

local function advance_menu()
    local count = #keys._catalog
    local last = math.min(keys._index + MENU_UNITS - 1, count)
    while keys._index <= last do
        local names = menu_names(units[keys._index], keys._known)
        keys._catalog[keys._index].builds = names
        keys.menu_entries = keys.menu_entries + #names
        keys._index = keys._index + 1
    end
    if keys._index > count then
        keys._by_fold = {}
        for index = 1, count do
            local name = keys._catalog[index].unit_name
            keys._catalog[index].built_by = {}
            if name ~= "" then
                local folded = fold(name)
                if keys._by_fold[folded] == nil then
                    keys._by_fold[folded] = index
                end
            end
        end
        keys._phase = "invert"
        keys._index = 1
    end
end

local function advance_invert()
    local count = #keys._catalog
    local last = math.min(keys._index + INVERT_UNITS - 1, count)
    while keys._index <= last do
        local builder = keys._catalog[keys._index]
        local built = builder.builds or {}
        if builder.unit_name ~= "" then
            for slot = 1, #built do
                local target_at = keys._by_fold[fold(built[slot])]
                if target_at ~= nil then
                    local target = keys._catalog[target_at]
                    local builders = target.built_by
                    builders[#builders + 1] = builder.unit_name
                end
            end
        end
        keys._index = keys._index + 1
    end
    if keys._index > count then
        keys._phase = "arm"
        keys._index = 1
    end
end

-- Weapons are named by the lookup key a unit stores (`ARMAAS_WEAPON1`),
-- not by the display name on the weapon. Only those keys are scanned.
local function advance_arm()
    local seen = {}
    local jobs = {}
    for index = 1, #keys._catalog do
        local unit = units[index]
        for slot = 1, #SLOTS do
            local field = SLOT_FIELDS[SLOTS[slot]]
            local name = brain_text(unit[field])
            if name ~= nil and not seen[fold(name)] then
                seen[fold(name)] = true
                local weapon = weapons[name]
                if weapon ~= nil then
                    jobs[#jobs + 1] = {
                        name = name,
                        weapon = weapon,
                        default = 0,
                        count = 0,
                        least = 0,
                        most = 0,
                        sum = 0,
                        at = 1,
                        started = false,
                    }
                end
            end
        end
    end
    keys._jobs = jobs
    keys._job = 1
    keys._weapon_rows = {}
    keys._phase = "damage"
end

local function emit_weapon(job)
    local weapon = job.weapon
    local reach = weapon.range
    local range = 32767
    if type(reach) == "number" or type(reach) == "userdata" or type(reach) == "table" then
        range = brain_whole(reach)
    end
    local id = 0
    local index_of = weapon.index
    if type(index_of) == "function" then
        id = brain_whole(index_of(weapon))
    end
    keys._weapon_rows[#keys._weapon_rows + 1] = {
        id = id,
        name = job.name,
        range = range,
        reload_ticks = weapon_number(weapon.reloadtime, 0),
        area = weapon_number(weapon.areaofeffect, 0),
        damage_default = job.default,
        accuracy = weapon_number(weapon.accuracy, 0),
        burst = weapon_number(weapon.burst, 0),
        burst_rate = weapon_number(weapon.burstrate, 0),
        override = {job.count, job.least, job.most, job.sum},
    }
end

local function advance_damage()
    local calls = 0
    local count = #units
    while keys._job <= #keys._jobs and calls < DAMAGE_CALLS do
        local job = keys._jobs[keys._job]
        if not job.started then
            job.default = brain_whole(job.weapon:damage())
            job.started = true
            calls = calls + 1
        end
        while job.at <= count and calls < DAMAGE_CALLS do
            local dealt = brain_whole(job.weapon:damage(units[job.at]))
            if dealt ~= job.default then
                job.count = job.count + 1
                job.sum = job.sum + dealt
                if job.count == 1 or dealt < job.least then
                    job.least = dealt
                end
                if job.count == 1 or dealt > job.most then
                    job.most = dealt
                end
            end
            job.at = job.at + 1
            calls = calls + 1
        end
        if job.at > count then
            emit_weapon(job)
            keys._job = keys._job + 1
        end
    end
    if keys._job > #keys._jobs then
        keys._phase = "rows"
    end
end

local function advance_forward()
    local rows = keys._rows
    local last = math.min(keys._index + FORWARD_UNITS - 1, #rows)
    while keys._index <= last do
        local row = rows[keys._index]
        local scaled = keys.scale(row.numeric, row.categories, keys.spec)
        local key
        if keys._net ~= nil then
            key = keys.from_network(keys._net, scaled)
        else
            key = keys.forward(scaled, keys.spec)
        end
        keys._by_name[fold(row.unit_name)] = key
        keys._index = keys._index + 1
    end
    if keys._index > #rows then
        keys.by_index = {}
        for index = 1, #keys._catalog do
            keys.by_index[index] = keys._by_name[fold(keys._catalog[index].unit_name)]
        end
        keys.ready = true
        keys.ready_tick = keys.ticks
        keys._phase = "done"
    end
end

-- Reset the per-match job. Start calls this and nothing else: menus are
-- empty during start, and walking every weapon there spends the budget.
function keys.begin(network)
    keys.ready = false
    keys.by_index = {}
    keys.menu_entries = 0
    keys.ticks = 0
    keys._net = network
    keys._phase = "copy"
    keys._index = 1
    keys._catalog = {}
    keys._known = {}
    keys._weapon_rows = {}
    keys._jobs = {}
    keys._job = 1
    keys._rows = {}
    keys._rows_step = nil
    keys._by_name = {}
    keys._by_fold = {}
end

-- One slice. Returns whether every unit's key is ready.
function keys.advance()
    if keys.ready then
        return true
    end
    if keys._phase == nil then
        keys.begin(nil)
    end
    keys.ticks = keys.ticks + 1
    if keys._phase == "copy" then
        advance_copy()
    elseif keys._phase == "menu" then
        advance_menu()
    elseif keys._phase == "invert" then
        advance_invert()
    elseif keys._phase == "arm" then
        advance_arm()
    elseif keys._phase == "damage" then
        advance_damage()
    elseif keys._phase == "rows" then
        advance_rows()
    elseif keys._phase == "forward" then
        advance_forward()
    end
    return keys.ready
end

-- Run every slice. A match must not call this from start: the slices exist
-- so each tick stays inside its allowance. The plain-record check uses
-- `keys.rows` and does not come through here.
function keys.fill(network)
    if keys.ready and keys._net == network then
        return keys.by_index
    end
    keys.begin(network)
    local guard = 0
    while not keys.ready do
        keys.advance()
        guard = guard + 1
        if guard > 100000 then
            error("the key job did not finish")
        end
    end
    return keys.by_index
end

return keys
