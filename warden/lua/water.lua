-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The water rule (I12, from R01's study of the losses): the production
-- network sees the routes, but on a map where only boats and hovercraft
-- reach the enemy it still built a land army and lost to ships. Until a
-- network learns it, the draw is steered:
--
--   when the seat remembers an enemy unit that needs water under it or
--   hovers, or the route answer says no land or steep unit reaches the
--   nearest enemy start (route.land and route.steep 0, "the cut"), and the
--   builder's menu holds a plant that builds armed boats, hovercraft or
--   amphibious units that reach, while the seat has started no such plant,
--   that plant is drawn eight times more often (BONUS), and under the cut
--   every other plant ten times less often (PENALTY on the logit): the next
--   factory is one that builds them;
--   under the cut, a plant whose menu holds an armed unit that reaches
--   draws its armed ground units that do not reach ten times less often.
--   A choice with no option that reaches is left alone (I12 attempt 2: in
--   the base game and some mods, where the menus often have none, the first
--   rule weighed down every plant and the land army that defends the
--   home, and draws became losses).
--
-- R43 round 10 (the maintainer: "Metal Gridlock - no two spawns are connected via land, but we build a land
-- army"; round 9 held up to 1,401 land units at home there and launched no aircraft):
--   where only fliers reach (no land, steep, hovercraft or amphibious route and no shared sea), the plant the
--   rule wants is one that builds armed fliers;
--   under the cut, once the seat has GUARD_UNITS armed ground units that do not reach (the home's defence),
--   no more of them are drawn;
--   where ships reach and the seat has started a plant that builds them, a plant whose reaching units are
--   hovercraft or amphibious is drawn ten times less often (round 9's island maps: our won games' army was
--   52 to 76% ships, our lost and drawn ones 30 to 42% ships and 28 to 49% hovercraft).
--
-- Everything is read from a type's numbers (facts.info) and the route
-- answer (rows.lua); no name of a unit, a mod or a map.

local econ = require("econ")
local facts = require("facts")
local rows = require("rows")
local sight = require("sight")

local water = {}

-- On when the option `opening` is `water` or a later value (opening.lua,
-- choice.setup); with `free`, the scores pass unchanged.
water.on = true
water.PENALTY = math.log(10)
water.BONUS = math.log(8)
water.GUARD_UNITS = 24
-- R43 round 11: with a ship plant started where ships reach, hovercraft and amphibious armed units hold at most
-- HOVER_SHARE of the seat's armed mobile metal (round 10: no new hover plants moved the island mix only from
-- 25% to 20% hovercraft; island wins ran 9 to 17%).
water.HOVER_SHARE = 0.15
water.counts = {air_only = 0, guard = 0, hover = 0}
-- Decisions the rule moved, for the status lines.
water.steered = 0

local armed_cache = {}
local plant_cache = {}

-- An armed unit that moves on the ground or the water (not a builder, not a
-- commander, not a flier).
local function armed_ground(type_index)
    local cached = armed_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local result = false
    if info ~= nil then
        local values = info.values
        result = info.mobile and info.dps > 0 and not info.is_builder and not info.is_commander
            and values.canfly == 0 and values.canmove ~= 0
    end
    armed_cache[type_index] = result
    return result
end

-- A plant's menu: whether it holds armed ground units, and whether one of
-- them is a boat, hovercraft or amphibious unit that reaches the enemy.
-- The reach is the route answer's, so the result is kept once it is known.
-- Measurement (R43 round 4): where ships reach the enemy (route.sea_shared),
-- only a plant that builds reaching armed ships answers the rule.
water.SHIPS_FIRST = true

local function plant_kind(type_index)
    local cached = plant_cache[type_index]
    if cached ~= nil then
        return cached
    end
    local info = facts.info[type_index]
    local kind = {plant = false, armed = false, reaching = false, ship = false, air = false, hover = false}
    if facts.is_plant(info) then
        kind.plant = true
        for _, option in ipairs(info.menu or {}) do
            local made = facts.info[option]
            if made ~= nil and made.mobile and made.dps > 0 and not made.is_builder and not made.is_commander
                and made.values.canfly ~= 0 then
                kind.air = true
            end
            if armed_ground(option) then
                kind.armed = true
                local family = rows.option_family(option)
                if (family == "ship" or family == "hover" or family == "amphibious") and rows.option_reaches(option) == 1 then
                    kind.reaching = true
                    if family == "ship" then
                        kind.ship = true
                    else
                        kind.hover = true
                    end
                end
            end
        end
    end
    plant_cache[type_index] = kind
    return kind
end

-- Whether the seat has started a plant that builds reaching water units (`want` "ship", "air" or nil for any
-- reaching water unit).
local function answers(kind, want)
    if want == "ship" then
        return kind.ship
    elseif want == "air" then
        return kind.air
    end
    return kind.reaching
end

local function has_water_plant(want)
    for type_index, count in pairs(econ.started) do
        if count > 0 and answers(plant_kind(type_index), want) then
            return true
        end
    end
    return false
end

-- The seat's armed mobile metal and the share of it in hovercraft and amphibious units, once a tick.
local hover_tick, hover_share = -1, 0

local function hover_share_of(me)
    local tick = me.tick or 0
    if tick ~= hover_tick then
        hover_tick = tick
        local total, hovers = 0, 0
        local list = me:units()
        for index = 1, #list do
            local unit = list[index]
            local type_index = unit.type_index or 0
            local info = facts.info[type_index]
            if info ~= nil and econ.is_finished(unit) and info.mobile and info.dps > 0 and not info.is_builder
                and not info.is_commander then
                total = total + info.cost_m
                local family = rows.option_family(type_index)
                if family == "hover" or family == "amphibious" then
                    hovers = hovers + info.cost_m
                end
            end
        end
        hover_share = total > 0 and hovers / total or 0
    end
    return hover_share
end

-- The seat's finished armed ground units that do not reach the enemy, counted once a tick.
local guard_tick, guard_count = -1, 0

local function guard_of(me)
    local tick = me.tick or 0
    if tick ~= guard_tick then
        guard_tick, guard_count = tick, 0
        local list = me:units()
        for index = 1, #list do
            local unit = list[index]
            local type_index = unit.type_index or 0
            if econ.is_finished(unit) and armed_ground(type_index) and rows.option_reaches(type_index) == 0 then
                guard_count = guard_count + 1
            end
        end
    end
    return guard_count
end

-- Whether the seat remembers an enemy unit that needs water under it or
-- hovers.
local function enemy_on_water()
    for _, entry in ipairs(sight.sorted()) do
        local info = facts.info[entry.type]
        if info ~= nil then
            local values = info.values
            if values.min_water_depth > 0 or values.canhover ~= 0 then
                return true
            end
        end
    end
    return false
end

-- The scores with the rule applied (a new list), or the same list.
-- An armed unit option that reaches the enemy: any family the route answer
-- says reaches (route.reaches), fliers included.
local function armed_reaching(option)
    local info = facts.info[option]
    if info == nil or not info.mobile or info.dps <= 0 or info.is_builder or info.is_commander then
        return false
    end
    return rows.option_reaches(option) == 1
end

function water.steer(decision, scores, me)
    local answer = rows.route_answer
    if not water.on or decision == nil or scores == nil or answer == nil or answer.known ~= 1 then
        return scores
    end
    local reach = answer.reach or {}
    local cut_off = (reach.land or 0) == 0 and (reach.steep or 0) == 0
    local air_only = cut_off and (reach.hover or 0) == 0 and (reach.amphibious or 0) == 0 and (answer.sea_shared or 0) == 0
    -- R43 round 10: under the cut, the home's guard of armed ground units that do not reach is enough.
    local guarded = cut_off and me ~= nil and guard_of(me) >= water.GUARD_UNITS
    if guarded then
        local out, moved = nil, false
        for at = 1, #scores do
            local option = decision.options[at]
            if scores[at] > -math.huge and armed_ground(option) and rows.option_reaches(option) == 0 then
                out = out or {table.unpack(scores)}
                out[at] = -math.huge
                moved = true
            end
        end
        if moved then
            water.counts.guard = water.counts.guard + 1
            scores = out
        end
    end
    local boost = cut_off or enemy_on_water()
    if not boost then
        return scores
    end
    -- The rule only moves a choice that has a way to reach the enemy: a
    -- plant that builds boats, hovercraft or amphibious units that reach,
    -- or an armed unit that reaches. A builder with no such option keeps
    -- its own draw: on a map where nothing it can build reaches the enemy
    -- (on the base game's Shore to Shore only amphibious units reach and
    -- the sea has no harbour within 48 cells), its land army is the home's
    -- defence.
    local ships = nil
    if water.SHIPS_FIRST and (answer.sea_shared or 0) == 1 then
        for at = 1, #scores do
            if plant_kind(decision.options[at]).ship then
                ships = "ship"
                break
            end
        end
        -- R43 round 10: with a ship plant started, no new hovercraft or amphibious plant; round 11: and no more
        -- hovercraft or amphibious armed units past HOVER_SHARE of the army.
        if has_water_plant("ship") then
            local out, moved = nil, false
            local capped = me ~= nil and hover_share_of(me) >= water.HOVER_SHARE
            for at = 1, #scores do
                local option = decision.options[at]
                local kind = plant_kind(option)
                if scores[at] > -math.huge and kind.hover and not kind.ship then
                    out = out or {table.unpack(scores)}
                    out[at] = out[at] - water.PENALTY
                    moved = true
                elseif capped and scores[at] > -math.huge and armed_ground(option) then
                    local family = rows.option_family(option)
                    if family == "hover" or family == "amphibious" then
                        out = out or {table.unpack(scores)}
                        out[at] = -math.huge
                        moved = true
                    end
                end
            end
            if moved then
                water.counts.hover = water.counts.hover + 1
                scores = out
            end
        end
    elseif air_only then
        ships = "air"
        water.counts.air_only = water.counts.air_only + 1
    end
    local offers_plant, offers_unit = false, false
    for at = 1, #scores do
        local option = decision.options[at]
        if answers(plant_kind(option), ships) then
            offers_plant = true
        elseif armed_reaching(option) then
            offers_unit = true
        end
    end
    local want_plant = offers_plant and not has_water_plant(ships)
    if not want_plant and not (cut_off and offers_unit) then
        return scores
    end
    local out = {}
    local moved = false
    for at = 1, #scores do
        local option = decision.options[at]
        local value = scores[at]
        local kind = plant_kind(option)
        if kind.plant then
            if want_plant and answers(kind, ships) then
                value = value + water.BONUS
                moved = true
            elseif want_plant and cut_off then
                -- Under the cut, until the seat has a plant that builds
                -- units that reach, the next plant is one.
                value = value - water.PENALTY
                moved = true
            end
        elseif cut_off and offers_unit and armed_ground(option) and rows.option_reaches(option) == 0 then
            value = value - water.PENALTY
            moved = true
        end
        out[at] = value
    end
    if moved then
        water.steered = water.steered + 1
        return out
    end
    return scores
end

return water
