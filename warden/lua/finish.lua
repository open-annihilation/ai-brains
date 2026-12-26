-- SPDX-FileCopyrightText: The Open Annihilation Authors; see COPYRIGHT
-- SPDX-License-Identifier: GPL-3.0-only

-- Finish it (R13; README.md, "Finish it"): end the games the seat is
-- winning by taking the enemy commander, the game's win condition, rather
-- than drift into a draw at two hours. The rules are one package option,
-- `finish`, a choice whose values each keep the rules of the one before
-- and add one, as `tactics` and `defence` do; it took the brain standard's
-- slot of R03's `launch_ratio`, which is a constant now (front.lua):
--
--   none       no rule (the default)
--   ahead      when the seat is ahead (it won an engagement by R10's
--              meter, the value network's chance is high, or its army
--              leads the enemy's by a wide margin) and the enemy's army is
--              down (the groups that can reach the commander outweigh what
--              the seat remembers of the enemy's force, its defences near
--              the commander included), each strike group with no enemy in
--              sight goes for the enemy commander at any size above
--              Classic's floor: it attacks the commander when it is in
--              sight and otherwise patrols to where it was last seen, or to
--              the nearest enemy start, which is where the original AI
--              keeps it (an enemy in sight is fought by Classic's rule).
--              Only the units whose movement class reaches go
--   air        and the aircraft that can hit the ground go too, when the
--              strike groups go, or when the seat is ahead and the
--              aircraft outweigh the enemy's anti-air near the commander
--   all-in-80, all-in-60, all-in-40
--              and from that game minute every strike group goes for the
--              commander whether or not the seat is ahead, and the value
--              network's retreat no longer calls it home
--
-- Everything here reads what the seat has seen (sight.lua), the map's
-- starts and terrain (map:route through front.lua), its own units and a
-- type's own numbers. No rule reads a unit the seat has not seen, and none
-- names a unit, a mod or a map.
--
-- A fault in a rule turns the module off for the rest of the match
-- (printed once) and the rest plays on.

local enemy = require("enemy")
local stagger = require("stagger")
local facts = require("facts")
local sight = require("sight")
local squads = require("squads")

local finish = {}

finish.VALUES = {"none", "ahead", "air", "all-in-80", "all-in-60", "all-in-40"}
local RANK = {}
for at, name in ipairs(finish.VALUES) do
    RANK[name] = at - 1
end
finish.RANK = RANK
-- The game minute each cap value goes all in from.
finish.CAP_MINUTE = {["all-in-80"] = 80, ["all-in-60"] = 60, ["all-in-40"] = 40}
finish.DEFAULT = "none"

-- A game minute in ticks.
local MINUTE = 1800

-- An engagement is the deaths close in time (R10's meter: 30 seconds); the
-- seat won it when it killed at least WON_UNITS of the enemy's fighting
-- units and WON_RATIO times the metal it lost. A win counts as being ahead
-- for WON_WINDOW ticks.
finish.CLUSTER_GAP = 900
finish.WON_UNITS = 5
finish.WON_RATIO = 1.5
finish.WON_WINDOW = 5400
-- The value network's chance of winning at which the seat is ahead, once
-- it has seen an enemy.
finish.CHANCE_AHEAD = 0.6
-- A group goes when the metal of its units that reach the target is at
-- least GO_RATIO times the enemy's force (the largest of what is remembered
-- near the target, the enemy's whole remembered army and the most of that
-- the seat saw in the last PEAK_WINDOW ticks, so an army it has just
-- beaten still counts), and keeps going while it is at least STAY_RATIO
-- times it. A force the seat has not seen is no force: it does not go.
-- A lead of LEAD_RATIO times the force makes the seat ahead on its own. A
-- group of fewer than MIN_UNITS fighting units does not go on the ahead
-- rule.
finish.GO_RATIO = 2
finish.STAY_RATIO = 1
finish.LEAD_RATIO = 3
finish.MIN_UNITS = 6
-- R43 round 30 (decision 102): an unseen army is weakness, not strength. From PROBE_FROM ticks, a group of
-- MIN_UNITS or more fighting units goes on the ahead rule when the seat remembers no enemy force at all, seen
-- enemy or not: it goes for the commander where it was seen, else to the nearest enemy start, and once there
-- what it sees is the force the rule weighs. Players reported that against a human who builds quietly the seat
-- built for an hour and never came; in skirmishes against an idle human its strike groups never went (no force
-- seen is no force), while the built-in player's commander walked over and won by minute ten. 0 turns it off
-- (round 29's play).
finish.PROBE_FROM = 9000
finish.PEAK_WINDOW = 9000
finish.PEAK_EVERY = 150
finish.PEAK_PHASE = 77
-- The enemy commander seen in the last COMMANDER_FRESH ticks is where to
-- go; it can be ordered attacked while it was seen in the last SEEN_NOW.
finish.COMMANDER_FRESH = 5400
finish.SEEN_NOW = 90
-- A group standing within VISIT world units of an enemy start with no
-- enemy remembered near it gives that start up for GIVE_UP ticks.
finish.VISIT = 384
finish.GIVE_UP = 9000
finish.NEAR = 640
-- The aircraft are looked at every AIR_EVERY ticks. They go ahead when
-- their metal is AIR_RATIO times the enemy's anti-air remembered within
-- AA_NEAR world units of the target, and a ground group going within the
-- last GOING_TICKS counts as the seat being ahead.
finish.AIR_EVERY = 150
finish.AIR_PHASE = 41
finish.AIR_RATIO = 1.5
finish.AA_NEAR = 800
finish.GOING_TICKS = 900
-- A rally squad follows its strike group's last verdict while it is at
-- most RALLY_FRESH ticks old.
finish.RALLY_FRESH = 600
local AIR_SQUAD = 8

-- Development: print each win, each target and each aircraft order (off in
-- the package).
finish.TRACE = false

local FIGHTING = {army = true, air = true, ship = true}

finish.value = finish.DEFAULT
finish.rank = 0
finish.cap = nil
finish.active = false
finish.disabled = false

local function fresh_counts()
    return {fights = 0, won = 0, goes = 0, alls = 0, rallied = 0, air_turns = 0, air_orders = 0, probes = 0}
end
finish.counts = fresh_counts()

local state = nil

local function distance2(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

local function front_module()
    return require("front")
end

local function plan_module()
    return require("plan")
end

-- Reads the options (plan.setup). `network` is whether the level draws
-- from the network: at any other level no rule runs.
function finish.setup(options, network)
    local value = type(options) == "table" and options.finish or nil
    if type(value) ~= "string" or RANK[value] == nil then
        value = finish.DEFAULT
    end
    finish.value = value
    finish.rank = RANK[value]
    finish.cap = finish.CAP_MINUTE[value]
    finish.active = network == true
    finish.disabled = false
    finish.counts = fresh_counts()
    state = nil
    plan_module().striking = nil
end

-- Whether any rule runs: a network level, a value past `none`, the seat's
-- groups known (finish.begin) and no fault.
function finish.on()
    return finish.active and finish.rank > 0 and state ~= nil and not finish.disabled
end

function finish.fault(problem)
    if not finish.disabled then
        finish.disabled = true
        if state ~= nil then
            state.air_active = false
        end
        print("finish: turned off: " .. tostring(problem))
    end
end

-- On the first turn the seat owns a unit (plan.first), after front.setup.
function finish.begin()
    if not finish.active or finish.rank <= 0 then
        state = nil
        return
    end
    state = {
        -- The seat's finished fighting units' metal by id, for the metal it
        -- loses in a fight (a dead unit's type is not read).
        own_metal = {},
        cluster = nil,
        won_tick = nil,
        -- An enemy start a group found empty, by index: the tick it is
        -- looked at again.
        given = {},
        going_tick = nil,
        -- The enemy's whole remembered fighting metal, sampled every
        -- PEAK_EVERY ticks: {tick, metal} pairs, flat.
        samples = {},
        -- The last verdict of each strike group (by squad), for its rally
        -- squad from the cap's minute: {tick, place, who}.
        targets = {},
        air_active = false,
        air_ordered = {},
        air_key = nil,
        hits_ground = {},
    }
    if finish.rank >= RANK.air then
        plan_module().striking = finish.claims
    end
end

function finish.state()
    return state
end

-- Whether the game's minute allows the cap: the tick from which every
-- strike group goes whether or not the seat is ahead, or nil.
function finish.cap_tick()
    if finish.cap == nil then
        return nil
    end
    return finish.cap * MINUTE
end

-- "allin" from the cap's minute, "ahead" before it (and at every value
-- below the cap), nil when the module is off.
function finish.mode(tick)
    if not finish.on() then
        return nil
    end
    local cap = finish.cap_tick()
    if cap ~= nil and tick >= cap then
        return "allin"
    end
    return "ahead"
end

function finish.allin(tick)
    return finish.mode(tick) == "allin"
end

-- Engagements -----------------------------------------------------------------

local function close_cluster(cluster)
    finish.counts.fights = finish.counts.fights + 1
    if cluster.units >= finish.WON_UNITS and cluster.killed >= finish.WON_RATIO * cluster.lost then
        state.won_tick = cluster.last
        finish.counts.won = finish.counts.won + 1
        if finish.TRACE then
            print(string.format("finish: engagement won at tick %d: killed %d units %.0f metal, lost %.0f", cluster.last,
                cluster.units, cluster.killed, cluster.lost))
        end
    end
    state.cluster = nil
end

local function note_death(tick, enemy_side, metal)
    local cluster = state.cluster
    if cluster ~= nil and tick - cluster.last > finish.CLUSTER_GAP then
        close_cluster(cluster)
        cluster = nil
    end
    if cluster == nil then
        cluster = {first = tick, last = tick, killed = 0, lost = 0, units = 0}
        state.cluster = cluster
    end
    cluster.last = tick
    if enemy_side then
        cluster.killed = cluster.killed + metal
        cluster.units = cluster.units + 1
    else
        cluster.lost = cluster.lost + metal
    end
end

local function fighting_metal(type_index)
    local info = type_index ~= nil and facts.info[type_index] or nil
    if info == nil or not FIGHTING[enemy.role_of(type_index)] then
        return nil
    end
    return math.max(1, info.cost_m)
end

-- One of the seat's units finished (brain.lua): its metal is kept when it
-- fights.
function finish.finished(unit)
    if not finish.on() then
        return
    end
    local metal = fighting_metal(unit.type_index)
    if metal ~= nil then
        state.own_metal[unit.id] = metal
    end
end

-- A unit died (brain.lua, before sight forgets it): an enemy fighting unit
-- the seat had seen finished, or one of its own.
function finish.destroyed(unit, tick)
    if not finish.on() then
        return
    end
    local id = unit.id
    local entry = sight.memory[id]
    if entry ~= nil then
        if (entry.build or 0) >= 0.999 then
            local metal = fighting_metal(entry.type)
            if metal ~= nil then
                note_death(tick, true, metal)
            end
        end
        return
    end
    local metal = state.own_metal[id]
    if metal ~= nil then
        state.own_metal[id] = nil
        note_death(tick, false, metal)
    end
end

-- Whether the seat is ahead: an engagement won in the last WON_WINDOW
-- ticks ("won"), or the value network's chance at CHANCE_AHEAD once an enemy
-- has been seen ("chance"); nil otherwise.
function finish.ahead(tick)
    if state == nil then
        return nil
    end
    if state.won_tick ~= nil and tick - state.won_tick <= finish.WON_WINDOW then
        return "won"
    end
    local plan = plan_module()
    if plan.chance ~= nil and plan.enemy_seen ~= nil and plan.chance >= finish.CHANCE_AHEAD then
        return "chance"
    end
    return nil
end

-- Where to go --------------------------------------------------------------------

-- The enemy commander the seat remembers, nearest to (x, z), seen in the
-- last COMMANDER_FRESH ticks; its entry, or nil.
local function commander_of(x, z, tick)
    local best, best_d, best_id = nil, nil, nil
    for id, entry in pairs(sight.memory) do
        local info = facts.info[entry.type]
        if info ~= nil and info.is_commander and tick - entry.tick <= finish.COMMANDER_FRESH then
            local d = distance2(entry.world_x, entry.world_z, x, z)
            if best == nil or d < best_d or (d == best_d and id < best_id) then
                best, best_d, best_id = entry, d, id
            end
        end
    end
    return best
end

-- Whether anything is remembered within `radius` of (x, z).
local function anything_near(x, z, radius)
    local reach = radius * radius
    for _, entry in pairs(sight.memory) do
        if distance2(entry.world_x, entry.world_z, x, z) <= reach then
            return true
        end
    end
    return false
end

-- A group that stands at an enemy start and remembers nothing near it has
-- found it empty: the start is left alone for GIVE_UP ticks, so the group's
-- rule goes on to the next start or place.
local function visit(group, starts, tick)
    local reach = finish.VISIT * finish.VISIT
    for index, spot in ipairs(starts) do
        local until_tick = state.given[index]
        if (until_tick == nil or tick >= until_tick) and distance2(spot.x, spot.z, group.x, group.z) <= reach
            and not anything_near(spot.x, spot.z, finish.NEAR) then
            state.given[index] = tick + finish.GIVE_UP
        end
    end
end

-- The target of a group at (x, z): the enemy commander the seat remembers,
-- else the nearest enemy start not given up, among those `reaches` says some
-- of the group's units reach. `reaches(x, z)` is the metal that reaches, its
-- class set and the place they get to. Returns {x, z, ax, az, metal, set,
-- handle, kind, index} (handle only when the commander was seen a moment
-- ago) or nil.
function finish.target(x, z, starts, tick, reaches)
    local commander = commander_of(x, z, tick)
    if commander ~= nil then
        local metal, set, ax, az = reaches(commander.world_x, commander.world_z)
        if metal > 0 then
            local handle = nil
            if commander.handle ~= nil and tick - commander.tick <= finish.SEEN_NOW then
                handle = commander.handle
            end
            return {x = commander.world_x, z = commander.world_z, ax = ax, az = az, metal = metal, set = set,
                handle = handle, kind = "commander"}
        end
    end
    local order = {}
    for index, spot in ipairs(starts) do
        local until_tick = state.given[index]
        if until_tick == nil or tick >= until_tick then
            order[#order + 1] = {index = index, d = distance2(spot.x, spot.z, x, z)}
        end
    end
    table.sort(order, function(a, b)
        if a.d ~= b.d then
            return a.d < b.d
        end
        return a.index < b.index
    end)
    for _, candidate in ipairs(order) do
        local spot = starts[candidate.index]
        local metal, set, ax, az = reaches(spot.x, spot.z)
        if metal > 0 then
            return {x = spot.x, z = spot.z, ax = ax, az = az, metal = metal, set = set, kind = "start",
                index = candidate.index}
        end
    end
    return nil
end

-- The most of the enemy's whole remembered fighting metal in the last
-- PEAK_WINDOW ticks.
local function recent_peak(tick)
    local peak = 0
    local samples = state.samples
    for at = 1, #samples, 2 do
        if tick - samples[at] <= finish.PEAK_WINDOW and samples[at + 1] > peak then
            peak = samples[at + 1]
        end
    end
    return peak
end
finish.recent_peak = recent_peak

local function sample_force(tick)
    local samples = state.samples
    local kept = {}
    for at = 1, #samples, 2 do
        if tick - samples[at] <= finish.PEAK_WINDOW then
            kept[#kept + 1] = samples[at]
            kept[#kept + 1] = samples[at + 1]
        end
    end
    kept[#kept + 1] = tick
    kept[#kept + 1] = front_module().enemy_total(0)
    state.samples = kept
end

-- The strike groups ----------------------------------------------------------------

-- Whether a strike group goes for the commander, and where: nil leaves the
-- group to the rules below (front.lua's), or {true, target, "finish", who}
-- for front.decide. `enough` is Classic's floor, `launched` whether the
-- group is out, `group` front.group_of's, `squad` its squad. `tools` are front.lua's: `reaches(
-- x, z)`, `near(x, z)` (the enemy's metal remembered there), `total()` (its
-- whole remembered army), `classes` (how many classes the group has) and
-- `in_sight` (whether Classic's rule has an enemy in sight to attack).
function finish.decide(group, squad, enough, launched, tick, starts, tools)
    local mode = finish.mode(tick)
    if mode == nil or not enough then
        return nil
    end
    visit(group, starts, tick)
    local target = finish.target(group.x, group.z, starts, tick, tools.reaches)
    if target == nil then
        return nil
    end
    -- An enemy in sight is fought by Classic's rule (the nearest first),
    -- unless it is the commander: finishing steers a group that has nothing
    -- in sight, and takes the commander when it is there.
    if tools.in_sight and target.handle == nil then
        return nil
    end
    local own = target.metal
    local force = 0
    if mode == "ahead" then
        if group.fighting < finish.MIN_UNITS then
            return nil
        end
        force = math.max(tools.near(target.x, target.z), tools.total(), recent_peak(tick))
        local probing = finish.PROBE_FROM > 0 and tick >= finish.PROBE_FROM and force <= 0
        if plan_module().enemy_seen == nil and not probing then
            return nil
        end
        if probing then
            finish.counts.probes = finish.counts.probes + 1
        else
            local ratio = launched and finish.STAY_RATIO or finish.GO_RATIO
            if force <= 0 or own < ratio * force then
                return nil
            end
            if finish.ahead(tick) == nil and own < finish.LEAD_RATIO * force then
                return nil
            end
        end
        finish.counts.goes = finish.counts.goes + 1
    else
        finish.counts.alls = finish.counts.alls + 1
    end
    if finish.TRACE then
        print(string.format("finish: tick %d %s: squad %d, %d units (%.0f metal, %.0f reaching, force %.0f) go for the %s at %.0f,%.0f from %.0f,%.0f%s",
            tick, mode, squad, group.fighting, group.metal, own, force, target.kind, target.x, target.z, group.x, group.z,
            target.handle ~= nil and " (in sight)" or ""))
    end
    state.going_tick = tick
    -- Every class reaches: the whole squad goes, as Classic's group does.
    local who = true
    if type(target.set) == "table" then
        local reaching = 0
        for _ in pairs(target.set) do
            reaching = reaching + 1
        end
        if reaching < tools.classes then
            who = target.set
        end
    end
    state.targets[squad] = {tick = tick, place = {x = target.ax, z = target.az}, who = who}
    if target.handle ~= nil then
        return {true, target.handle, "finish", who}
    end
    return {true, {x = target.ax, z = target.az}, "finish", who}
end

-- A rally squad (rally.lua) from the cap's minute: it goes where its strike
-- group last went, at once, rather than to the group's centre, so the whole
-- army is in the assault. True when it gave the squad its orders.
function finish.rally(me, squad, source, tick)
    if not finish.allin(tick) then
        return false
    end
    local last = state.targets[source]
    if last == nil or tick - last.tick > finish.RALLY_FRESH then
        return false
    end
    front_module().order(me, squad, last.place, "finish", last.who)
    finish.counts.rallied = finish.counts.rallied + 1
    return true
end

-- The aircraft ----------------------------------------------------------------------

local function truthy(value)
    if value == true then
        return true
    end
    return type(value) == "number" and value ~= 0
end

-- Whether a type's weapons can hit a unit on the ground: one with a range
-- and damage that is not an anti-air weapon.
function finish.hits_ground(type_index)
    local known = state ~= nil and state.hits_ground[type_index] or nil
    if known ~= nil then
        return known
    end
    local found = false
    local record = units ~= nil and units[type_index] or nil
    if record ~= nil then
        for _, slot in ipairs({"weapon1", "weapon2", "weapon3"}) do
            local ok, hit = pcall(function()
                local name = record[slot]
                if type(name) ~= "string" or name == "" then
                    return false
                end
                local weapon = weapons[name]
                if weapon == nil or weapon:index() == 0 then
                    return false
                end
                if truthy(weapon.toairweapon) or truthy(weapon.commandfire) or truthy(weapon.paralyzer) then
                    return false
                end
                local range = facts.number_of(weapon.range or 0)
                return range > 0 and range < 32767
            end)
            if ok and hit then
                found = true
                break
            end
        end
    end
    if state ~= nil then
        state.hits_ground[type_index] = found
    end
    return found
end

-- The seat's finished aircraft that can hit the ground, the heaviest type
-- among them, and their metal.
local function strikers_of(me)
    local list, by_type = {}, {}
    local metal = 0
    local heaviest, most = nil, 0
    for index = 1, squads.count(me, AIR_SQUAD) do
        local unit = me:squad_member(AIR_SQUAD, index)
        local type_index = unit ~= nil and unit.type_index or nil
        local info = type_index ~= nil and facts.info[type_index] or nil
        if info ~= nil and (info.values.canfly or 0) ~= 0 and info.dps > 0 and unit.finished == true
            and finish.hits_ground(type_index) then
            list[#list + 1] = unit
            local cost = math.max(1, info.cost_m)
            metal = metal + cost
            by_type[type_index] = (by_type[type_index] or 0) + cost
            if by_type[type_index] > most or (by_type[type_index] == most and type_index < heaviest) then
                heaviest, most = type_index, by_type[type_index]
            end
        end
    end
    return list, heaviest, metal
end

-- The enemy's anti-air remembered near (x, z): the metal of every finished
-- remembered defence or fighting unit that can hit a unit of `type_index`.
local function anti_air_near(x, z, type_index, tick)
    local tactics = require("tactics")
    local reach = finish.AA_NEAR * finish.AA_NEAR
    local metal = 0
    for _, entry in pairs(sight.memory) do
        if (entry.build or 0) >= 0.999 and distance2(entry.world_x, entry.world_z, x, z) <= reach then
            local info = facts.info[entry.type]
            if info ~= nil then
                local role = enemy.role_of(entry.type)
                if (role == "defence" or FIGHTING[role]) and tactics.fire(entry.type, type_index) > 0 then
                    metal = metal + math.max(1, info.cost_m)
                end
            end
        end
    end
    return metal
end

-- Whether the unit is one the aircraft turn holds: Classic's air task
-- leaves it alone (plan.claimed).
function finish.claims(unit)
    return state ~= nil and state.air_active and state.air_ordered[unit.id] ~= nil
end

local function release_air()
    if state.air_active then
        state.air_active = false
        state.air_ordered = {}
        state.air_key = nil
    end
end

-- Every AIR_EVERY ticks: the aircraft that can hit the ground go for the
-- commander when a ground group went lately or the seat is ahead (and they
-- outweigh the enemy's anti-air near it), or from the cap's minute.
local function air_turn(me, tick)
    local list, heaviest, metal = strikers_of(me)
    if #list == 0 then
        release_air()
        return
    end
    finish.counts.air_turns = finish.counts.air_turns + 1
    local front = front_module()
    local fstate = front.state()
    local starts = fstate ~= nil and fstate.starts or {}
    local mode = finish.mode(tick)
    local going = state.going_tick ~= nil and tick - state.going_tick <= finish.GOING_TICKS
    local ahead = going or finish.ahead(tick) ~= nil
    if mode ~= "allin" and not (ahead and plan_module().enemy_seen ~= nil) then
        release_air()
        return
    end
    local sx, sz = 0, 0
    for _, unit in ipairs(list) do
        local x, z = squads.raw_of(unit.position.x) / 65536, squads.raw_of(unit.position.z) / 65536
        sx, sz = sx + x, sz + z
    end
    sx, sz = sx / #list, sz / #list
    -- Aircraft go anywhere.
    local target = finish.target(sx, sz, starts, tick, function(x, z)
        return math.max(1, metal), {}, x, z
    end)
    if target == nil then
        release_air()
        return
    end
    if mode ~= "allin" and metal < finish.AIR_RATIO * anti_air_near(target.x, target.z, heaviest, tick) then
        release_air()
        return
    end
    local key = target.handle ~= nil and ("h" .. tostring(target.handle.id))
        or ("p" .. math.floor(target.x) // 64 .. ":" .. math.floor(target.z) // 64)
    if state.air_key ~= key then
        state.air_ordered = {}
        state.air_key = key
    end
    local ordered = {}
    for _, unit in ipairs(list) do
        if state.air_ordered[unit.id] ~= key then
            if target.handle ~= nil then
                unit:attack(target.handle)
            else
                unit:patrol(front.point({x = target.x, z = target.z}), false)
            end
            finish.counts.air_orders = finish.counts.air_orders + 1
        end
        ordered[unit.id] = key
    end
    state.air_ordered = ordered
    state.air_active = true
    if finish.TRACE then
        print(string.format("finish: tick %d %d aircraft (%.0f metal) go for the %s at %.0f,%.0f", tick, #list, metal,
            target.kind, target.x, target.z))
    end
end

-- Every turn of a live seat at a network level (plan.tick).
function finish.tick(me, tick)
    if not finish.on() then
        return
    end
    local ok, problem = pcall(function()
        local cluster = state.cluster
        if cluster ~= nil and tick - cluster.last >= finish.CLUSTER_GAP then
            close_cluster(cluster)
        end
        if stagger.of(tick) % finish.PEAK_EVERY == finish.PEAK_PHASE then
            sample_force(tick)
        end
        if finish.rank >= RANK.air and stagger.of(tick) % finish.AIR_EVERY == finish.AIR_PHASE then
            air_turn(me, tick)
        end
    end)
    if not ok then
        finish.fault(problem)
    end
end

-- One status-line part.
function finish.status()
    if not finish.on() then
        return "finish off"
    end
    local c = finish.counts
    return string.format("finish %s on fights %d/%d goes %d probes %d allin %d/%d air %d/%d", finish.value, c.won, c.fights,
        c.goes, c.probes or 0, c.alls, c.rallied, c.air_orders, c.air_turns)
end

return finish
