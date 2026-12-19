-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- The commander's home (R32, README.md "The commander stays home"): the
-- `home` value of the option `tactics`, which keeps R11's commander rule and
-- adds three more, each from numbers the package carries
-- (`lua/commandertable.lua`, written by train/skills/commander/homes.py from
-- where the archive's strong players keep the commander):
--
--   build   the commander builds only inside the home's limit, an extractor
--           inside its own larger one (strong players leave home for metal).
--           Its search for a site is centred inside the typical radius, and a
--           site past the limit is refused (and drawn again from the turn's
--           scores), so the far sites go to the seat's other builders.
--   return  an idle commander past the limit walks back to the typical
--           radius.
--   retreat when an enemy that can hurt it comes closer than strong players
--           let one come (the table's alert gap) and the commander is past
--           the typical radius, it walks home: behind the seat's nearest
--           finished defence that is nearer the start, else to the typical
--           radius; not when the way home leads toward that enemy (then the
--           `commander` rule backs it out of reach). Its close-range weapon
--           still comes first: in danger it fires, as under `commander`.
--
-- None of it acts in the opening: before the table's `opening` (the first
-- minute at which strong players' commanders are ever within an enemy's
-- reach) and before the seat has a finished plant. The commander builds the
-- seat's economy and its first plant wherever the build search puts them.
--
-- A radius is a learned function of the game minute and of the map's gap
-- (the distance from the seat's start to the nearest enemy start): the log
-- of the radius is a piecewise-linear curve over the table's minutes plus
-- a function of the log of the gap: an exponent times log(gap / reference
-- gap) and a bend times its square, or a piecewise-linear curve of it.
-- Nothing here names a unit, a mod or a map. A package that plays `home` must
-- carry the table: without it `commander.setup` raises (required.lua), and the
-- brain never plays another rule in its place (decision 83).
--
-- A fault turns the rules off for the rest of the match (printed once,
-- `commander: turned off: ...`); tactics.lua's commander rule plays on.

local front = require("front")
local required = require("required")

local commander = {}

commander.counts = {sites = 0, origins = 0, returns = 0, retreats = 0, turns = 0, walks = 0, walk_errors = 0,
    safe_pulls = 0, safe_returns = 0, safe_sites = 0}
commander.disabled = false

-- Walking home stops BEHIND world units inside the defence it shelters behind.
commander.BEHIND = 96
-- The commander is looked at on the tactics layer's commander beat.
-- An enemy counts for the alert only within ALERT_LOOK world units.
commander.ALERT_LOOK = 2400

local state = nil
local model = nil

local function distance2(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

-- The value of a piecewise-linear curve at `x`: `at[i]` is its value at
-- `xs[i]`, held beyond the first and the last.
function commander.interp(xs, at, x)
    local n = #xs
    if n == 0 or #at < n then
        return nil
    end
    if x <= xs[1] then
        return at[1]
    end
    if x >= xs[n] then
        return at[n]
    end
    for i = 2, n do
        if x <= xs[i] then
            local span = xs[i] - xs[i - 1]
            local t = span > 0 and (x - xs[i - 1]) / span or 1
            return at[i - 1] + (at[i] - at[i - 1]) * t
        end
    end
    return at[n]
end

-- A radius in world units from one of the table's curves: `shape` holds
-- `curve` (the log radius at each of `minutes` at the reference gap) and,
-- for the gap, either `exponent` (the power of gap over the reference gap)
-- and `bend` (a power of the log of that ratio, squared), or `gap_offsets`
-- (added to the log radius, piecewise-linear in the log of the gap over
-- `gap_knots`, held flat beyond them).
function commander.radius_of(tbl, shape, minute, span)
    if tbl == nil or shape == nil then
        return nil
    end
    local log_radius = commander.interp(tbl.minutes, shape.curve, minute)
    if log_radius == nil then
        return nil
    end
    local gap = span ~= nil and span > 0 and span or tbl.reference_gap
    if shape.gap_offsets ~= nil and shape.gap_knots ~= nil then
        local logs = {}
        for i, knot in ipairs(shape.gap_knots) do
            logs[i] = math.log(knot)
        end
        local extra = commander.interp(logs, shape.gap_offsets, math.log(gap))
        if extra == nil then
            return nil
        end
        return math.exp(log_radius + extra)
    end
    local x = math.log(gap / tbl.reference_gap)
    return math.exp(log_radius + (shape.exponent or 0) * x + (shape.bend or 0) * x * x)
end

-- The alert gap at a minute, in world units: how close, beyond its reach, an
-- enemy that can hurt the commander may come before it walks home.
function commander.alert_gap(tbl, minute)
    if tbl == nil or tbl.alert == nil then
        return nil
    end
    return commander.interp(tbl.alert.minutes, tbl.alert.gap, minute)
end

-- The table the package carries; a package for play that lacks it raises (required.lua).
local function load_table()
    local ok, found = pcall(require, "commandertable")
    if not ok or type(found) ~= "table" then
        required.fail("table", "commandertable")
    end
    if type(found.minutes) ~= "table" then
        error("commander: lua/commandertable.lua is not the table homes.py writes (its minutes are missing); the package "
            .. "cannot play tactics home", 0)
    end
    return found
end

-- Test hook: a table of the form commandertable.lua has, or nil for none.
function commander.set_table(tbl)
    model = tbl
end

function commander.table()
    return model
end

-- Whether the rules can act: the table is there, the seat has its start and
-- the nearest enemy start, and no fault.
function commander.ready()
    return state ~= nil and model ~= nil and not commander.disabled and state.span ~= nil
end

function commander.fault(problem)
    if not commander.disabled then
        commander.disabled = true
        print("commander: turned off: " .. tostring(problem))
    end
end

-- On the first turn the seat owns a unit (tactics.setup, after front.setup).
function commander.setup()
    model = load_table()
    commander.disabled = false
    commander.counts = {sites = 0, origins = 0, returns = 0, retreats = 0, turns = 0, walks = 0, walk_errors = 0,
        safe_pulls = 0, safe_returns = 0, safe_sites = 0}
    local own = front.state()
    state = {own = nil, span = nil, plants = 0}
    if own ~= nil and own.own ~= nil and own.span ~= nil and own.span > 0 then
        state.own = {x = own.own.x, z = own.own.z}
        state.span = own.span
    end
end

-- A stand-in state for a test: the start and the span in world units.
function commander.setup_for_test(own, span)
    commander.disabled = false
    commander.counts = {sites = 0, origins = 0, returns = 0, retreats = 0, turns = 0, walks = 0, walk_errors = 0,
        safe_pulls = 0, safe_returns = 0, safe_sites = 0}
    state = {own = own, span = span, plants = 1}
end

function commander.state()
    return state
end

local function minute_of(tick)
    return tick / 1800
end

-- The seat's finished plants (immobile builders with a menu), counted by
-- tactics.lua's commander beat.
function commander.set_plants(count)
    if state ~= nil then
        state.plants = count
    end
end

-- Whether the opening is over at a tick: the table's minute has come and the
-- seat has a plant. The rules act from then on.
function commander.opened(tick)
    return model ~= nil and state ~= nil and (state.plants or 0) >= 1 and minute_of(tick) >= (model.opening or 0)
end

-- The limit of where the commander builds and stands, and the typical
-- radius, at a tick, in world units; nil when the table lacks one.
function commander.build_limit(tick, extractor)
    if not commander.opened(tick) then
        return nil
    end
    local shape = model.build_limit
    if extractor and model.extractor_limit ~= nil then
        shape = model.extractor_limit
    end
    return commander.radius_of(model, shape, minute_of(tick), state ~= nil and state.span or nil)
end

function commander.stand_limit(tick)
    if not commander.opened(tick) then
        return nil
    end
    return commander.radius_of(model, model ~= nil and model.stand_limit or nil, minute_of(tick), state ~= nil and state.span or nil)
end

function commander.typical(tick)
    if not commander.opened(tick) then
        return nil
    end
    return commander.radius_of(model, model ~= nil and model.stand_typical or nil, minute_of(tick), state ~= nil and state.span or nil)
end

-- The radius the build search is pulled inside: the typical radius, or with
-- the table's `pull` set to "limit", the build limit (a package's choice: the
-- AWS run plays both).
function commander.pull_radius(tick)
    if model ~= nil and model.pull == "limit" then
        return commander.build_limit(tick, false)
    end
    return commander.typical(tick)
end

-- Where a commander's build search is centred, in 16.16 counts: its own
-- place, pulled inside the pull radius of the start. An extractor's is not
-- pulled: its metal lies where it lies, and its own limit refuses a site.
function commander.origin(builder_at, tick, extractor)
    if not commander.ready() or extractor then
        return builder_at
    end
    local ok, found = pcall(function()
        local radius = commander.pull_radius(tick)
        if radius == nil then
            return builder_at
        end
        local x = builder_at.x / 65536
        local z = builder_at.z / 65536
        local d = math.sqrt(distance2(x, z, state.own.x, state.own.z))
        if d <= radius then
            return builder_at
        end
        commander.counts.origins = commander.counts.origins + 1
        local scale = radius / d
        return {
            x = math.floor((state.own.x + (x - state.own.x) * scale) * 65536),
            y = builder_at.y,
            z = math.floor((state.own.z + (z - state.own.z) * scale) * 65536),
        }
    end)
    if not ok then
        commander.fault(found)
        return builder_at
    end
    return found
end

-- Whether the seat remembers a finished enemy army, air or ship unit.
local function army_seen(tick)
    local ok, placement = pcall(require, "placement")
    if not ok or type(placement) ~= "table" then
        return false
    end
    local got, metal = pcall(placement.seen_metal, tick)
    return got and (metal or 0) > 0
end

-- R43 round 18 (decision 92, the maintainer: "When the game is materially underway, we should at some point
-- switch our commander to staying in safe-positions (i.e. not forward in our base), or at least where they are
-- forward, we pull back in response to radar/enemy contacts"). Round 16's lost games lost the commander at a
-- median minute 42, half way to the enemy, and round 17's laptop check showed the build limits barely bind by
-- then (the commander picks few sites once the enemy army is seen). The game is underway from SAFE_MINUTE once
-- a finished enemy fighter is remembered, and from SAFE_LATE in any case. Then a commander forward of its start
-- (more than SAFE_SLACK of the typical radius toward the nearest enemy start):
--   - with a radar contact, or an armed enemy in sight, within the alert gap plus CONTACT_REACH of it (an
--     enemy in sight: plus its own reach), walks to the safe point at once, whatever it was doing;
--   - idle, walks to the safe point;
-- and the commander builds at no site forward of that line. The safe point lies SAFE_BACK of the typical
-- radius behind the start, away from the nearest enemy start.
-- Measurement switch: false plays as round 17 did.
commander.SAFE_ON = true
commander.SAFE_MINUTE = 12
commander.SAFE_LATE = 20
commander.SAFE_SLACK = 0.25
commander.SAFE_BACK = 0.5
commander.CONTACT_REACH = 400

function commander.underway(tick)
    if not commander.SAFE_ON or not commander.ready() then
        return false
    end
    local minute = minute_of(tick)
    return minute >= commander.SAFE_LATE or (minute >= commander.SAFE_MINUTE and army_seen(tick))
end

-- The unit vector from the start toward the nearest enemy start, or nil.
local function enemy_direction()
    local ok, sight = pcall(require, "sight")
    if not ok or type(sight) ~= "table" or state == nil or state.own == nil then
        return nil
    end
    local _, others = sight.starts()
    local best, best_d = nil, nil
    for _, start in ipairs(others or {}) do
        local d = distance2(start.x, start.z, state.own.x, state.own.z)
        if d > 1 and (best_d == nil or d < best_d) then
            best, best_d = start, d
        end
    end
    if best == nil then
        return nil
    end
    local d = math.sqrt(best_d)
    return (best.x - state.own.x) / d, (best.z - state.own.z) / d
end

-- How far (x, z) lies forward of the start toward the enemy, in world units past SAFE_SLACK of the typical
-- radius (above 0: forward), or nil.
function commander.forward_of(x, z, tick)
    local dx, dz = enemy_direction()
    local typical = commander.typical(tick)
    if dx == nil or typical == nil then
        return nil
    end
    return (x - state.own.x) * dx + (z - state.own.z) * dz - commander.SAFE_SLACK * typical
end

-- The safe point: behind the start, away from the nearest enemy start.
function commander.safe_point(tick)
    local dx, dz = enemy_direction()
    local typical = commander.typical(tick)
    if dx == nil or typical == nil then
        return state.own.x, state.own.z
    end
    return state.own.x - dx * commander.SAFE_BACK * typical, state.own.z - dz * commander.SAFE_BACK * typical
end

-- Whether a radar contact ({x, z}) or an armed enemy in sight ({x, z, reach}) comes within the alert gap plus
-- CONTACT_REACH (plus its own reach) of (x, z).
local function contact_near(x, z, contacts, threats, alert)
    local reach = (alert or 0) + commander.CONTACT_REACH
    for _, contact in ipairs(contacts or {}) do
        if distance2(x, z, contact.x, contact.z) <= reach * reach then
            return true
        end
    end
    for _, threat in ipairs(threats or {}) do
        local r = reach + (threat.reach or 0)
        if distance2(x, z, threat.x, threat.z) <= r * r then
            return true
        end
    end
    return false
end

-- Whether a commander may build at a site (16.16 counts): inside the build
-- limit of the start, an extractor's limit for an extractor.
function commander.site_ok(site, tick, extractor)
    if not commander.ready() or site == nil then
        return true
    end
    local ok, kept = pcall(function()
        local limit = commander.build_limit(tick, extractor)
        if limit == nil then
            return true
        end
        if distance2(site.x / 65536, site.z / 65536, state.own.x, state.own.z) > limit * limit then
            commander.counts.sites = commander.counts.sites + 1
            return false
        end
        -- R43 round 18: once underway, no site forward of the start.
        if commander.underway(tick) then
            local forward = commander.forward_of(site.x / 65536, site.z / 65536, tick)
            if forward ~= nil and forward > 0 then
                commander.counts.safe_sites = commander.counts.safe_sites + 1
                return false
            end
        end
        return true
    end)
    if not ok then
        commander.fault(kept)
        return true
    end
    return kept
end

-- R43 round 9 (the maintainer: "we're reasoning about absolute radius not travel distance - I saw some cases
-- where it walked a loooong way around the map to build a mex and get killed"). A site inside the build limit
-- as the crow flies can lie past a ridge or a river: round 8's commanders died up to 1.56 of the way out,
-- having walked two to three times as far as they got. The commander's walk to a site is the engine's route
-- for its own movement class (map:route); the site is refused when the walk leaves the build limit (by more
-- than WALK_SLACK of it at any point) or is longer than WALK_MOST times the limit. Answers are kept for
-- WALK_KEEP ticks by the commander and the site's WALK_CELL square.
-- Measurement switch (the round 9 split in one mod): false lets every site through, as round 8 did.
-- R43 round 10: off. On the laptop the flee that leans home kept the commander home and the walk check did
-- not (round 9 split in one mod: 62% with both off against 55%).
commander.WALK_ON = false
commander.WALK_SLACK = 0.1
commander.WALK_MOST = 2
commander.WALK_KEEP = 900
commander.WALK_CELL = 64
local walks = {}

local function walk_ok(unit, site, limit)
    local map = game ~= nil and game.map or nil
    local record = units ~= nil and units[unit.type_index or 0] or nil
    if map == nil or record == nil or type(map.route) ~= "function" then
        return true
    end
    local sx, sz = math.floor(site.x / 65536), math.floor(site.z / 65536)
    local ok, route = pcall(map.route, map, unit, {x = sx, z = sz}, record, {points = true})
    if not ok then
        commander.counts.walk_errors = commander.counts.walk_errors + 1
        commander.last_walk_error = tostring(route)
        return true
    end
    if route == nil then
        return false
    end
    if (route.length or 0) > commander.WALK_MOST * limit then
        return false
    end
    local reach = limit * (1 + commander.WALK_SLACK)
    for _, point in ipairs(route.points or {}) do
        local px = point.x ~= nil and point.x or point[1]
        local pz = point.z ~= nil and point.z or point[2]
        if type(px) ~= "number" and px ~= nil then
            px = px:tonumber()
        end
        if type(pz) ~= "number" and pz ~= nil then
            pz = pz:tonumber()
        end
        if px ~= nil and pz ~= nil and distance2(px, pz, state.own.x, state.own.z) > reach * reach then
            return false
        end
    end
    return true
end

-- Whether the commander's walk to `site` (16.16 counts) stays home, `extractor` for an extractor's limit.
function commander.walk_ok(unit, site, tick, extractor)
    if not commander.WALK_ON or not commander.ready() or site == nil or unit == nil then
        return true
    end
    local limit = commander.build_limit(tick, extractor)
    if limit == nil then
        return true
    end
    local key = string.format("%d:%d:%d", unit.id or 0, site.x // (commander.WALK_CELL * 65536),
        site.z // (commander.WALK_CELL * 65536))
    local kept = walks[key]
    if kept ~= nil and tick - kept.tick < commander.WALK_KEEP then
        return kept.ok
    end
    local ok, answer = pcall(walk_ok, unit, site, limit)
    if not ok then
        commander.fault(answer)
        answer = true
    end
    walks[key] = {ok = answer, tick = tick}
    if not answer then
        commander.counts.walks = commander.counts.walks + 1
    end
    return answer
end

-- The nearest of `defences` ({x, z}) to a point that stands inside `radius`
-- of the start, and the point BEHIND world units behind it toward the start;
-- nil when there is none.
function commander.shelter(defences, px, pz, sx, sz, radius)
    local best, best_d = nil, nil
    for _, defence in ipairs(defences or {}) do
        if distance2(defence.x, defence.z, sx, sz) <= radius * radius then
            local d = distance2(defence.x, defence.z, px, pz)
            if best_d == nil or d < best_d then
                best, best_d = defence, d
            end
        end
    end
    if best == nil then
        return nil
    end
    local d = math.sqrt(distance2(best.x, best.z, sx, sz))
    if d < 1 then
        return best.x, best.z
    end
    local back = math.min(commander.BEHIND, d)
    return best.x + (sx - best.x) / d * back, best.z + (sz - best.z) / d * back
end

-- Where the commander walks home to from (x, z): behind the nearest defence
-- inside the typical radius of the start, else the point at the typical
-- radius on the way to the start.
function commander.home_point(x, z, sx, sz, typical, defences)
    local hx, hz = commander.shelter(defences, x, z, sx, sz, typical)
    if hx ~= nil then
        return hx, hz, "defence"
    end
    local d = math.sqrt(distance2(x, z, sx, sz))
    if d <= typical or d < 1 then
        return x, z, "here"
    end
    return sx + (x - sx) * typical / d, sz + (z - sz) * typical / d, "start"
end

-- What the home rules do on numbers alone. `cmd` is {x, z}; `idle` whether
-- it has no order; `threats` the enemies in sight that can hurt it, each {x,
-- z, reach}; `defences` the seat's finished armed static defences {x, z};
-- `limits` {stand, typical, alert} in world units (alert nil for none). It
-- returns "retreat" or "return" with the place to walk to, or nil.
function commander.decide(cmd, idle, threats, defences, own, limits)
    if limits == nil or limits.stand == nil or limits.typical == nil then
        return nil
    end
    local d = math.sqrt(distance2(cmd.x, cmd.z, own.x, own.z))
    if d > limits.typical and limits.alert ~= nil then
        -- The enemy that has come nearest its own reach of the commander.
        local nearest, nearest_gap = nil, nil
        for _, threat in ipairs(threats or {}) do
            local gap = math.sqrt(distance2(cmd.x, cmd.z, threat.x, threat.z)) - (threat.reach or 0)
            if gap < limits.alert and (nearest_gap == nil or gap < nearest_gap) then
                nearest, nearest_gap = threat, gap
            end
        end
        if nearest ~= nil then
            local tx, tz = commander.home_point(cmd.x, cmd.z, own.x, own.z, limits.typical, defences)
            -- Walking home must not walk into the enemy: with it between the
            -- commander and home, the tactics layer's own rules answer.
            if distance2(tx, tz, nearest.x, nearest.z) >= distance2(cmd.x, cmd.z, nearest.x, nearest.z) then
                return "retreat", tx, tz
            end
            return nil
        end
    end
    if idle and d > limits.stand then
        local tx, tz = commander.home_point(cmd.x, cmd.z, own.x, own.z, limits.typical, defences)
        return "return", tx, tz
    end
    return nil
end

-- The commander's turn (tactics.lua, every beat): `view` is {x, z, idle,
-- threats, defences}. Returns the action and the place, or nil.
function commander.turn(view, tick)
    if not commander.ready() then
        return nil
    end
    local ok, action, tx, tz = pcall(function()
        local minute = minute_of(tick)
        local limits = {
            stand = commander.stand_limit(tick),
            typical = commander.typical(tick),
            alert = commander.alert_gap(model, minute),
        }
        commander.counts.turns = commander.counts.turns + 1
        -- R43 round 18: once underway, a forward commander pulls back on a contact, or when idle.
        if commander.underway(tick) then
            local forward = commander.forward_of(view.x, view.z, tick)
            if forward ~= nil and forward > 0 then
                local sx, sz = commander.safe_point(tick)
                if contact_near(view.x, view.z, view.contacts, view.threats, limits.alert) then
                    return "safe", sx, sz
                end
                if view.idle then
                    return "safe_return", sx, sz
                end
            end
        end
        return commander.decide(view, view.idle, view.threats, view.defences, state.own, limits)
    end)
    if not ok then
        commander.fault(action)
        return nil
    end
    if action == "retreat" then
        commander.counts.retreats = commander.counts.retreats + 1
    elseif action == "return" then
        commander.counts.returns = commander.counts.returns + 1
    elseif action == "safe" then
        commander.counts.safe_pulls = commander.counts.safe_pulls + 1
    elseif action == "safe_return" then
        commander.counts.safe_returns = commander.counts.safe_returns + 1
    end
    return action, tx, tz
end

-- One status-line part.
function commander.status()
    local c = commander.counts
    local at = "off"
    if commander.ready() then
        at = "on"
    elseif model == nil then
        at = "no table"
    end
    return string.format("home %s sites %d origins %d returns %d retreats %d walks %d/%d safe pulls %d returns %d sites %d%s",
        at, c.sites, c.origins, c.returns, c.retreats, c.walks, c.walk_errors, c.safe_pulls or 0, c.safe_returns or 0,
        c.safe_sites or 0, commander.last_walk_error and (" (" .. commander.last_walk_error .. ")") or "")
end

return commander
